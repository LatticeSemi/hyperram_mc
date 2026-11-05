// -----------------------------------------------------------------------------
//   Copyright (c) 2025 by Lattice Semiconductor Corporation
//   ALL RIGHTS RESERVED
//   Subject to Lattice's Software License Agreement
// -----------------------------------------------------------------------------
//
// =============================================================================
//                         FILE DETAILS
// Project               :
// File                  :axi2local.v
// Title                 :
// Dependencies          :
// Description           : AXI4 slave to internal command-interface adapter.
//
// Accepts AXI4 read and write bursts on the system clock and reduces each to
// one command for the HyperBus controller: an address, a burst size, and a
// direction. Write data streams straight through to the controller's TX FIFO;
// read data comes back from its RX FIFO through a three-word skid buffer.
//
// Per burst it: captures address and length when AWVALID/ARVALID is seen,
// holds off further commands with core_busy while one is in flight, counts
// read beats down to generate RLAST, and generates the write response once
// WLAST has been accepted. WREADY comes from the controller, which asserts it
// only when it will queue the beat; read data passes through a small skid
// buffer so RVALID and RDATA hold until RREADY.
//
// Every burst is carried out as 32-bit INCR, and the low two address bits are
// dropped because the internal interface is word-addressed. A command that
// would then reach the wrong addresses is refused with SLVERR and never
// reaches the controller: WRAP and the reserved burst type, FIXED and narrow
// (AxSIZE below 32 bits) bursts of more than one beat, and AxSIZE wider than
// the bus. A refused write's W beats are taken and dropped; a refused read
// returns ARLEN+1 beats of zero. Single-beat FIXED and narrow accesses touch
// exactly the word an INCR beat would, so they are carried out. A read word
// the controller never received also answers SLVERR; everything else is
// OKAY.
// =============================================================================
//                        REVISION HISTORY
// Version               : 1.0.0.
// Author(s)             : pliu
// Mod. Date             : 10/24/2022
// Changes Made          : Initial release.
// =============================================================================


//==========================================================================
// Module : axi2local
//==========================================================================
module axi2local #(
  parameter ID_W              = 1,
  // Byte address width, 3..26: the memory's size. The word address the
  // controller takes is 24 bits.
  parameter AXI_ADDR_WIDTH    = 24
  )
  ( //--begin_ports--
    //----------------------------
    // Global Signals (Clock and Reset)
    //----------------------------
    input                         clk_i,               // apb clock
    input                         rst_n_i,             // active low reset

    //----------------------------
    // AXI Interface
    //----------------------------
    input   wire [ID_W-1:0]       s_axi_awid,
    input   wire [AXI_ADDR_WIDTH-1:0] s_axi_awaddr,
    input   wire [7:0]  s_axi_awlen,
    input   wire [2:0]  s_axi_awsize,
    input   wire [1:0]  s_axi_awburst,
    input   wire        s_axi_awlock,
    input   wire [3:0]  s_axi_awcache,
    input   wire [2:0]  s_axi_awprot,
    input   wire [3:0]  s_axi_awqos,
    input   wire [3:0]  s_axi_awregion,
    input   wire        s_axi_awuser,
    input   wire        s_axi_awvalid,
    output  wire        s_axi_awready,
    input   wire [31:0] s_axi_wdata,
    input   wire [3:0]  s_axi_wstrb,
    input   wire        s_axi_wlast,
    input   wire        s_axi_wuser,
    input   wire        s_axi_wvalid,
    output  wire        s_axi_wready,
    output  wire [ID_W-1:0]       s_axi_bid,
    output  wire [1:0]  s_axi_bresp,
    output  wire        s_axi_buser,
    output  wire        s_axi_bvalid,
    input   wire        s_axi_bready,
    input   wire [ID_W-1:0]       s_axi_arid,
    input   wire [AXI_ADDR_WIDTH-1:0] s_axi_araddr,
    input   wire [7:0]  s_axi_arlen,
    input   wire [2:0]  s_axi_arsize,
    input   wire [1:0]  s_axi_arburst,
    input   wire        s_axi_arlock,
    input   wire [3:0]  s_axi_arcache,
    input   wire [2:0]  s_axi_arprot,
    input   wire [3:0]  s_axi_arqos,
    input   wire [3:0]  s_axi_arregion,
    input   wire        s_axi_aruser,
    input   wire        s_axi_arvalid,
    output  wire        s_axi_arready,
    output  wire [ID_W-1:0]       s_axi_rid,
    output  wire [31:0] s_axi_rdata,
    output  wire [1:0]  s_axi_rresp,
    output  wire        s_axi_rlast,
    output  wire        s_axi_ruser,
    output  wire        s_axi_rvalid,
    input   wire        s_axi_rready,

    input  wire        core_busy,
    //signals <-> controller in hyperbus clock domain
    output wire        local_valid_o,
    input  wire        local_wready_i,
    output wire        local_wr_o,
    output wire [23:0]  local_addr_o,
    output wire [7:0]   local_len_o,  // AxLEN: beats - 1
    output wire [31:0] local_wdata_o,
    output wire        local_wvalid_o,
    output wire [3:0]  local_wstrb_o,
    input  wire [31:0] local_rdata_i,
    input  wire        local_rvalid_i,
    input  wire        local_rerr_i,   // this word was never received
    output wire        local_rready_o

  ); //--end_ports--

  //--------------------------------------------------------------------------
  //--- Registers ---
  //--------------------------------------------------------------------------
  reg       bvalid_r;
  reg [7:0] rd_length;
  reg [23:0] addr_r;
  reg       wr_r;
  reg [7:0] len_r;

  // ---- refused commands -----------------------------------------------------
  // WRAP and the reserved type (burst[1] set), FIXED with more than one beat,
  // AxSIZE wider than the 32-bit bus, and narrow bursts. See the header.
  function unsupported;
    input [1:0] burst;
    input [2:0] size;
    input [7:0] len;
    unsupported = burst[1]
               || ((burst == 2'b00) && (len != 8'd0))
               || (size > 3'd2)
               || ((size < 3'd2) && (len != 8'd0));
  endfunction

  wire aw_bad = unsupported(s_axi_awburst, s_axi_awsize, s_axi_awlen);
  wire ar_bad = unsupported(s_axi_arburst, s_axi_arsize, s_axi_arlen);

  reg  wr_drop;     // refused write accepted: drop W beats up to WLAST
  reg  bresp_err;   // the B owed is SLVERR
  reg  rd_err;      // the read in progress is refused: every beat is SLVERR


  // ---- command acceptance ---------------------------------------------------
  // One command at a time. A new address is accepted only when the controller
  // is idle, the previous command has visibly been taken, and every response
  // the previous one owes has been delivered -- the RLAST counter and the
  // held IDs below belong to that transaction. core_busy rises two cycles
  // after a handshake, so without cmd_block a command accepted in between
  // would be acknowledged on AXI and silently dropped. A refused command
  // never raises core_busy; wr_drop, bvalid_r and rd_active hold off the next
  // one until its responses are out.
  //
  // AW and AR are granted one per cycle. When both are offered the grant
  // alternates, so a master that always has one direction pending cannot
  // starve the other.
  reg  cmd_block;
  reg  rd_active;       // AR accepted, not every R beat delivered yet
  reg  prefer_rd;       // both offered: grant AR next
  wire can_accept   = ~core_busy & ~cmd_block & ~rd_active & ~bvalid_r & ~wr_drop;
  wire both_offered = s_axi_awvalid & s_axi_arvalid;
  assign s_axi_awready = can_accept & ~(both_offered &  prefer_rd);
  assign s_axi_arready = can_accept & ~(both_offered & ~prefer_rd);
  wire aw_hs = s_axi_awvalid & s_axi_awready;
  wire ar_hs = s_axi_arvalid & s_axi_arready;

  always @(posedge clk_i or negedge rst_n_i)
    if (~rst_n_i)
    begin
      cmd_block <= 1'b0;
      rd_active <= 1'b0;
      prefer_rd <= 1'b0;
      wr_drop   <= 1'b0;
      bresp_err <= 1'b0;
      rd_err    <= 1'b0;
    end
    else
    begin
      if (local_valid_o)
        cmd_block <= 1'b1;
      else if (core_busy)
        cmd_block <= 1'b0;
      if (ar_hs)
        rd_active <= 1'b1;
      else if (s_axi_rvalid & s_axi_rready & s_axi_rlast)
        rd_active <= 1'b0;
      if (aw_hs)
        prefer_rd <= 1'b1;
      else if (ar_hs)
        prefer_rd <= 1'b0;
      if (aw_hs)
        wr_drop <= aw_bad;
      else if (s_axi_wvalid & s_axi_wready & s_axi_wlast)
        wr_drop <= 1'b0;
      if (aw_hs)
        bresp_err <= aw_bad;
      if (ar_hs)
        rd_err <= ar_bad;
    end

  // Command capture, on the handshake only. The controller samples these in
  // ST_CTRL_5, the cycle after local_valid_o, so the new values are already
  // in place; capturing on VALID would let an address still waiting for its
  // READY overwrite them. Address bits [1:0] are dropped: the internal
  // interface is word-addressed. The IDs are held for the B and R responses.
  reg [ID_W-1:0] bid_r;
  reg [ID_W-1:0] rid_r;
  wire [23:0] aw_word = s_axi_awaddr[AXI_ADDR_WIDTH-1:2];
  wire [23:0] ar_word = s_axi_araddr[AXI_ADDR_WIDTH-1:2];
  always @(posedge clk_i or negedge rst_n_i)
    if (~rst_n_i)
    begin
      wr_r   <= 1'b0;
      addr_r <= 24'h0;
      len_r  <= 8'h0;
      bid_r  <= {ID_W{1'b0}};
      rid_r  <= {ID_W{1'b0}};
    end
    else if (aw_hs)
    begin
      wr_r   <= 1'b1;
      addr_r <= aw_word;
      len_r  <= s_axi_awlen;
      bid_r  <= s_axi_awid;
    end
    else if (ar_hs)
    begin
      wr_r   <= 1'b0;
      addr_r <= ar_word;
      len_r  <= s_axi_arlen;
      rid_r  <= s_axi_arid;
    end

  // Write response. Raised once the last write beat has been accepted, held
  // until the master takes it.
  always @(posedge clk_i or negedge rst_n_i)
  begin
    if (~rst_n_i)
    begin
      bvalid_r <= 0;
    end
    else if(s_axi_wvalid && s_axi_wready && s_axi_wlast)
    begin
      bvalid_r <= 1;
    end
    else if(bvalid_r && s_axi_bready)
    begin
      bvalid_r <= 0;
    end
  end
  // Read beat counter. Loaded with ARLEN and decremented on each accepted
  // read beat; reaching zero is what asserts RLAST.
  always @(posedge clk_i or negedge rst_n_i)
  begin
    if (~rst_n_i)
    begin
      rd_length <= 8'hff;
    end
    else if (ar_hs)
    begin
      rd_length <= s_axi_arlen;
    end
    else if (s_axi_rvalid && s_axi_rready)
    begin
      rd_length <= rd_length - 1'b1;
    end
  end

  // Read-data skid buffer. The controller pops its RX FIFO only against the
  // credit below, and each popped word appears on local_rdata_i one cycle
  // later with local_rvalid_i. Holding words here is what lets RVALID and
  // RDATA stay put until RREADY, as AXI requires.
  //
  // Credit: a pop now lands at the end of the next cycle, and the word already
  // on local_rvalid_i lands at the end of this one. Counting both against the
  // entries held, and giving no credit for an RREADY that may not come, keeps
  // occupancy at most 3 while still allowing one pop per cycle when RREADY
  // stays high. The credit depends only on registers, so there is no
  // combinational path from RREADY into the controller's RX FIFO.
  localparam RQ_AW = 2;                        // 4 entries, at most 3 used
  reg [31:0]      rq_mem [0:(1<<RQ_AW)-1];
  reg             rq_err [0:(1<<RQ_AW)-1];
  reg [RQ_AW-1:0] rq_wp;
  reg [RQ_AW-1:0] rq_rp;
  reg [RQ_AW:0]   rq_cnt;
  // A refused read's beats go through the queue one at a time: the next is
  // pushed once the last has been taken. The controller is idle meanwhile,
  // so local_rvalid_i cannot push at the same time.
  wire            err_push = rd_active & rd_err & (rq_cnt == {(RQ_AW+1){1'b0}});
  wire            rq_push = local_rvalid_i | err_push;
  wire            rq_pop  = s_axi_rvalid & s_axi_rready;

  always @(posedge clk_i or negedge rst_n_i)
    if (~rst_n_i)
    begin
      rq_wp  <= {RQ_AW{1'b0}};
      rq_rp  <= {RQ_AW{1'b0}};
      rq_cnt <= {(RQ_AW+1){1'b0}};
    end
    else
    begin
      if (rq_push)
        rq_wp <= rq_wp + 1'b1;
      if (rq_pop)
        rq_rp <= rq_rp + 1'b1;
      rq_cnt <= rq_cnt + {{RQ_AW{1'b0}}, rq_push} - {{RQ_AW{1'b0}}, rq_pop};
    end

  // A word the controller never received, and a refused read's beat, go out
  // as zero with SLVERR, rather than whatever the RX FIFO happened to be
  // showing.
  wire rq_err_in = local_rerr_i | err_push;
  always @(posedge clk_i)
    if (rq_push)
    begin
      rq_mem[rq_wp] <= rq_err_in ? 32'h0 : local_rdata_i;
      rq_err[rq_wp] <= rq_err_in;
    end

  assign local_rready_o = ({1'b0, rq_cnt} + {{(RQ_AW+1){1'b0}}, local_rvalid_i}) <= 2;


  // Channel outputs. BRESP is SLVERR for a refused write. RRESP is SLVERR for
  // a refused read and for a word the controller never received (see
  // local_rerr_i), OKAY otherwise.

  // Owned by the controller -- high only in a cycle whose beat it will queue
  // -- except while a refused write's beats are being dropped.
  assign s_axi_wready = local_wready_i | wr_drop;

  assign s_axi_bid = bid_r;
  assign s_axi_bresp = {bresp_err, 1'b0};               // SLVERR : OKAY
  assign s_axi_buser = 1'b0;
  assign s_axi_bvalid = bvalid_r;

  assign s_axi_rid = rid_r;
  assign s_axi_rdata = rq_mem[rq_rp];
  assign s_axi_rresp = rq_err[rq_rp] ? 2'b10 : 2'b00;   // SLVERR : OKAY
  assign s_axi_rlast = (rd_length == 8'h0);
  assign s_axi_ruser = 1'b0;
  assign s_axi_rvalid = (rq_cnt != {(RQ_AW+1){1'b0}});

  assign local_valid_o = (aw_hs & ~aw_bad) | (ar_hs & ~ar_bad);
  assign local_wr_o = wr_r;
  assign local_addr_o = addr_r;
  assign local_len_o = len_r;
  assign local_wdata_o = s_axi_wdata;
  assign local_wvalid_o = s_axi_wvalid & local_wready_i;
  assign local_wstrb_o = (~s_axi_wstrb);
  // assign local_wstrb_o = (s_axi_wvalid & s_axi_wready) ? (~s_axi_wstrb) : 4'b1111;
endmodule //--lscc_apb2lmmi--
