// -----------------------------------------------------------------------------
//   Copyright (c) 2025 by Lattice Semiconductor Corporation
//   ALL RIGHTS RESERVED
//   Subject to Lattice's Software License Agreement
// -----------------------------------------------------------------------------

// =============================================================================
// FILE DETAILS
// Project : <Hyperram>
// File : hyperbus_controller.v
// Title :
// Dependencies : 1.
//              : 2.
// Description : HyperBus protocol engine and the AXI-to-HyperBus clock bridge.
//
// Everything between the internal command interface and the PHY's parallel
// data. Two cooperating state machines plus two dual-clock FIFOs.
//
// CONTROL FSM (ctrl_state, ST_CTRL_*)
//   Runs once at power-up and on demand. Drives HyperRAM RESET#, waits out
//   the power-up time, writes CR0 and CR1 to set latency mode and drive
//   strength, optionally reads the Device ID registers for board debug, then
//   parks and hands the bus to the data FSM.
//
// DATA FSM (data_state, ST_DATA_*)
//   One pass per transaction. Asserts CS#, shifts the 48-bit command/address
//   out over DQ as three 16-bit beats, waits the latency (doubled when the
//   memory asserts RWDS during the CA phase), then either streams write data
//   from the TX FIFO or captures read data into the RX FIFO, and finally
//   releases CS# observing tRWR and tCSM.
//
// CLOCK DOMAINS -- mind the port names, they do not say what they carry.
//   clk_i           the SoC's system/AXI clock. BOTH FSMs above run on this,
//                   along with the command interface and the register fields.
//                   12 always blocks.
//   hyperbus_clk_i  NOT the hyperbus_clk_i pad. hyperram_mc wires this port to
//                   clk0, the PLL's 0 deg output. It clocks the PHY-facing
//                   registers only: the packed output word, CS#/clk_en/OE, and
//                   read capture. 12 always blocks.
//
//   So the split is: protocol sequencing on clk_i, pad-facing registers on
//   clk0. The two are asynchronous -- clk_i arrives on its own pad and clk0
//   is derived from a different one -- so everything between them crosses.
//
//   The crossings are the two dual-clock FIFOs (tx_fifo writes on clk_i and
//   reads on clk0; rx_fifo the other way) plus single-bit lscc_sync
//   synchronisers for status and toggles. There is nothing else joining
//   them.
//
// READ CAPTURE
//   Read latency is not a fixed cycle count because tCKD spans 1..5 ns, so
//   the controller does not count beats to find data. It opens a coarse
//   window (latency_gate) and lets the PHY's RWDS observer report the first
//   real beat (beat0_mark); capture runs from there. dq_cap_d1/d2 delay the
//   captured data to match that qualifier's own pipeline depth.
//
//
// =============================================================================
// READ-CAPTURE TIMING -- design notes
// =============================================================================
// Everything in this section is about one question: on which cycle does the
// controller start believing the data coming back from the memory. Getting it
// wrong does not corrupt data, it HANGS -- the read stalls in
// ST_DATA_B_POST_READ with no error output -- so the reasoning is recorded here
// rather than left to be rediscovered.
//
// UNITS. Everything below counts in dq_valid_cnt beats, which are clk0 cycles,
// not CK cycles and not HyperBus data beats. One clk0 cycle carries two DDR
// beats. Where a number comes from the datasheet it is called clocks.
//
// ANATOMY OF A READ
//   CS# falls -> 3 beats of CA (the 48-bit command/address, always 3 beats)
//   -> latency period -> RWDS starts strobing -> read data, two beats per clk0.
//   The device asserts RWDS DURING the CA phase to indicate whether it needs
//   single or double latency; that indication must clear before the observer
//   can look for the real beat 0.
//
// FOUR QUANTITIES, EASILY CONFUSED
//   initial latency   CR0[7:4], in clocks, a property of the device config
//   tCKD              CK-to-data flight time, 1..5 ns, a property of silicon
//                     and board -- NOT the same thing as initial latency
//   rd_win_start      when this controller opens its coarse gate, in beats
//   beat0_mark        when the RWDS observer actually saw data start
// The gate is a backstop; beat0_mark is the truth. A fixed count alone cannot
// work because tCKD spans more than a bit period.
//
// CR0[7:4] IS A LOOKUP TABLE, NOT A SCALE
//   0000 -> 5   0001 -> 6   0010 -> 7   1111 -> 4   1110 -> 3
//   0011..1101 reserved
// Verified against the vendor model (misc/s27ks0641.v, BurstDelay). Anything
// that treats this field as a number to scale is wrong for two of the five
// legal codes. See the decode below, which also records the previous
// implementation and why it happened to work.
//
// CR0[3] -- FIXED vs VARIABLE LATENCY
// This controller programs CR0[3] = 1, fixed 2x latency, always. Two reasons:
// the read window below needs a deterministic arrival beat, and with two
// HyperRAMs one access could need single latency while the other needs double,
// desynchronising the lanes. CCR[27] was intended to expose the choice and is
// documented RESERVED in axil_if; honouring it would require redesigning read
// capture.
//
// WHAT WOULD INVALIDATE THE NUMBERS BELOW, in rough order of likelihood
//   1. Selecting the 3-clock code (CR0[7:4] = 1110): the window narrows to five
//      positions and the lead lands on the floor. Set RD_WIN_ADJUST = +2.
//   2. Changing the PHY's CS# output pipeline depth: the 2 in RD_WIN_FIXED must
//      follow.
//   3. Changing the capture pipeline depth: update RX_CTRL_CAP_STAGES and the
//      tail flush follows automatically.
//   4. Enabling variable latency (CR0[3] = 0): arrival stops being
//      deterministic and the coarse-window approach needs rethinking.
//   5. Changing the clk0:CK ratio or the CK frequency: every count moves.
//   6. A different memory device: different CA length or latency encoding.
// =============================================================================
//
// BUS WIDTH
//   Bits per HyperBus cycle = 2 x HYPERRAM_NUM x DQ_IO_NUM. Dual-x8 and x16
//   both move a full 32-bit word per cycle; single-x8 takes two cycles per
//   word, which is the HALFWORD case handled throughout.
// =============================================================================
// REVISION HISTORY
// Version : 1.0
// Author(s) : Yibin
// Mod. Date : 09/17/2022
// Changes Made : Initial version of RTL
// -----------------------------------------------------------------------------
// Version : 1.1
// Author(s) :
// Mod. Date :
// Changes Made :
// =============================================================================

module hyperbus_controller #(
  parameter HYPERRAM_NUM       = 2,   //1 (single x8 / x16) or 2 (dual x8)
  // 1 holds the read-capture window open one clk0 cycle longer after CS#
  // rises: margin for the first beat of a short read when tCKD and the delay
  // taps are large.
  parameter RD_WINDOW_EXTEND   = 0,
  parameter DQ_IO_NUM          = 8,   //8 or 16
  parameter SYSBUS_CLOCK_MHZ   = 150, // clk_i frequency in MHz; sizes the waits counted in clk_i (tRWR)
  parameter HYPERBUS_CLOCK_MHZ = 200, // hyperbus_clk_i frequency in MHz; sizes the tCSM burst segments
  // Number of independent RWDS lanes/pads.  HyperRAM 3.0 x16 (extended-IO) has
  // two RWDS pins (RWDS0 for DQ[7:0], RWDS1 for DQ[15:8]); every x8 config has
  // one RWDS per device.  rwds_o/rwds_i carry 2 DDR bits per lane.
  parameter RWDS_LANES         = (DQ_IO_NUM == 16) ? 2 : HYPERRAM_NUM,
  // H2 fix: optional signed nudge (in HyperBus beats) applied to the read-capture
  // window start.  Default 0 keeps the calibrated behaviour; set to -1/+1 only if
  // a board needs a whole-beat shift on top of RD_WINDOW_EXTEND / DELAYB trim.
  parameter integer RD_WIN_ADJUST = 0,
  // 1 builds the read-training path: the tap conduit, the line positions
  // behind TLINE and the RWDS drift report. 0 leaves all of it out.
  parameter RD_TRAINING_EN = 1,
  // Every line's boot tap, line lane*9 + n in bits [10(lane*9+n)+9 : ...],
  // n = 8 being RWDS. TSTAT reports lane 0 DQ0's from reset until the first
  // move completes; TLINE reports each line's.
  parameter [179:0] DEFAULT_TAPS_ALL = {18{10'd48}},
  // Normalised "LIFCL" or "LAV-AT". Passed through hb_fifo to pmi_fifo_dc.
  // Reset value for the latency shadow. Must match axil_if's MTR[3:0] reset so
  // the shadow and the register agree before the first init.
  parameter integer INITIAL_LATENCY_C = 2,
  parameter ARCH = "LIFCL"
 )
 (
  input  wire        clk_i,
  input  wire        rst_n,       // Reset, active low
  input  wire        hyperbus_clk_i,
  //signals <-> axil_if
  output wire        csr_wrstoerr,
  output wire        csr_wtrserr,
  output wire        csr_wdecerr,
  output wire        csr_wact,
  output wire        csr_rdsstall,
  output wire        csr_rrstoerr,
  output wire        csr_rtrserr,
  output wire        csr_rdecerr,
  output reg         csr_rsamperr,
  output wire        csr_ract,
  input  wire [7:0]  mbar0_offset,
  input  wire        mcr0_maxen,
  input  wire        mcr0_maxlen,
  output wire        mcr0_crt,
  input  wire        mcr0_devtype,
  input  wire [3:0]  mtr_rcshi,
  input  wire [3:0]  mtr_wcshi,
  input  wire [3:0]  mtr_rcss,
  input  wire [3:0]  mtr_wcss,
  input  wire [3:0]  mtr_rcsh,
  input  wire [3:0]  mtr_wcsh,
  input  wire [3:0]  mtr_latency,
  input  wire [15:0] mtr_ext_tvcs,
  input  wire [1:0]  mtr_ext_tdsv,
  input  wire [1:0]  mtr_ext_tdsz,
  input  wire [1:0]  mtr_ext_toz,
  input  wire [1:0]  mtr_ext_tcsm,
  input  wire [1:0]  mtr_ext_trwr,
  input  wire [7:0]  mbar1_offset,
  input  wire        mcr1_maxen,
  input  wire        mcr1_maxlen,
  output wire        mcr1_crt,
  input  wire        mcr1_devtype,
  input  wire [1:0]  ccr_ram_size,
  input  wire [1:0]  ccr_mode,
  input  wire        ccr_dynamic_latency_en,
  // CCR[26] re-initialise. Lets a new MTR[3:0] take effect without a reset.
  input  wire        ccr_reinit_req,
  output reg         ccr_reinit_ack,
  input  wire [7:0]  dpcr_dq_bit_sel,
  input  wire        dpcr_dir,
  input  wire        dpcr_loadn,
  input  wire [1:0]  dpcr_coarse,
  //signals <-> axi_if
  input  wire        local_valid,
  output wire        local_wready_o,
  input  wire        local_wr,
  input  wire [23:0] local_addr,
  input  wire [7:0]  local_len_i,    // AXI AxLEN of the command: beats - 1
  input  wire [31:0] local_wdata,
  input  wire        local_wvalid,
  input  wire [3:0]   local_wstrb,
  output wire [31:0] local_rdata,
  output wire        local_rvalid_o,
  output wire        local_rerr_o,   // qualifies local_rvalid_o: word was never received
  input  wire        local_rready_i, // AXI side can take the word popped now
  output reg         core_busy,
  //signals <-> phy
  output reg [HYPERRAM_NUM-1:0]         csn_raw,
  output reg [HYPERRAM_NUM-1:0]         reset_raw,
  output reg [HYPERRAM_NUM-1:0]         clk_en,
  output reg [HYPERRAM_NUM-1:0]         clk_post_en,

  output reg  [((2 * HYPERRAM_NUM * DQ_IO_NUM) - 1):0] dq_rawdata_o,
  input  wire [((2 * HYPERRAM_NUM * DQ_IO_NUM) - 1):0] dq_rawdata_i,
  output reg  [HYPERRAM_NUM-1:0]        dq_out_en,
  output reg  [2 * RWDS_LANES - 1:0]    rwds_o,
  input  wire [2 * RWDS_LANES - 1:0]    rwds_i,
  output reg  [HYPERRAM_NUM-1:0]        rwds_out_en,

  // Training conduit. Stored in axil_if (aclk). The engines live on clk0.
  // This module synchronises the pulses and does not interpret the fields.
  input  wire [9:0]                     tap_target_i,
  input  wire [8:0]                     tap_bit_sel_i,
  input  wire                           tap_go_i,
  output wire                           tap_busy_o,
  output wire                           tap_done_o,
  output wire [9:0]                     tap_current_o,
  output wire                           tap_at_limit_o,
  output wire                           tap_cflag_o,
  output wire                           tap_go_block_o, // a GO now would be dropped: refuse it
  input  wire [4:0]                     tline_idx_i,    // TLINE: line to report
  output wire [9:0]                     tline_pos_o,    // ... and its position
  output wire                           tline_init_o,   // line entries being initialised after reset
  output wire [4:0]                     tline_init_addr_o, // ... this one
  input  wire                           drift_clr_i,
  output wire [3:0]                     rwds_pattern_o,
  output wire [7:0]                     rwds_err_cnt_o,
  // TOBS[14:13]: the word grouping each lane used on the last read.
  output wire [1:0]                     rwds_grp_o,
  output wire                           drift_o,

  output wire [9:0]                     tap_target_o,
  output wire [8:0]                     tap_bit_sel_o,
  output wire                           tap_go_o,
  input  wire                           tap_busy_i,
  input  wire                           tap_done_i,
  input  wire [9:0]                     tap_current_i,
  input  wire                           tap_at_limit_i,
  input  wire                           tap_cflag_i,
  output wire                           latency_gate_o,
  // clk0 cycles of read data this burst returns, for the RWDS observer: it
  // scores strobe drift on those cycles only. Valid from before beat 0 (loaded
  // with the replay request, and the first FIFO write cannot come before the
  // observer has seen beat 0) until the first word is written.
  output wire [10:0]                    data_cycles_o,
  input  wire                           beat0_mark_i,
  input  wire [3:0]                     rwds_pattern_i,
  input  wire [7:0]                     rwds_err_cnt_i,
  input  wire [1:0]                     rwds_grp_i,
  input  wire                           drift_i,
  output wire                           drift_clr_o,
  // Device-ID readback (board debug / LED status).  Latched once during init
  // from the HyperRAM Identification registers; see hw_dbg_id0/id1 below.
  output wire [15:0]                    hw_dbg_id0_o,
  output wire [15:0]                    hw_dbg_id1_o,
  output wire                           hw_dbg_id_valid_o
);
  // Reset CDC: rst_n retimed into the hyperbus_clk_i domain. The assert path
  // is asynchronous, so the HyperBus-side logic is held reset even before
  // that clock runs; only the release is retimed, which is the edge that has
  // to be synchronous.
  wire hyperbus_rstn;
  lscc_reset_async #(.SYNC_STAGE(2)) lclk_rstn_sync (
    .src_rst_n  (rst_n),
    .dest_clk   (hyperbus_clk_i),
    .dest_rst   (),
    .dest_rst_n (hyperbus_rstn)
  );
//--------------------------------------------//
//    Logic for Control Flow with Hyperram    //
//--------------------------------------------//
  reg [15:0] count_down;   // counter down
  reg [15:0] count_value;  // count_value from different timing parameters

  reg        count_load;      // load the count_value to count_down
  reg        count_load_ff0;
  wire       count_load_en;
  reg        count_finish;     // flag to indicate done
  // Edge detect on the general-purpose countdown timer's load and finish, so
  // each is consumed as a one-cycle event rather than a level.
  reg        count_finish_ff0;
  wire       count_finish_en;
  always @(posedge clk_i or negedge rst_n)
    if(!rst_n) begin
      count_load_ff0   <= 1'b0;
      count_finish_ff0 <= 1'b0;
    end
    else begin
      count_load_ff0 <= count_load;
      count_finish_ff0 <= count_finish;
    end
  assign count_load_en   = count_load && ~count_load_ff0;
  assign count_finish_en = count_finish && ~count_finish_ff0;

  always @(posedge clk_i or negedge rst_n)
    if(!rst_n) begin
      count_down   <= 16'hFFFF;
      count_finish <= 1'b0;
    end else if (count_load_en) begin
      count_down <= count_value;
      count_finish <= 1'b0;
    end else if (count_down == 16'd0)
      count_finish <= 1'b1;
    else
      count_down <= count_down - 16'd1;


  // Read/write latency. The memory's configured latency code plus the fixed
  // 5-cycle protocol overhead. double_latency is set when the memory asserts
  // RWDS during the CA phase, which means it needs two latency counts.
  //deal with some timing parameters
  reg [3:0] latency;
  reg [3:0] latency_count;
  reg       double_latency;
  reg       start_latency;
  reg       ctrl_data_sync_latency;
  // CSR status flags other than RSAMPERR, and MCR0/MCR1 CRT, are not
  // implemented: nothing in this controller produces them. They read 0.
  assign csr_wrstoerr = 1'b0;
  assign csr_wtrserr  = 1'b0;
  assign csr_wdecerr  = 1'b0;
  assign csr_wact     = 1'b0;
  assign csr_rdsstall = 1'b0;
  assign csr_rrstoerr = 1'b0;
  assign csr_rtrserr  = 1'b0;
  assign csr_rdecerr  = 1'b0;
  assign csr_ract     = 1'b0;
  assign mcr0_crt     = 1'b0;
  assign mcr1_crt     = 1'b0;

  // ------------------------------------------------------------------------
  // Latency shadow.
  //
  // CR0 is written once, during init, long before software can reach a
  // register. If `latency` tracked MTR[3:0] live, a post-init write would
  // change the controller's wait without reprogramming the device and the two
  // would disagree -- a silent hang. So the value in use is LATCHED here on
  // entry to ST_CTRL_2_SET_CR0, and both the CR0 write word and the decode
  // below read the shadow, never the live field. They cannot drift apart.
  //
  // MTR[3:0] resets to INITIAL_LATENCY (see axil_if), so before the first init
  // the shadow and the register already agree. A write after init changes the
  // register but not the shadow; it takes effect at the next init.
  //
  // This also keeps `latency` static between inits, which is what lets its use
  // in the hyperbus_clk_i domain stay a benign static CDC.
  reg [3:0] mtr_latency_shadow;
  // ------------------------------------------------------------------------

  // CR0[7:4] -> latency in clocks. This is a LOOKUP TABLE, not a scale: the
  // codes are not in ascending order and eleven of the sixteen are reserved.
  //
  //     0000 -> 5     0010 -> 7     1111 -> 4
  //     0001 -> 6                   1110 -> 3
  //     0011..1101      reserved
  //
  // Verified against the vendor model (misc/s27ks0641.v, BurstDelay).
  //
  // PREVIOUS IMPLEMENTATION, kept for reference:
  //
  //     latency <= mtr_latency + 4'd5;     // reg [3:0] latency
  //
  // That was CORRECT, for a non-obvious reason. Both operands and the target
  // are 4 bits, so the addition is evaluated at 4 bits and the carry is
  // discarded -- the +5 is really "+5 mod 16", which happens to be exactly the
  // table above: 14+5=3, 15+5=4. It was replaced not because it computed the
  // wrong answer but because its correctness rested on a declared width rather
  // than on stated intent:
  //   - widen this reg for any reason and code 1110 silently yields 19 instead
  //     of 3, which hangs the read with no error indication;
  //   - a reader cannot see that a lookup is intended;
  //   - all eleven reserved codes map to plausible-looking values instead of
  //     being flagged.
  // The case below costs about the same logic (a 5-way case on 4 bits versus a
  // 4-bit constant adder) and says what it means.
  always @(posedge clk_i or negedge rst_n)
    if(!rst_n) begin
      latency <= 4'd0;
    end
    else begin
      case (mtr_latency_shadow)
        4'b0000: latency <= 4'd5;
        4'b0001: latency <= 4'd6;
        4'b0010: latency <= 4'd7;
        4'b1110: latency <= 4'd3;
        4'b1111: latency <= 4'd4;
        // Reserved. No path delivers one: the elaboration guard below rejects
        // a reserved INITIAL_LATENCY, and axil_if refuses one written to
        // MTR[3:0]. Should one arrive regardless, count the 5-clock power-on
        // default rather than an undefined wait.
        default: latency <= 4'd5;
      endcase
    end


  always @(posedge clk_i or negedge rst_n)
    if(!rst_n) begin
      latency_count <= 4'd0;
    end
    else begin
      if (start_latency)
        latency_count <= latency_count - 4'd1;
      else begin
        if(double_latency)
          latency_count <= latency << 1'b1;
        else
          latency_count <= latency;
      end
    end


  wire [15:0] wdata_lower;
  wire [15:0] wdata_higher;
  wire [1:0]  wstrb_lower;
  wire [1:0]  wstrb_higher;
  reg [15:0]  rdata_lower;
  reg [15:0]  rdata_higher;

  assign wdata_lower  = local_wdata[15:0];
  assign wdata_higher = local_wdata[31:16];
  assign wstrb_lower  = local_wstrb[1:0];
  assign wstrb_higher = local_wstrb[3:2];

  //assign local_rdata[15:0]  = rdata_lower;
  //assign local_rdata[31:16] = rdata_higher;


  //state for control path
  reg [3:0] ctrl_state;
  localparam  [3:0] ST_CTRL_0_RST             = 4'd0,
                    ST_CTRL_1_POWERUP         = 4'd1,
                    ST_CTRL_2_SET_CR0         = 4'd2,
                    ST_CTRL_3_SET_CR1         = 4'd3,
                    ST_CTRL_4_IDLE            = 4'd4,
                    ST_CTRL_5_CMD_PREPARE     = 4'd5,
                    ST_CTRL_6_LATENCY_SYNC    = 4'd6,
                    ST_CTRL_7_LINEAR_TRANSFER = 4'd7,
                    ST_CTRL_8_DONE            = 4'd8,
                    ST_CTRL_E_RD_ID           = 4'd9,  // init: read Device ID reg (reuses 6/7/8)
                    ST_CTRL_A_SEG_NEXT        = 4'd10, // next tCSM segment of a long AXI burst
                    ST_CTRL_D_RWR_WAIT        = 4'd11; // tRWR: post-read CS# HIGH dwell


  //state for data path
  reg [3:0] data_state;
  localparam  [3:0] ST_DATA_IDLE         = 4'd0,
                    ST_DATA_1_CA0        = 4'd1,
                    ST_DATA_2_CA1        = 4'd2,
                    ST_DATA_3_CA2        = 4'd3,
                    ST_DATA_4_LATENCY    = 4'd4,
                    // RESET# entry queued; wait for clk0 to acknowledge it so a
                    // second request can never overlap the first.
                    ST_DATA_5_RST_WAIT   = 4'd5,
                    ST_DATA_6_WRITE      = 4'd6,
                    ST_DATA_7_READ_DUMMY = 4'd7,
                    ST_DATA_8_CLEANUP1   = 4'd8,
                    ST_DATA_9_CLEANUP2   = 4'd9,
                    ST_DATA_A_DONE       = 4'd10,
                    ST_DATA_B_POST_READ  = 4'd11,
                    ST_DATA_X_RESET      = 4'd12,
                    // Every word delivered; wait for the capture to finish and
                    // the replay to be acknowledged before the read completes.
                    ST_DATA_C_RD_END     = 4'd13,
                    // FWFT lead-in: the TX FIFO's fall-through (hb_fifo, FWFT_EN = 1,
                    // REGMODE = 1) consumes the first drained entry one cycle early,
                    // dropping the single CS#-low lead beat (CK not yet running) a FIFO
                    // without fall-through would deliver (so the device missed CA0 and
                    // never responded).  This state emits one extra lead entry so exactly
                    // one lead survives, realigning the whole CA/latency/data stream. The
                    // lead entry also carries the CA0 word with the DQ drivers on, a cycle
                    // ahead of the first CK edge (see the state itself).
                    ST_DATA_0B_LEAD      = 4'd14,
                    // A read whose data provably never arrived: return the words
                    // still owed as error beats so the transaction completes.
                    ST_DATA_F_RD_STALL   = 4'd15;

  //FSM for control flow
  // CR0/CR1 register-write CA packets: CA[47]=0 (write), CA[46]=1 (reg space),
  // CA[45]=1 (linear, required for reg writes per DS note 43).
  // Addresses per DS Table 5: CR0 at word address 0x000001, CR1 at 0x000001/word=1.
  localparam  [47:0] CR0_WRITE = {8'h60, 8'h00, 8'h01, 8'h00, 8'h00, 8'h00};
  localparam  [47:0] CR1_WRITE = {8'h60, 8'h00, 8'h01, 8'h00, 8'h00, 8'h01};

  localparam  [5:0] TRP = 50; //RESET# Pulse Width, Min 200ns

  // ---- Bus-width and timing localparams (declared here so they are visible ----
  // ---- inside the ctrl and data FSM always blocks that follow)             ----
  // Bits transferred per HyperBus cycle = 2 (DDR edges) x HYPERRAM_NUM x DQ_IO_NUM.
  //   dual-x8 (NUM=2,DQ=8) and x16 (NUM=1,DQ=16) -> 32 bits/cycle (one 32-bit word)
  //   single-x8 (NUM=1,DQ=8)                     -> 16 bits/cycle (word over 2 cycles)
  localparam LANE_BITS = 2 * HYPERRAM_NUM * DQ_IO_NUM;
  localparam HALFWORD  = (LANE_BITS == 16);

  // tRWR: minimum CS# HIGH dwell (35 ns) between a read and the next write.
  // Ceiling of 35 × SYSBUS_CLOCK_MHZ / 1000 gives clk_i cycles.
  //   100 MHz → 4,  150 MHz → 6,  200 MHz → 7
  localparam integer TRWR_MIN_CYCLES = (35 * SYSBUS_CLOCK_MHZ + 999) / 1000;

  // tCSM: the longest burst segment that keeps CS# low within the limit.
  // Words cross the bus at the HyperBus rate, so the budget is in
  // hyperbus_clk_i cycles: 1 us or 4 us times HYPERBUS_CLOCK_MHZ. CS# is low
  // for one clock per TX FIFO entry: two lead entries, three CA, and
  // 2 x latency - 1 latency entries before the data, which takes one clock
  // per word, two in HALFWORD, where a read also runs 4 margin beats (see
  // ST_DATA_4_LATENCY). The latency is taken at its longest, 7 clocks,
  // because MTR can raise it at run time; one more clock covers where CS#
  // lands relative to CK at the pins.
  localparam integer TCSM_OVERHEAD_CLKS = 2 + 3 + (2 * 7 - 1) + (HALFWORD ? 4 : 0) + 1;
  localparam integer TCSM_4US_WORDS = ((4 * HYPERBUS_CLOCK_MHZ) - TCSM_OVERHEAD_CLKS) >> HALFWORD;
  localparam integer TCSM_1US_WORDS = ((1 * HYPERBUS_CLOCK_MHZ) - TCSM_OVERHEAD_CLKS) >> HALFWORD;

  // A segment must also fit the TX FIFO whole, because its replay starts
  // only once the last entry is in. It queues one entry per HyperBus cycle of
  // CS# low -- two lead, three CA, 2 x latency - 1, the data (a HALFWORD
  // read: two per word and 4 margin beats) -- then two cleanup entries. In
  // HALFWORD that caps a segment at 244 words; in 32-bit mode at 492, beyond
  // any AXI burst.
  localparam integer TX_FIFO_DEPTH = 512;
  localparam integer TX_FIFO_WORDS =
      (TX_FIFO_DEPTH - (2 + 3 + (2 * 7 - 1) + 2) - (HALFWORD ? 4 : 0)) >> HALFWORD;
  localparam integer SEG_4US_WORDS = (TCSM_4US_WORDS < TX_FIFO_WORDS) ? TCSM_4US_WORDS : TX_FIFO_WORDS;
  localparam integer SEG_1US_WORDS = (TCSM_1US_WORDS < TX_FIFO_WORDS) ? TCSM_1US_WORDS : TX_FIFO_WORDS;

  // The longest segment. mtr_ext_tcsm[0]: 0 = 85°C grade (4 µs), 1 = 105°C
  // grade (1 µs).
  wire [9:0] tcsm_max_words = mtr_ext_tcsm[0]
                              ? SEG_1US_WORDS[9:0]
                              : SEG_4US_WORDS[9:0];

  reg start_trans;
  reg trans_done;
  reg hyperam_reset_en;  // this is special since no transaction, but just pull the reset port
  reg trans_wr;
  reg [9:0]  trans_size; // size based on 1 word - 16 bits
  // This transaction serves an AXI command, so its data moves over the AXI W
  // or R channel and is paced by that channel's handshake. trans_wr alone is
  // not enough: the CR0 and CR1 register writes also have trans_wr set but
  // carry data built here, and the init ID read returns data that is
  // consumed here and must never appear on AXI.
  reg  axi_cmd;
  wire wdata_from_axi = axi_cmd & trans_wr;
  wire rdata_to_axi   = axi_cmd & ~trans_wr;

  // An AXI burst longer than tcsm_max_words is carried as several HyperBus
  // transactions ("segments") of at most that many words, with CS# high in
  // between: one CS#-low period may not exceed tCSM, or the device cannot
  // refresh. core_busy stays high across the segments, so AXI sees a single
  // burst -- WREADY pauses between segments, and RLAST and B are generated
  // per AXI burst by axi2local.
  reg  [8:0]  burst_left;   // AXI beats not yet assigned to a segment
  reg  [23:0] burst_addr;   // word address of the next segment
  wire [9:0]  burst_seg = ({1'b0, burst_left} > tcsm_max_words)
                          ? tcsm_max_words : {1'b0, burst_left};
  wire [9:0]  cmd_beats = {2'b00, local_len_i} + 10'd1;
  wire [9:0]  cmd_seg   = (cmd_beats > tcsm_max_words) ? tcsm_max_words : cmd_beats;

  // Command/address for a memory access starting at 32-bit word `word`.
  // The device's address counts ITS words: 16 bits on an x8 part ("each
  // address selects a word wide (16 bit) data value", S27KS0641) and 32 bits
  // on a HyperRAM 3.0 x16 part (W958D6NW section 7.1). Dual-x8 keeps one
  // 16-bit half of every 32-bit word in each device and x16 keeps one 32-bit
  // word per address, so both use the index as it is. Single-x8 stores a
  // 32-bit word as two consecutive 16-bit words, so there it is doubled --
  // without that, words n and n+1 would share device word n+1.
  function [47:0] mem_ca;
    input        wr;
    input [23:0] word;
    reg   [24:0] dev;
    begin
      dev    = (HALFWORD == 1) ? {word, 1'b0} : {1'b0, word};
      //       R/W#  mem   linear  CA[44:16]: row + upper column  CA[2:0]
      mem_ca = {~wr, 1'b0, 1'b1, 7'd0, dev[24:3], 13'd0, dev[2:0]};
    end
  endfunction

  // Pop strobe of the RX FIFO delayed one cycle, i.e. "local_rdata holds a
  // word". Internal because the init ID read uses it too. local_rerr marks
  // the words that are the read-stall watchdog's fillers rather than data.
  reg  local_rvalid;
  reg  local_rerr;

  // AXI WREADY. A write beat may be accepted only in a cycle whose beat this
  // controller will queue: word_send pushes the beat accepted in cycle N from
  // ST_DATA_6_WRITE in cycle N+1, and the data phase does not end until the
  // last accepted beat has been pushed. So "accepted" means "queued", and a
  // beat can never be taken in a read, in the latency phase, or in another
  // transaction's tail -- AXI lets a master offer W before its AW is accepted,
  // and it is the slave's job to hold WREADY low until it can use the data.
  assign local_wready_o = wdata_from_axi
                       && (data_state == ST_DATA_6_WRITE)
                       && (trans_size != 10'd0);
  reg trans_hl_switch;
  reg [47:0] cmd_addr;
  reg [31:0] write_word;
  reg [3:0]  write_strb;
  reg write_data_for_ca;
  reg no_latency;
  reg [15:0] read_word;

  // -------------------------------------------------------------------------
  // Device-ID capture (board debug via Reveal)
  // -------------------------------------------------------------------------
  // Sticky snapshot of the Device Identification registers, read once during
  // init (after the CR writes) through the normal read datapath but with a
  // register-space CA.  Probe these hierarchically in Reveal Inserter, e.g.
  //   u_hyperram_mc/controller/hw_dbg_id0[15:0]
  //   u_hyperram_mc/controller/hw_dbg_id1[15:0]
  //   u_hyperram_mc/controller/hw_dbg_id_valid
  reg [15:0] hw_dbg_id0;      // Device ID register 0 (e.g. 0x0E76 / 0x1FF1)
  reg [15:0] hw_dbg_id1;      // Device ID register 1 (e.g. 0x0009 / 0x0000)
  reg        hw_dbg_id_valid; // 1 once both IDs have been captured
  reg        id_read_active;  // high while the init ID-read sequence runs
  reg        id_read_phase;   // 0 = reading ID0, 1 = reading ID1
  reg [2:0]  id_beat_cnt;     // counts read beats within one ID transaction
  // Which of the two ID reads of the current sequence delivered real data.
  // A read that misses its capture is completed by the read-stall watchdog
  // with filler beats; those are counted as beats but never stored, and they
  // keep hw_dbg_id_valid low, so a failed read cannot pass for an ID.
  reg [1:0]  id_got;
  // Read beat that carries the register data word.  The device drives the
  // register value on several consecutive beats after the read latency; the
  // first beat can be CA turnaround (X in sim on x16), so beat 2 is chosen as
  // it is stably valid across all configs (x16: beats 1-3, x8: beats 0-3).
  // trans_size for the ID read (10'd4) provides beats 0..3 of margin.
  localparam [2:0] ID_DATA_BEAT = 3'd2;

  // Drive the readback ports from the captured snapshot registers.
  assign hw_dbg_id0_o      = hw_dbg_id0;
  assign hw_dbg_id1_o      = hw_dbg_id1;
  assign hw_dbg_id_valid_o = hw_dbg_id_valid;


  // Control FSM. Power-up sequence: RESET# pulse, tVCS wait, CR0 and CR1
  // writes, optional Device-ID read, then idle. It owns the bus until it
  // reaches idle; the data FSM does nothing before that.
  always @(posedge clk_i or negedge rst_n)
    if(!rst_n) begin
      ctrl_state  <= ST_CTRL_0_RST;
      // Same reset value as MTR[3:0] in axil_if, so the shadow and the
      // register agree before the first init.
      mtr_latency_shadow <= INITIAL_LATENCY_C;
      ccr_reinit_ack     <= 1'b0;
      count_load  <= 1'b0 ;
      start_trans <= 1'b0 ;
      hyperam_reset_en <= 1'b1;   // RESET# held from reset through tRP; see reset_sent
      trans_wr    <= 1'b0 ;
      axi_cmd <= 1'b0;
      burst_left  <= 9'd0;
      burst_addr  <= 24'd0;
      trans_size  <= 10'd0;
      trans_hl_switch <= 10'd1;  //higher or lower 16 bits switch
      cmd_addr          <= 48'd0;
      write_word        <= 32'd0;
      write_strb        <= 4'b0000; //1 for mask
      write_data_for_ca <= 1'b1;
      no_latency  <= 1'b0 ;
      read_word   <= 16'd0;
      core_busy   <= 1'b1;
      hw_dbg_id0      <= 16'd0;
      hw_dbg_id1      <= 16'd0;
      hw_dbg_id_valid <= 1'b0;
      id_got          <= 2'b00;
      id_read_active  <= 1'b0;
      id_read_phase   <= 1'b0;
      id_beat_cnt     <= 3'd0;
    end else begin
      // One-cycle pulse; the IDLE branch re-asserts it on the cycle it accepts
      // a re-init request.
      ccr_reinit_ack <= 1'b0;
      case(ctrl_state)
        ST_CTRL_0_RST: begin
          hyperam_reset_en  <= 1'b1;
          count_value  <= TRP;
          count_load   <= 1'b1;
          if (count_finish_en == 1'b1) begin
            count_load  <= 1'b0;
            hyperam_reset_en <= 1'b0;
            ctrl_state <= ST_CTRL_1_POWERUP;
          end
        end
        ST_CTRL_1_POWERUP: begin
          count_value  <= mtr_ext_tvcs;
          count_load   <= 1'b1;
          if (count_finish_en == 1'b1) begin
            count_load <= 1'b0;
            // Proceed directly to CR0 write.  The old ST_CTRL_9/ST_CTRL_A
            // "dummy read" states used READ-addressed CA packets (CA[47]=1)
            // while simultaneously driving DQ as a host write (trans_wr=1),
            // causing bus contention with the device.  They were intended to
            // synchronize dual-x8 devices, but this is unnecessary because:
            //   (a) both devices share CLK/CA so they always receive the same
            //       bus transactions simultaneously, and
            //   (b) the CR0 write below programs fixed 2x latency (CR0[3]=1),
            //       which matches the device POR default — no pre-sync needed.
            // Latch the latency actually about to be programmed. Everything
            // downstream -- the CR0 write word and the decoded `latency` --
            // reads this shadow, so the controller and the device can never
            // disagree about the setting.
            mtr_latency_shadow <= mtr_latency;
            ctrl_state <= ST_CTRL_2_SET_CR0;
          end
        end
        ST_CTRL_2_SET_CR0: begin
          start_trans   <= 1'b1;
          trans_wr      <= 1'b1;
          axi_cmd <= 1'b0;
          trans_size    <= 10'd1;
          write_strb    <= 4'hF;  // unmask all bytes for CR0 register write
          cmd_addr      <= CR0_WRITE;
          //write_word    <= {1'b1, 3'b000, 4'b1111, mtr_latency, ~ccr_dynamic_latency_en, 1'b1, 2'b11};
          //set to fixed 2 times latency to make sure two hyperrams have same sequence (otherwise, for one access, there may be the case one hyperam require 1 latency, another needs two times)
          // CR0[3] = 1'b1 -> FIXED 2x latency, deliberately hardcoded. See the
          // CCR[27] note in axil_if for why the variable-latency option is not
          // offered, and rd_win_start below for what depends on it.
          write_word[15:0] <= {1'b1, 3'b111, 4'b1111, mtr_latency_shadow, 1'b1, 1'b1, 2'b10};
          no_latency    <= 1'b1;
          if (trans_done) begin
            start_trans <= 1'b0;
            ctrl_state  <= ST_CTRL_3_SET_CR1;
          end
        end
        ST_CTRL_3_SET_CR1: begin
          start_trans   <= 1'b1;
          trans_wr      <= 1'b1;
          axi_cmd <= 1'b0;
          trans_size    <= 10'd1;
          write_strb    <= 4'hF;  // unmask all bytes for CR1 register write
          cmd_addr      <= CR1_WRITE;
          // CR1[15:7]=111111111 (reserved, DS requires '1' for future compat)
          // CR1[6]=1 (single-ended CK; design drives CK only, not differential CK/CK#)
          // CR1[5]=0 (normal op), CR1[4:2]=000 (full array refresh)
          // CR1[1:0]=10 (write-ignored; read-only refresh-interval field)
          write_word[15:0]    <= {9'b1_1111_1111, 1'b1, 1'b0, 3'b000, 2'b10};
          no_latency    <= 1'b1;
          if (trans_done) begin
            id_read_active  <= 1'b1;
            id_read_phase   <= 1'b0;
            id_got          <= 2'b00;
            hw_dbg_id_valid <= 1'b0;
            ctrl_state  <= ST_CTRL_E_RD_ID;
            start_trans <= 1'b0;
          end
        end
        // Set up a register-space READ of the Device ID register, then hand off
        // to the proven read machinery (ST_CTRL_6/7/8) so trans_size decrement,
        // CS# hold, capture and drain all behave exactly like a memory read.
        // CA = {read=1, register=1, linear=1, 0..., addr=id_read_phase}.
        ST_CTRL_E_RD_ID: begin
          core_busy   <= 1'b1;
          start_trans <= 1'b1;
          trans_wr    <= 1'b0;                       // read
          axi_cmd <= 1'b0;
          trans_size  <= 10'd4;                      // margin for register data beat
          cmd_addr    <= {3'b111, 44'd0, id_read_phase};
          no_latency  <= 1'b0;                       // register read uses latency
          id_beat_cnt <= 3'd0;
          ctrl_state  <= ST_CTRL_6_LATENCY_SYNC;
        end
        ST_CTRL_4_IDLE: begin
          no_latency    <= 1'b0;
          if(data_state == ST_DATA_IDLE)
            core_busy   <= 1'b0;
          if(local_valid)
            ctrl_state  <= ST_CTRL_5_CMD_PREPARE;
          // Re-initialise on request, but only from a genuinely quiet core:
          // no data transaction in flight and no command arriving this cycle.
          // Re-enter SET_CR0, not POWERUP -- the device is long past tVCS and
          // re-running the reset pulse would cost 150 us for nothing.
          // Latch the new latency here, exactly as the first init does.
          else if (ccr_reinit_req && (data_state == ST_DATA_IDLE)) begin
            mtr_latency_shadow <= mtr_latency;
            ccr_reinit_ack     <= 1'b1;
            core_busy          <= 1'b1;
            ctrl_state         <= ST_CTRL_2_SET_CR0;
          end
        end
        ST_CTRL_5_CMD_PREPARE: begin
          core_busy     <= 1'b1;
          start_trans   <= 1'b1;
          trans_wr      <= local_wr;
          axi_cmd <= 1'b1;
          // tCSM: cap burst length to the maximum that keeps CS# low within tCSM.
          // mtr_ext_tcsm[0] selects temperature grade: 0 = 85 °C (4 µs), 1 = 105 °C (1 µs).
          // Both directions move exactly the AXI beat count. A write's data
          // phase ends on its last W handshake, so a count rounded up to a
          // power of two would wait for beats the master never sends; a read
          // rounded up would return words after RLAST. This is the first
          // segment; anything beyond the tCSM cap goes out in later ones.
          trans_size    <= cmd_seg;
          burst_left    <= cmd_beats[8:0] - cmd_seg[8:0];
          burst_addr    <= local_addr + {14'd0, cmd_seg};
          cmd_addr      <= mem_ca(local_wr, local_addr);
          ctrl_state    <= ST_CTRL_6_LATENCY_SYNC;
        end
        ST_CTRL_6_LATENCY_SYNC: begin
          write_word <= local_wdata;
          write_strb <= local_wstrb;
          write_data_for_ca <= 1'b0;
          //write_word   <= wdata_higher;
          //write_strb   <= wstrb_higher;
          if (ctrl_data_sync_latency) begin
            ctrl_state  <= ST_CTRL_7_LINEAR_TRANSFER;
          end
        end
        ST_CTRL_7_LINEAR_TRANSFER: begin
          if (wdata_from_axi) begin
            // One beat per W handshake, however far apart they arrive. The TX
            // FIFO is store-and-forward -- tx_ready rises only once the whole
            // transaction is queued -- so gaps here never reach the bus.
            if (local_wvalid) begin
              write_word <= local_wdata;
              write_strb <= local_wstrb;
              trans_size <= trans_size - 1'd1;
              if (trans_size == 10'd1)
                ctrl_state <= ST_CTRL_8_DONE;
            end
          end
          else begin
            if (trans_size == 10'd1) begin
              ctrl_state  <= ST_CTRL_8_DONE;
            end
            write_word   <= local_wdata;
            write_strb   <= local_wstrb;
            trans_size   <= trans_size - 1'd1;
          end
        /*
          if (trans_hl_switch) begin
            write_word   <= wdata_lower;
            write_strb   <= wstrb_lower;

          end
          else begin
            write_word   <= wdata_higher;
            write_strb   <= wstrb_higher;
          end
          trans_hl_switch <= ~trans_hl_switch;
        */
        end
      ST_CTRL_8_DONE: begin
        //trans_hl_switch   <= 1'b1;
        write_data_for_ca <= 1'b1;
        if (trans_done) begin
          start_trans <= 1'b0;
          // tRWR: after a read, hold CS# high for at least TRWR_MIN_CYCLES clk_i
          // cycles before the next transaction to satisfy the 35 ns read-to-write
          // recovery requirement.  Writes can proceed directly to IDLE.
          if (~trans_wr) begin
            count_value <= TRWR_MIN_CYCLES[15:0];
            count_load  <= 1'b1;
            ctrl_state  <= ST_CTRL_D_RWR_WAIT;
          end else if (axi_cmd && (burst_left != 9'd0))
            ctrl_state  <= ST_CTRL_A_SEG_NEXT;
          else
            ctrl_state  <= ST_CTRL_4_IDLE;
        end
      end
      // Next segment of a burst longer than the tCSM cap: same direction, a
      // fresh CA at the advanced address, and never through IDLE, so core_busy
      // stays high and no other command can land between segments.
      ST_CTRL_A_SEG_NEXT: begin
        start_trans <= 1'b1;
        trans_size  <= burst_seg;
        cmd_addr    <= mem_ca(trans_wr, burst_addr);
        burst_left  <= burst_left - burst_seg[8:0];
        burst_addr  <= burst_addr + {14'd0, burst_seg};
        ctrl_state  <= ST_CTRL_6_LATENCY_SYNC;
      end
      ST_CTRL_D_RWR_WAIT: begin
        count_load <= 1'b0;
        if (count_finish_en) begin
          if (id_read_active) begin
            if (id_read_phase == 1'b0) begin
              id_read_phase <= 1'b1;         // now read ID1
              ctrl_state    <= ST_CTRL_E_RD_ID;
            end else begin
              id_read_active  <= 1'b0;
              hw_dbg_id_valid <= &id_got;
              ctrl_state      <= ST_CTRL_4_IDLE;
            end
          end else if (axi_cmd && (burst_left != 9'd0))
            ctrl_state <= ST_CTRL_A_SEG_NEXT;
          else
            ctrl_state <= ST_CTRL_4_IDLE;
        end
      end
      endcase

      // Capture the Device ID from the read datapath.  During the init ID read
      // each returned beat pulses local_rvalid; the register data word lands on
      // beat ID_DATA_BEAT (earlier beats are CA/turnaround).  Snapshot it into
      // the sticky hw_dbg_id* registers for Reveal.
      //
      // The ID register value is returned byte-serially on the low byte lane as
      // two DDR beats, most significant byte first. The PHY packs the first
      // beat of each pair into the upper half, so local_rdata[15:0] is the
      // register value as it stands (e.g. 0x0E76 / 0x0009); no reordering.
      if (id_read_active && local_rvalid) begin
        if ((id_beat_cnt == ID_DATA_BEAT) && !local_rerr) begin
          if (id_read_phase == 1'b0)
            hw_dbg_id0 <= local_rdata[15:0];
          else
            hw_dbg_id1 <= local_rdata[15:0];
          id_got[id_read_phase] <= 1'b1;
        end
        id_beat_cnt <= id_beat_cnt + 3'd1;
      end
    end

  // RESET# level last queued to the TX FIFO. The data FSM queues a RESET#
  // entry whenever the control FSM's request differs from it, so a change
  // made while the data FSM is still waiting on the previous one is taken on
  // its return to idle instead of being lost the way a one-cycle edge is.
  // It, the request and the pin (reset_raw) all reset ASSERTED, so the first
  // entry after a reset is the deassert that ends the tRP pulse -- even when
  // clk0 comes out of reset after that count has run out.
  reg reset_sent;
//--------------------------------------------//
//     Logic for data transfer with PHY       //
//--------------------------------------------//
  //FSM for data flow
  // clk0 side of the TX FIFO. Nothing waits on it: a replay ends on its
  // last-entry mark, because entries can reach Q with Empty still high.
  wire tx_fifo_empty;
  wire tx_fifo_full;    // AXI side; checked in simulation only

  // LANE_BITS, HALFWORD, and all timing localparams are declared earlier in the
  // module (before the ctrl FSM always block) so that QuestaSim sees them before
  // their first use.  References here in the data-path section are valid.

  // Must span ALL devices (2 edges x HYPERRAM_NUM modules x DQ_IO_NUM), not just
  // one device.  For the dual-x8 (2.0) config this carries the full 32-bit word
  // across both modules; sizing it to 2*DQ_IO_NUM (=16) truncated each beat to its
  // lower 16 bits and never drove module 1 (data or command).  Held as a full
  // 32-bit word here (and in the tx FIFO) regardless of LANE_BITS; the TX
  // de-gearbox narrows it to 16 bits/cycle when HALFWORD.
  reg [31:0]                    dq_rawdata_o_c2phy;
  reg [3:0]                     rwds_o_c2phy;  // full 4-bit strobe (de-gearbox picks halves)
  reg [HYPERRAM_NUM-1:0]        csn_raw_c2phy;
  reg [HYPERRAM_NUM-1:0]        reset_raw_c2phy;
  reg [HYPERRAM_NUM-1:0]        clk_en_c2phy;
  reg [HYPERRAM_NUM-1:0]        clk_post_en_c2phy;
  reg [HYPERRAM_NUM-1:0]        dq_out_en_c2phy;
  reg [HYPERRAM_NUM-1:0]        rwds_out_en_c2phy;
  reg                           is_data_c2phy; // 1 = write-data entry (split over 2 cycles when HALFWORD)
  reg tx_fifo_wr_en;
  // Replay handshake with clk0. tx_req_tog flips once per queued transaction,
  // so it cannot be missed at any clock ratio the way a one-cycle pulse can.
  // tx_last_c2phy marks the transaction's final TX FIFO entry; clk0 flips
  // tx_ack_tog once it has drained that entry, and tx_acked holds the news
  // until the next transaction starts.
  reg       tx_req_tog;
  reg       tx_last_c2phy;
  wire tx_ack_s;      // tx_ack_tog, retimed into this domain by the library
  reg  tx_ack_s_q;    // one more cycle, for the edge detect below
  wire      tx_ack_ev = tx_ack_s_q ^ tx_ack_s;
  reg       tx_acked;

  reg [2 * HYPERRAM_NUM - 1:0]  rwds_i_phy2c;
  wire [3:0]  rx_fifo_rwds_sys;
  wire [31:0] rx_fifo_dq_sys;
  wire rx_fifo_empty;
  wire rx_fifo_full;
  reg rx_fifo_empty_ff0;
  wire rx_fifo_rd_en;
  reg [9:0] rx_trans_size;

  // Read completion. clk0 writes at most rx_trans_size words into the RX FIFO
  // and, once its capture can no longer produce a word, flips rx_done_tog and
  // leaves the shortfall in rx_miss_h. Every word it wrote is popped as data
  // and the shortfall goes out as error beats, so a read ends exactly when its
  // last word is accounted for -- no timeout, at any clock ratio. A read that
  // captured nothing is all shortfall, and without this it would hold
  // core_busy high for good and lock out every later AXI access.
  wire rx_done_s;      // rx_done_tog, retimed into this domain by the library
  reg  rx_done_s_q;    // one more cycle, for the edge detect below
  wire       rx_done_ev = rx_done_s_q ^ rx_done_s;
  reg        rx_done_seen;
  reg  [9:0] rx_miss;
  wire [9:0] rx_miss_h;
  wire       rd_short = rx_done_seen && (rx_miss != 10'd0) && (rx_trans_size == rx_miss);
  wire       rd_fill_pop;    // deliver one owed word as an error beat
  // HALFWORD (single-x8) read data-beat counter.  Each 32-bit word occupies two
  // HyperBus cycles on an 8-bit lane, so the read data window must run
  // 2 x rx_trans_size beats (plus a small margin) to capture enough 16-bit
  // halves for the RX gearbox to assemble rx_trans_size full 32-bit words.
  // (In 32-bit configs HALFWORD=0 and this counter is unused.)
  // rd_win_cnt bounds the read capture window; local_wvalid_ff0 delays the
  // write-valid so the FSM sees it aligned with the data it qualifies.
  reg [10:0] rd_win_cnt;
  reg local_wvalid_ff0;
  always @(posedge clk_i or negedge rst_n)
  if(!rst_n) begin
    local_wvalid_ff0 <= 1'b0;
  end
  else begin
    local_wvalid_ff0 <= local_wvalid;
  end

  // clk0 leaves reset a couple of its own cycles after rst_n, through
  // lclk_rstn_sync, and the TX FIFO's read side with it. An entry written
  // before then can be lost -- the Avant FIFO drops writes made while its read
  // side is in reset -- so the data FSM starts nothing until the release has
  // been seen here.
  //
  // The crossing samples hb_alive, not hyperbus_rstn itself: Radiant's CDC
  // rule (error 35811202) lets the last register of a synchroniser chain feed
  // another synchroniser only if that is its one load, and hyperbus_rstn
  // resets the whole clk0 side.
  reg hb_alive;
  always @(posedge hyperbus_clk_i or negedge hyperbus_rstn)
    if (!hyperbus_rstn)
      hb_alive <= 1'b0;
    else
      hb_alive <= 1'b1;

  wire hb_up;
  lscc_sync #(.SYNC_STAGE(2), .DEST_RST_MODE("ASYNC"), .RST_INIT(1'b0))
    u_hb_up_sync (.in_data(hb_alive), .dest_rst_n(rst_n), .dest_clk(clk_i), .out_data(hb_up));

  // Data FSM. One pass per transaction: CS# low, three CA beats out over DQ,
  // latency wait (doubled if the memory asserted RWDS during CA), then the
  // write-data stream or the read-capture window, then CS# high observing
  // tRWR before the next access.
  always @(posedge clk_i or negedge rst_n)
    if(!rst_n) begin
      data_state     <= ST_DATA_IDLE;
      trans_done     <= 1'b0;
      double_latency <= 1'b0;
      start_latency  <= 1'b0;
      ctrl_data_sync_latency  <= 1'b0;
      tx_fifo_wr_en  <= 1'b0;
      tx_req_tog     <= 1'b0;
      tx_last_c2phy  <= 1'b0;
      tx_acked       <= 1'b0;
      reset_sent     <= 1'b1;
      phy_rst(1'b1);
      rwds_i_phy2c       <= 4'd0;
      rx_trans_size      <= 10'd0;
      rd_win_cnt         <= 11'd0;
      local_rvalid       <= 1'b0;
      local_rerr         <= 1'b0;
      csr_rsamperr       <= 1'b1;
      is_data_c2phy      <= 1'b0;
      rx_done_seen       <= 1'b0;
      rx_miss            <= 10'd0;
    end else begin
      // Read-data valid is the FIFO pop strobe delayed by ONE cycle. The RX FIFO
      // (hb_fifo, FWFT with REGMODE = 1) puts each popped word on Q the cycle
      // after its pop, so combinational local_rdata (= Q) is aligned with a
      // single-cycle-delayed valid. (A 2-cycle pipeline here, which matched an
      // older reg-mode FIFO with two cycles of output latency, dropped the first
      // burst beat and appended a stale/X beat at the tail -- the 0x..3c
      // last-word read failures.)
      local_rvalid <= rx_fifo_rd_en | rd_fill_pop;
      local_rerr   <= rd_fill_pop;
      // Default: not a write-data entry.  word_send re-asserts this in the data
      // phase so the TX de-gearbox knows which FIFO entries to split (HALFWORD).
      is_data_c2phy <= 1'b0;
      tx_last_c2phy <= 1'b0;
      if (tx_ack_ev)
        tx_acked <= 1'b1;
      // rx_miss_h is stable from before rx_done_tog flips until the next
      // read's replay request, which cannot happen before this read completes.
      if (rx_done_ev) begin
        rx_done_seen <= 1'b1;
        rx_miss      <= rx_miss_h;
      end
      case(data_state)
        ST_DATA_IDLE: begin
          trans_done    <= 1'b0;
          ctrl_data_sync_latency  <= 1'b0;
          tx_fifo_wr_en <= 1'b0;
          if(hb_up && start_trans && (trans_done == 1'b0)) begin
            //CA0
            tx_fifo_wr_en  <= 1'b1;
            rx_trans_size <= trans_size;
            tx_acked      <= 1'b0;
            rx_done_seen  <= 1'b0;
            enable_csclk();
            data_state <= ST_DATA_0B_LEAD;
          end
          else if (hb_up && (hyperam_reset_en != reset_sent)) begin
            tx_fifo_wr_en  <= 1'b1;
            hyperram_rst(hyperam_reset_en);
            reset_sent     <= hyperam_reset_en;
            tx_acked       <= 1'b0;
            data_state <= ST_DATA_X_RESET;
          end
        end
        // The write enable raised in IDLE is still high, so the RESET# entry
        // goes into the FIFO twice; the second copy carries the last-entry mark.
        ST_DATA_X_RESET: begin
            tx_req_tog    <= ~tx_req_tog;
            tx_last_c2phy <= 1'b1;
            data_state    <= ST_DATA_5_RST_WAIT;
        end
        ST_DATA_5_RST_WAIT: begin
            tx_fifo_wr_en <= 1'b0;
            if (tx_acked)
              data_state <= ST_DATA_IDLE;
        end
        ST_DATA_0B_LEAD: begin
          // Extra CS#-low lead beat (FWFT fall-through compensation). CK has
          // not started and nothing drives the bus, so the DQ drivers already
          // turn on here with the CA0 word, a HyperBus cycle ahead of the
          // first CK edge: the pad's enable gets a period of margin over the
          // first CA beat, as it does over the first data beat in
          // ST_DATA_4_LATENCY. RWDS stays released; the device drives it
          // through the CA.
          tx_fifo_wr_en <= 1'b1;
          ca_send(cmd_addr[47:32], 1'b0, 2'b00, 1'b1);
          data_state <= ST_DATA_1_CA0;
        end
        ST_DATA_1_CA0: begin
          ca_send(cmd_addr[47:32], 1'b0, 2'b00, 1'b1);
          //non Register Write, need to check latency
          if (no_latency == 1'b0) begin
/*
            rx_fifo_rd_en <= 1'b1;
            word_read(dq_rawdata_in, rwds_in);
            if (rwds_in == 2'b11)
              double_latency <= 1'b1;
*/
            double_latency <= 1'b1;  //only support fixed double latency for now.
          end
          data_state <= ST_DATA_2_CA1;
        end
        ST_DATA_2_CA1: begin
          ca_send(cmd_addr[31:16], 1'b0, 2'b00, 1'b1);
          data_state <= ST_DATA_3_CA2;
        end
        ST_DATA_3_CA2: begin
          ca_send(cmd_addr[15:0], 1'b0, 2'b00, 1'b1);
          if (no_latency) //Register Write
            data_state <= ST_DATA_6_WRITE;
          else begin
            data_state <= ST_DATA_4_LATENCY;
          end
        end
        ST_DATA_4_LATENCY: begin
          // DQ high-Z through the latency, except on its last cycle of a
          // write: there the DQ drivers already turn on, one HyperBus cycle
          // ahead of the first data beat. Nothing else drives DQ during a
          // write's latency (the device drives only RWDS, and that only
          // through the CA), so the early turn-on meets no contention, and
          // it gives the pad's enable a whole period of margin over the
          // data where the device's first sample left it a quarter of one.
          // The word on the bus during that cycle is the CA2 word, which
          // the device ignores.
          ca_send(cmd_addr[15:0], ~(trans_wr & (latency_count == 4'd3)), 2'b00, 1'b0);
          start_latency <= 1'b1;
          if (latency_count == 4'd4)
            ctrl_data_sync_latency <= 1'b1;
          if (latency_count == 4'd3) begin
            start_latency <= 1'b0;
            if(trans_wr)
              data_state <= ST_DATA_6_WRITE;
            else begin
              data_state <= ST_DATA_7_READ_DUMMY;
              // HALFWORD: 2 bus cycles per 32-bit word + 4 beats margin so the RX
              // gearbox always yields >= rx_trans_size merged words (the
              // capture keeps only rx_trans_size of them).
              rd_win_cnt <= {rx_trans_size, 1'b0} + 11'd4;
            end
          end
        end
        ST_DATA_6_WRITE: begin
          word_send(write_word, write_data_for_ca, write_strb, local_wvalid_ff0);
          // An AXI write ends the cycle after its last beat is accepted, which
          // is the cycle word_send pushes that beat. A register write is one
          // CA-style entry and ends at once.
          if (!wdata_from_axi || (trans_size == 10'd0))
            data_state <= ST_DATA_8_CLEANUP1;
        end
        ST_DATA_7_READ_DUMMY: begin
          enable_read();
          if (HALFWORD == 1) begin
            // Single-x8: run 2 bus cycles per 32-bit word (rd_win_cnt beats) so
            // the device is clocked long enough for the RX gearbox to assemble
            // every requested 32-bit word from its two 16-bit halves.
            if (rd_win_cnt <= 11'd1)
              data_state <= ST_DATA_8_CLEANUP1;
            else
              rd_win_cnt <= rd_win_cnt - 11'd1;
          end
          else if(trans_size == 10'd1) begin
            data_state <= ST_DATA_8_CLEANUP1;
          end
        end
        // The two CLEANUP entries are what put CS# back HIGH and release the
        // bus, so they MUST reach the TX FIFO. Forcing the write enable here is
        // not belt-and-braces: on a write, word_send drives tx_fifo_wr_en from
        // the W handshake, so its value on entry here depends on when the last
        // beat arrived and cannot be relied on. Were it low, the CS#-high entry
        // would be dropped, and with it the last-entry mark that ends the
        // replay: clk0 would never acknowledge, CS# would stay low, and the FSM
        // would wait in ST_DATA_A_DONE with core_busy stuck high, rejecting
        // every later AXI access at the address phase.
        //
        // Observed on a 64-beat write followed by a 64-beat read; 16-beat
        // bursts happened to line up and survived, which is why this looks
        // length-dependent rather than systematic. Reads were always safe
        // because tx_fifo_wr_en stays high from ST_DATA_IDLE through cleanup.
        ST_DATA_8_CLEANUP1: begin
          phy_rst(1'b0);
          tx_fifo_wr_en <= 1'b1;
          data_state <= ST_DATA_9_CLEANUP2;
        end
        ST_DATA_9_CLEANUP2: begin
          phy_rst(1'b1);
          tx_fifo_wr_en <= 1'b1;
          tx_last_c2phy <= 1'b1;
          tx_req_tog    <= ~tx_req_tog;
          data_state <= ST_DATA_A_DONE;
        end
        ST_DATA_A_DONE: begin
          tx_fifo_wr_en <= 1'b0;
          if(trans_wr) begin
            if (tx_acked) begin
              trans_done <= 1'b1;
              data_state <= ST_DATA_IDLE;
            end
          end
          else begin
            if(rx_fifo_empty_ff0 == 1'b0)
              data_state <= ST_DATA_B_POST_READ;
            else if (rd_short)
              data_state <= ST_DATA_F_RD_STALL;
          end
        end
        ST_DATA_B_POST_READ: begin
          rwds_i_phy2c <= rx_fifo_rwds_sys;
          if (rx_fifo_rwds_sys != 4'b0101)
            csr_rsamperr <= 1'b1;
          // Pop exactly trans_size words (matches what the PHY wrote), so the FIFO
          // read pointer stays aligned with the write pointer across bursts.
          // Count only ACTUAL pops (rx_fifo_rd_en gates on !empty) so the read is
          // self-timed and never pops past the data that has actually crossed into
          // the read clock domain.
          if (rx_fifo_rd_en)
            rx_trans_size <= rx_trans_size - 10'd1;
          // All words popped and the single-stage valid pipeline flushed (last beat
          // delivered).
          if (rx_trans_size == 10'd0 && local_rvalid == 1'b0) begin
            data_state <= ST_DATA_C_RD_END;
          end
          else if (rd_short && !rx_fifo_rd_en)
            data_state <= ST_DATA_F_RD_STALL;
        end
        ST_DATA_F_RD_STALL: begin
          // The owed words go out as error beats, under the same credit as
          // real data, so the master gets every beat it asked for.
          if (rd_fill_pop)
            rx_trans_size <= rx_trans_size - 10'd1;
          if (rx_trans_size == 10'd0 && local_rvalid == 1'b0)
            data_state <= ST_DATA_C_RD_END;
        end
        ST_DATA_C_RD_END: begin
          // The capture never writes more than the read asked for, so once it
          // has finished and every word is out the RX FIFO is empty and the
          // next read starts clean.
          if (rx_done_seen && tx_acked) begin
            data_state <= ST_DATA_IDLE;
            trans_done <= 1'b1;
          end
        end
      endcase
    end

  task hyperram_rst;
    input  [15:0] enable;
    begin
      if(enable)
        reset_raw_c2phy   <= 2'b00;
      else
        reset_raw_c2phy   <= 2'b11;
    end
  endtask

  task phy_rst;
    input  [15:0] full;
    begin
      clk_en_c2phy        <= 2'b11; // 0 for output, 1 for input
      dq_rawdata_o_c2phy  <= 32'h0000;
      dq_out_en_c2phy     <= 2'b11;
      rwds_o_c2phy        <= 4'b0000;
      rwds_out_en_c2phy   <= 2'b11;
      // CS# rises here, in the same entry that stops CK, on both cleanup
      // entries. The PHY launches it from clk270 (u_cs in hyperbus_phy.v), so
      // at the pad it rises a half clk0 period after the last CK falling edge,
      // which is how long the memory is told to keep driving the last beat
      // before it may release (tOZ/tDSZ have a maximum but no minimum). The
      // reasoning and the figures are with u_cs.
      //
      // Do not lengthen that by an idle cycle. A revision that held CS# low
      // through the first cleanup entry (CK already stopped) passed every
      // simulation against the s27ks0641 model, and on the LFMXO5-65T board
      // (2026-10-19) no read completed afterwards: the controller saw no RWDS
      // edge inside its window on any read, from the ID read at init onward,
      // and TOBS read 0. The bus was not probed and the cause was not
      // isolated (the datasheet permits an idle clock with CS# low). If more
      // margin is ever needed, keep CK running for another cycle instead.
      csn_raw_c2phy     <= 2'b11;
      if(full) begin
        reset_raw_c2phy   <= 2'b11;
      end
      if (full)
        clk_post_en_c2phy <= 2'b11;
      else
        clk_post_en_c2phy <= 2'b00;
    end
  endtask

  task enable_csclk;
    begin
      csn_raw_c2phy      <= 2'b00;
      clk_en_c2phy       <= 2'b00;
      clk_post_en_c2phy  <= 2'b00;
    end
  endtask


  task ca_send;
    input [15:0] word_in;
    input        word_dir;
    input [1:0]  rwds_in;
    input        rwds_dir;
    begin
      csn_raw_c2phy             <= 2'b00;
      clk_en_c2phy              <= 2'b00;
      clk_post_en_c2phy         <= 2'b00;
      dq_rawdata_o_c2phy        <= {word_in, word_in};
      dq_out_en_c2phy           <= {word_dir, word_dir};
      rwds_o_c2phy              <= {rwds_in, rwds_in};
      rwds_out_en_c2phy         <= {rwds_dir, rwds_dir};
    end
  endtask

  task word_send;
    input [31:0] word_in;
    input        ca_data;
    input [3:0]  rwds_in;
    input        data_valid;
    begin
      csn_raw_c2phy        <= 2'b00;
      clk_en_c2phy         <= 2'b00;
      clk_post_en_c2phy    <= 2'b00;
      dq_out_en_c2phy      <= 2'b00;
      rwds_out_en_c2phy    <= 2'b00;
      if (ca_data) begin
        dq_rawdata_o_c2phy <= {word_in[15:0], word_in[15:0]};
        rwds_o_c2phy       <= 4'b0000;
      end
      else begin
        dq_rawdata_o_c2phy <= word_in;
        is_data_c2phy      <= 1'b1;  // mark as write-data: TX de-gearbox splits over 2 cycles when HALFWORD
        if (data_valid) begin
          tx_fifo_wr_en <= 1'b1;
        end else begin
          tx_fifo_wr_en <= 1'b0;
        end
      rwds_o_c2phy         <= rwds_in;
      end
    end
  endtask

  task enable_read;
    begin
      csn_raw_c2phy     <= 2'b00;
      clk_en_c2phy      <= 2'b00;
      clk_post_en_c2phy <= 2'b00;
      dq_out_en_c2phy   <= 2'b11;
      rwds_out_en_c2phy <= 2'b11;
    end
  endtask


  wire [49:0] tx_packed_data_sys;
  wire [49:0] tx_packed_data_phy;
  assign tx_packed_data_sys[31:0]  = dq_rawdata_o_c2phy;
  assign tx_packed_data_sys[35:32] = rwds_o_c2phy;
  assign tx_packed_data_sys[48]    = is_data_c2phy;  // TX de-gearbox split marker (HALFWORD)
  assign tx_packed_data_sys[49]    = tx_last_c2phy;  // final entry of a transaction

  generate
    genvar i;
    for (i = 0; i < HYPERRAM_NUM ; i = i + 1) begin: mapping
      //bit 37:36 for csn_raw
      assign tx_packed_data_sys[36 + i] = csn_raw_c2phy[i];
      //bit 39:38 for reset
      assign tx_packed_data_sys[38 + i] = reset_raw_c2phy[i];
      //bit 41:40 for clk_en
      assign tx_packed_data_sys[40 + i] = clk_en_c2phy[i];
      //bit 43:42 for dq_out_en
      assign tx_packed_data_sys[42 + i] = dq_out_en_c2phy[i];
      //bit 45:44 for rwds_out_en
      assign tx_packed_data_sys[44 + i] = rwds_out_en_c2phy[i];
      //bit 47:46 for clk_post_en
      assign tx_packed_data_sys[46 + i] = clk_post_en_c2phy[i];
    end
  endgenerate

  // tx_req_tog flips in the AXI domain once the TX FIFO holds a complete
  // transaction. clk0 edge-detects it and sets tx_ready_flag, which holds the
  // FIFO's RdEn high until the entry marked last is on Q; tx_ack_tog then
  // flips back to the AXI domain. Q is watched, not Empty: the marked entry
  // is written the clk_i cycle after the request flips, so when clk0 is much
  // faster than clk_i the drain is running before that entry is in the FIFO,
  // and only the mark on Q says the transaction is over. A drain starts with
  // the previous transaction's marked entry still on Q, so the mark counts
  // only after an unmarked entry of this one has been seen -- every
  // transaction has at least one ahead of its last.
  wire tx_req_s;      // tx_req_tog, retimed into this domain by the library
  reg  tx_req_s_q;    // one more cycle, for the edge detect below
  lscc_sync #(.SYNC_STAGE(2), .DEST_RST_MODE("ASYNC"), .RST_INIT(1'b0))
    u_tx_req_sync (.in_data(tx_req_tog), .dest_rst_n(hyperbus_rstn), .dest_clk(hyperbus_clk_i), .out_data(tx_req_s));
  wire      tx_req_ev = tx_req_s_q ^ tx_req_s;
  reg tx_ready_flag, tx_ready_flag_ff0, tx_ready_flag_ff1;
  reg tx_new_seen;
  reg tx_ack_tog;
  // Its synchroniser lives here, not beside tx_ack_s above: naming tx_ack_tog
  // before this declaration would infer an implicit net and make the
  // line below a redeclaration.
  lscc_sync #(.SYNC_STAGE(2), .DEST_RST_MODE("ASYNC"), .RST_INIT(1'b0))
    u_tx_ack_sync (.in_data(tx_ack_tog), .dest_rst_n(rst_n), .dest_clk(clk_i), .out_data(tx_ack_s));

  // ---- TX de-gearbox (HALFWORD / single-x8) -------------------------------
  // Each write-data FIFO entry (Q[48]=1) is emitted over two HyperBus cycles:
  // low 16 bits then high 16 bits.  The read pointer is held for the low-half
  // cycle so the same entry stays at Q for both cycles.  CA/control entries
  // (Q[48]=0) advance every cycle.  In 32-bit configs HALFWORD=0, so this
  // reduces to RdEn = tx_ready_flag (original one-entry-per-cycle drain).
  wire tx_is_data_q  = tx_packed_data_phy[48];
  reg  tx_half;                                   // 0 = low 16 bits, 1 = high 16 bits
  wire tx_split      = (HALFWORD == 1) && tx_is_data_q;
  wire tx_fifo_rd_en = tx_ready_flag & ~(tx_split & ~tx_half);

  always @(posedge hyperbus_clk_i or negedge hyperbus_rstn)
    if(!hyperbus_rstn) begin
      tx_req_s_q <= 1'b0;
      tx_ready_flag <= 1'b0;
      tx_new_seen   <= 1'b0;
      tx_ack_tog    <= 1'b0;
    end
    else begin
      tx_req_s_q <= tx_req_s;
      if (tx_req_ev) begin
        tx_ready_flag <= 1'b1;
        tx_new_seen   <= 1'b0;
      end
      else if (tx_ready_flag) begin
        if (!tx_packed_data_phy[49])
          tx_new_seen <= 1'b1;
        else if (tx_new_seen) begin
          tx_ready_flag <= 1'b0;
          tx_ack_tog    <= ~tx_ack_tog;
        end
      end
    end
  always @(posedge hyperbus_clk_i or negedge hyperbus_rstn)
    if(!hyperbus_rstn) begin
      tx_ready_flag_ff0 <= 1'b0;
      tx_ready_flag_ff1 <= 1'b0;
    end
    else begin
      tx_ready_flag_ff0 <= tx_ready_flag;
      tx_ready_flag_ff1 <= tx_ready_flag_ff0;
    end

  always @(posedge hyperbus_clk_i or negedge hyperbus_rstn)
    if(!hyperbus_rstn)
      tx_half <= 1'b0;
    else if (tx_ready_flag & tx_split)
      tx_half <= ~tx_half;
    else
      tx_half <= 1'b0;

  // ---- TX FIFO -----------------------------------------------------------
  // Carries the packed 50-bit PHY word (data plus CS#/clock/OE/reset control
  // and the split and last-entry marks) from the AXI domain into clk0.
  // Gray-pointer CDC is internal to the core.
  //
  // FWFT_EN = 1, REGMODE = 1, as the RX FIFO: the drain above, the HALFWORD
  // de-gearbox and ST_DATA_0B_LEAD are timed to the clk0 cycle in which each
  // entry reaches Q, and a setting that moves entries to other cycles breaks
  // them. FAMILY is ARCH, not the raw device string. HARD_IP and the Synplify
  // requirement: see the RX FIFO.
  //
  // FWFT_REG_EN = 1 HERE AND 0 ON THE RX FIFO, for timing. In an SoC on
  // LFMXO5-65T sp8 the EBR-to-flop hop out of this FIFO missed 200 MHz by
  // 0.351 ns across 7 endpoints (20 at the 0 degree corner). FIFO16K's
  // clock-to-out is 3.862 ns of a 5 ns period -- 77% of it, and not something
  // this IP can change -- which left the 1.074 ns route and -0.659 ns of clock
  // skew with nowhere to go. The flop could not move closer: the same flop
  // feeds dq_rawdata_o and the bit-48/49 decodes, so it sat stretched between
  // the EBR and the PHY.
  //
  // FWFT_REG_EN breaks that tether. rd_data_r takes the EBR output and drives
  // nothing but rd_data_o_r, which stays near the PHY. Measured after the
  // change: 0 setup errors at both corners, the same hop now +0.326 ns, a
  // swing of 0.677 ns.
  //
  // THE RELIEF CAME FROM MOBILITY, NOT ADJACENCY, which is worth knowing
  // before anyone tries to reproduce it with a location constraint. The placer
  // did not tuck rd_data_r against the EBR; it moved the PAIR, EBR and flop
  // together, from column 44 to column 93, and put them 7 rows apart in one
  // column. Route 1.074 -> 0.579 ns and common path skew 0.338 -> 0.520 ns.
  // A single-load flop is what made the EBR free to move at all.
  //
  // It is a pipeline stage INSIDE the FWFT machinery, not in front of it --
  // rd_en_r pre-loads the head word -- so the cycle an entry reaches Q is
  // unchanged, which is what the paragraph above requires. tb_all's 18 copies,
  // the 27-run tb_top sweep and 569 ipgen cases all pass with it set.
  //
  // The margin is thin and sits on top of that fixed 3.862 ns, so a placement
  // reseed could move it either way. The 0 degree corner going from 20 failing
  // endpoints to none is the firmer evidence.
  hb_fifo #(
    .CDC_EN         (1),
    .FAMILY         (ARCH),
    .IMPLEMENTATION ("HARD_IP"),
    .RESET_MODE     ("async"),
    .FIFO_DWIDTH    (50),
    .FIFO_DEPTH     (TX_FIFO_DEPTH),
    .FWFT_EN        (1),
    .FWFT_REG_EN    (1),
    .REGMODE        (1)
  ) tx_fifo (
    .rst_n     (rst_n),
    .rp_rst_n  (hyperbus_rstn),
    .wr_clk_i  (clk_i),
    .rd_clk_i  (hyperbus_clk_i),
    .wr_en_i   (tx_fifo_wr_en),
    .rd_en_i   (tx_fifo_rd_en),
    .wr_data_i (tx_packed_data_sys),
    .rd_data_o (tx_packed_data_phy),
    .empty_o   (tx_fifo_empty),
    .full_o    (tx_fifo_full)
  );

  // A write into a full TX FIFO is dropped, and with it the transaction's
  // closing entries: its replay would never end. The segment cap above is
  // what prevents it.
  // synthesis translate_off
  always @(posedge clk_i)
    if (tx_fifo_wr_en && tx_fifo_full)
      $error("hyperbus_controller: TX FIFO written while full -- a segment is too long for it");
  // synthesis translate_on

  // One-cycle-delayed copy of the FIFO output.  The read pointer advances on the
  // high-half cycle (the FIFO presents the next entry the same cycle RdEn is
  // applied), so the high 16 bits of the *current* entry are taken from this
  // delayed copy while the low 16 bits come from the live Q.  This keeps both
  // halves of one 32-bit word together regardless of the exact RdEn->Q latency.
  reg [49:0] tx_packed_data_phy_d;
  always @(posedge hyperbus_clk_i or negedge hyperbus_rstn)
    if(!hyperbus_rstn)
      tx_packed_data_phy_d <= 50'd0;
    else
      tx_packed_data_phy_d <= tx_packed_data_phy;

  reg [HYPERRAM_NUM-1:0] csn_raw_ff0;
  reg [HYPERRAM_NUM-1:0] csn_raw_ff1;
  reg [HYPERRAM_NUM-1:0] csn_raw_ff2;
  reg [HYPERRAM_NUM-1:0] csn_raw_ff3;  // FIX: Additional pipeline stage for PHY latency
  // RESET# resets ASSERTED. The PHY already holds the pin low while the IP is
  // in reset, and the controller's first act after reset is a RESET# pulse of
  // at least tRP, so asserting it here makes the two one continuous pulse.
  // Resetting it deasserted released the pin the moment rst_n rose, cutting
  // an IP reset shorter than tRP into a runt pulse followed by a brief high.
  always @(posedge hyperbus_clk_i or negedge hyperbus_rstn)
    if(!hyperbus_rstn) begin
      csn_raw       <= 2'b11;
      reset_raw     <= 2'b00;
      clk_en        <= 2'b11; // all en follows BB direction: 0 for output, 1 for input
      clk_post_en   <= 2'b11;
      dq_rawdata_o  <= 32'h0000;
      dq_out_en     <= 2'b11;
      rwds_o        <= 4'b00;
      rwds_out_en   <= 2'b11;
    end
    else if (tx_ready_flag_ff1) begin
      // HALFWORD: a split data word is emitted over two HyperBus cycles.  On the
      // high-half cycle BOTH the data and the control bits (CS#/clock/OE/reset)
      // must come from the 1-cycle-delayed entry copy, because the live FIFO Q
      // has already advanced toward the next entry (e.g. the CLEANUP entry that
      // raises CS#).  Sourcing control from the live Q would deassert CS# and
      // stop the clock during the final high half, so the device would never
      // latch the upper 16 bits of the last word.  The low half (and all CA/
      // control entries) use the live Q.  32-bit configs always use the live Q.
      if (HALFWORD == 1 && tx_half) begin
        dq_rawdata_o <= tx_packed_data_phy_d[31:16];
        rwds_o       <= tx_packed_data_phy_d[35:34];
        csn_raw      <= tx_packed_data_phy_d[37:36];
        reset_raw    <= tx_packed_data_phy_d[39:38];
        clk_en       <= tx_packed_data_phy_d[41:40];
        dq_out_en    <= tx_packed_data_phy_d[43:42];
        rwds_out_en  <= tx_packed_data_phy_d[45:44];
        clk_post_en  <= tx_packed_data_phy_d[47:46];
      end
      else begin
        if (HALFWORD == 1) begin
          dq_rawdata_o <= tx_packed_data_phy[15:0];
          rwds_o       <= tx_packed_data_phy[33:32];
        end
        else begin
          dq_rawdata_o <= tx_packed_data_phy[31:0];
          rwds_o       <= tx_packed_data_phy[35:32];
        end
        csn_raw      <= tx_packed_data_phy[37:36];
        reset_raw    <= tx_packed_data_phy[39:38];
        clk_en       <= tx_packed_data_phy[41:40];
        dq_out_en    <= tx_packed_data_phy[43:42];
        rwds_out_en  <= tx_packed_data_phy[45:44];
        clk_post_en  <= tx_packed_data_phy[47:46];
      end
    end
    // Delayed copies of CS#, used to time the tail of a burst (tCSH and the
    // post-burst clock) against the last data beat rather than against the
    // FSM state, which has already moved on.
    always @(posedge hyperbus_clk_i or negedge hyperbus_rstn)
      if(!hyperbus_rstn) begin
        csn_raw_ff0 <= {HYPERRAM_NUM{1'b1}};
        csn_raw_ff1 <= {HYPERRAM_NUM{1'b1}};
        csn_raw_ff2 <= {HYPERRAM_NUM{1'b1}};
        csn_raw_ff3 <= {HYPERRAM_NUM{1'b1}};
      end
      else begin
        csn_raw_ff0 <= csn_raw;
        csn_raw_ff1 <= csn_raw_ff0;
        csn_raw_ff2 <= csn_raw_ff1;
        csn_raw_ff3 <= csn_raw_ff2;
      end

  // ---- Read capture ------------------------------------------------------
  // rx_receive_start opens the coarse window; the PHY's beat0_mark then marks
  // the true first beat and capture runs from there into the RX FIFO.
  // Declared ahead of the RX gearbox generate block (which references them).
  reg        rx_receive_start;
  reg [7:0]  dq_valid_cnt;   // H2 fix: widened from 5 bits (was overflow-prone for mtr_latency > 7)
  reg        rx_fifo_wr_en;

  wire [35:0] rx_packed_data_sys;
  wire [35:0] rx_packed_data_phy;
  wire        rx_fifo_wr_en_g;   // gated FIFO write (HALFWORD: one entry per 2 captures)

  // Words this read's capture may still write. Loaded from rx_trans_size when
  // the replay request arrives: that value is set as the transaction starts
  // and changes only on an RX FIFO pop, and nothing can be popped before this
  // capture has written. Capping the writes keeps the turnaround samples that
  // follow the burst out of the FIFO, so every word in it is one the read pops.
  reg  [9:0]  rx_cap_left;
  wire        rx_cap_ok = (rx_cap_left != 10'd0);

  // ---- DDR edge alignment --------------------------------------------------
  // hyperbus_phy returns each word's two beats together:
  //   bits [i+8] = the first beat  (IDDR Q1 of the previous clk0 cycle)
  //   bits [i+0] = the second beat (IDDR Q0 of this one)
  // as its read beat packing explains.
  wire [31:0] dq_rawdata_aligned;
  // beat0_mark is one clk0 flop after the IDDR sample, and rx_fifo_wr_en is a
  // second flop. The words presented to the gearbox are delayed two cycles so
  // the first stored beat is the sample that raised the mark.
  // RX_CTRL_CAP_STAGES is the number of dq_cap/rw_cap registers here, and
  // RX_CAP_DEPTH is the deeper of the two paths from an IDDR sample to
  // dq_rawdata_aligned:
  //   q0 : dq_cap                            -> RX_CTRL_CAP_STAGES
  //   q1 : q1_d1 (hyperbus_phy) then dq_cap   -> RX_CTRL_CAP_STAGES + 1
  // These are the single source of truth for the pipeline depth: the tail
  // flush that holds rx_fifo_wr_en open past the end of a burst is computed
  // from RX_CAP_DEPTH, so the two cannot drift apart. Add or remove a stage
  // here and the tail follows.
  //
  // One stage, not two: hyperbus_phy now delays q1 by a cycle to pair it with
  // the following q0 (the word boundary sits at 90 deg, between the two IDDR
  // samples), so a correctly paired word appears one cycle later than the
  // straddled pair it replaces. Dropping a stage here absorbs that and leaves
  // the beat0_mark -> rx_fifo_wr_en alignment untouched. This and the q1_d1
  // register in the PHY are one fix and must stay in step.
  localparam integer RX_CTRL_CAP_STAGES = 1;
  localparam integer RX_CAP_DEPTH       = RX_CTRL_CAP_STAGES + 1;
  reg [((2 * HYPERRAM_NUM * DQ_IO_NUM) - 1):0] dq_cap_d1;
  reg [(2 * RWDS_LANES - 1):0] rw_cap_d1;
  always @(posedge hyperbus_clk_i or negedge hyperbus_rstn)
    if (!hyperbus_rstn) begin
      dq_cap_d1 <= {((2 * HYPERRAM_NUM * DQ_IO_NUM)){1'b0}};
      rw_cap_d1 <= {(2 * RWDS_LANES){1'b0}};
    end else begin
      dq_cap_d1 <= dq_rawdata_i;
      rw_cap_d1 <= rwds_i;
    end
  assign dq_rawdata_aligned = dq_cap_d1;
  wire [(2 * RWDS_LANES - 1):0] rwds_aligned = rw_cap_d1;

  // ---- RX gearbox (HALFWORD / single-x8) ----------------------------------
  // Two consecutive 16-bit captures are merged into one 32-bit FIFO entry, so
  // the clk_i read side (rx_trans_size, local_rdata, local_rvalid) sees full
  // 32-bit words exactly like the 32-bit configurations -- no read-side change.
  generate
    if (HALFWORD == 1) begin : g_rx_gearbox
      reg [15:0] rx_lo_hold;       // first (low) 16-bit capture
      reg [1:0]  rx_rwds_lo_hold;
      reg        rx_half_w;        // 0 = capturing low half, 1 = capturing high half
      always @(posedge hyperbus_clk_i or negedge hyperbus_rstn)
        if(!hyperbus_rstn) begin
          rx_lo_hold      <= 16'd0;
          rx_rwds_lo_hold <= 2'd0;
          rx_half_w       <= 1'b0;
        end
        else if (rx_fifo_wr_en) begin
          if (rx_half_w == 1'b0) begin
            rx_lo_hold      <= dq_rawdata_aligned[15:0];
            rx_rwds_lo_hold <= rwds_aligned[1:0];
            rx_half_w       <= 1'b1;
          end
          else begin
            rx_half_w       <= 1'b0;
          end
        end
        else if (!rx_receive_start) begin
          // Between reads, realign so the next read's first capture is the low
          // half (guards against an odd capture count leaving a dangling half).
          rx_half_w <= 1'b0;
        end
      assign rx_packed_data_phy[15:0]  = rx_lo_hold;
      assign rx_packed_data_phy[31:16] = dq_rawdata_aligned[15:0];
      assign rx_packed_data_phy[33:32] = rx_rwds_lo_hold;
      assign rx_packed_data_phy[35:34] = rwds_aligned[1:0];
      // Write the merged 32-bit word only on the second (high) capture.
      assign rx_fifo_wr_en_g = rx_fifo_wr_en & rx_half_w & rx_cap_ok;
    end
    else begin : g_rx_direct
      assign rx_packed_data_phy[31:0]  = dq_rawdata_aligned;
      assign rx_packed_data_phy[35:32] = rwds_aligned;
      assign rx_fifo_wr_en_g = rx_fifo_wr_en & rx_cap_ok;
    end
  endgenerate

  assign rx_fifo_dq_sys   = rx_packed_data_sys[31:0];
  assign rx_fifo_rwds_sys = rx_packed_data_sys[35:32];

  // Read data is driven directly from the FIFO's registered output (Q), which is
  // already aligned with local_rvalid.  (It used to be re-registered into
  // local_rdata, which added a one-cycle lag and dropped the last burst beat.)
  assign local_rdata = rx_fifo_dq_sys;

  // RX FIFO read flow-control.
  // Pop one word per clock while consuming a read burst, exactly trans_size times
  // (rx_trans_size counts down in ST_DATA_B_POST_READ, only on an actual pop).
  // local_rvalid is the pop strobe delayed ONE cycle and local_rdata is driven
  // straight from the FWFT FIFO output (Q).  Gate the pop on !Empty so the
  // read is self-timed and never outruns the data present in the (EBR) FIFO.
  //
  // For an AXI read, a word is popped only when local_rready_i says the AXI
  // side has room for it one cycle later, when it appears on local_rdata.
  // The RX FIFO holds the rest meanwhile: the bus burst was captured at bus
  // speed regardless, so back-pressure here costs nothing on HyperBus.
  assign rx_fifo_rd_en = (data_state == ST_DATA_B_POST_READ) && (rx_trans_size != 10'd0) && (rx_fifo_empty == 1'b0)
                      && (local_rready_i || !rdata_to_axi);

  // Only words belonging to an AXI read reach AXI.
  assign local_rvalid_o = local_rvalid & rdata_to_axi;
  assign local_rerr_o   = local_rerr   & rdata_to_axi;

  assign rd_fill_pop = (data_state == ST_DATA_F_RD_STALL) && (rx_trans_size != 10'd0)
                    && (local_rready_i || !rdata_to_axi);

  // A word left in the RX FIFO after a read would be returned as the first
  // beat of the next one.
  // synthesis translate_off
  always @(posedge clk_i)
    if ((data_state == ST_DATA_C_RD_END) && rx_done_seen && tx_acked && !rx_fifo_empty)
      $error("hyperbus_controller: read completed with words left in the RX FIFO");
  // synthesis translate_on


  // Direction of the transaction on the bus, for the read-capture path.
  // trans_wr is set in ST_CTRL_5 and does not change again until trans_done,
  // which waits for the replay's acknowledgement, and the replay cannot begin
  // until tx_req_tog has crossed its own synchroniser, so this copy has
  // settled long before CS# falls and holds until the replay has ended.
  wire trans_wr_hb;
  lscc_sync #(.SYNC_STAGE(2), .DEST_RST_MODE("ASYNC"), .RST_INIT(1'b0))
    u_trans_wr_hb_sync (.in_data(trans_wr), .dest_rst_n(hyperbus_rstn),
                        .dest_clk(hyperbus_clk_i), .out_data(trans_wr_hb));

  // The capture window opens for reads only. During a write the controller
  // itself drives RWDS as the byte mask, so with any byte masked the observer
  // sees it toggle, raises beat0_mark, and loops the write data into the RX
  // FIFO. Nothing drains the RX FIFO after a write, so the next read would
  // return those words ahead of its own data.
  always @(posedge hyperbus_clk_i or negedge hyperbus_rstn)
    if(!hyperbus_rstn)
      rx_receive_start <= 1'b0;
    else begin
      if ((csn_raw == 2'b00) && !trans_wr_hb)
        rx_receive_start  <= 4'd1;
      else if ((RD_WINDOW_EXTEND && (&csn_raw_ff3)) || ((!RD_WINDOW_EXTEND) && (&csn_raw_ff2)))
        rx_receive_start  <= 4'd0;
    end

  // Read-capture window start, in HyperBus beats after CS# goes low.
  //
  //   rd_win_start = RD_WIN_FIXED + 2*latency - RD_WIN_LEAD + RD_WIN_ADJUST
  //
  // The window must open BEFORE beat 0 arrives, not on it. latency_gate is
  // registered, so the edge that raises the gate is also the edge that copies
  // the current sample into the RWDS observer's `prev`. If the gate opens on
  // the beat-0 sample, that sample becomes the reference, `sample != prev`
  // never fires, beat0_mark never asserts and the read hangs in
  // ST_DATA_B_POST_READ with no error. Once late it cannot recover. The
  // original expression had a correct arrival estimate but no lead term.
  //
  // The arrival term uses the DECODED `latency` (clocks), never the raw
  // CR0[7:4] code -- see the decode above for why the two are not the same.
  //
  //   clocks  arrival  rd_win_start  usable range  margin (floor, ceiling)
  //     5       16          11          7..15            4, 4
  //     6       18          13          7..17            6, 4
  //     7       20          15          7..19            8, 4
  //     4       14           9          7..13            2, 4
  //     3       12           7          7..11            0, 4  <-- ON the floor
  //
  // RD_WIN_LEAD is sized for the 5-clock default. At the 3-clock code the
  // window narrows to five positions and a lead of 5 lands on the floor with
  // no slack; RD_WIN_ADJUST = +2 recentres it at 9. That is the one concrete
  // in-design use for the trim knob.
  //
  // The ceiling is (arrival - 1) = 15 + 2*latency while rd_win_start is
  // 11 + 2*latency, so the 4-beat ceiling margin is CONSTANT across the whole
  // latency range; the floor is a flat 7, set by the fixed 3-beat CA phase, so
  // floor margin only grows with latency. The tight side is always the ceiling.
  //
  // This all holds only because CR0[3] programs FIXED 2x latency, which makes
  // the arrival beat deterministic. Under variable latency the device could
  // return beat 0 a whole latency period earlier and the window would collapse.
  // Revisit RD_WIN_LEAD if that, or the clk0:CK ratio, ever changes.
  //
  // A 5-bit dq_valid_cnt used to overflow once the threshold exceeded 31, so
  // the window never opened; the widened counter and the signed arithmetic
  // below remove that.
  //
  // NOTE: latency is a registered copy of the decode, written every clk_i cycle
  // from a value that is static after init, so its use here in the
  // hyperbus_clk_i domain is a benign (documented) static CDC.
  localparam integer RD_WIN_LEAD = 5;
  // Fixed overhead ahead of the latency period, in dq_valid_cnt beats:
  //   2  csn_raw -> CS# at the pad (PHY output pipeline)
  //   3  CA phase, always 3 beats for the 48-bit command/address
  //   1  IDDR sample pipeline
  localparam integer RD_WIN_FIXED = 2 + 3 + 1;
  // Earliest the gate may open: the device drives RWDS during the CA phase to
  // indicate latency, and that indication must have cleared the IDDR and
  // settled `prev` to 00 first. Opening earlier makes the clearing look like
  // beat 0. Flat 7, because the CA phase is a fixed 3 beats.
  localparam integer RD_WIN_FLOOR = 7;

  wire signed [9:0] rd_win_start_s =
        RD_WIN_FIXED
      + $signed({6'd0, latency})
      + $signed({6'd0, latency})
      - RD_WIN_LEAD
      + RD_WIN_ADJUST;
  wire [7:0] rd_win_start = rd_win_start_s[7:0];

  // Window-placement check. This is a design invariant, not a test: it holds
  // for any latency, any RD_WIN_ADJUST and any testbench, and it would have
  // caught the missing-lead defect at time zero with no stimulus at all.
  // synthesis translate_off
  // verilator lint_off WIDTH
  always @(posedge clk_i) begin : rd_win_check
    integer arrival;
    arrival = RD_WIN_FIXED + 2*latency;
    if (latency != 4'd0) begin   // skip the reset value, before the decode lands
      if (rd_win_start_s < RD_WIN_FLOOR)
        $error("hyperbus_controller: rd_win_start %0d is below RD_WIN_FLOOR %0d -- the CA-phase RWDS indication will be mistaken for beat 0.",
               rd_win_start_s, RD_WIN_FLOOR);
      if (rd_win_start_s > arrival - 1)
        $error("hyperbus_controller: rd_win_start %0d is at or past beat-0 arrival %0d -- beat0_mark will never fire and the read will hang.",
               rd_win_start_s, arrival);
    end
  end
  // verilator lint_on WIDTH
  // synthesis translate_on

  // synthesis translate_off
  initial if ((16 + 2*15 + 1) > 8'hFF)
    $error("hyperbus_controller: dq_valid_cnt too narrow for max mtr_latency");
  // synthesis translate_on

  // latency_gate is the coarse backstop (rd_win_start beats after CS#). The
  // PHY's first RWDS transition after that gate is beat0_mark, and capture
  // holds from that mark until the receive window closes. One path for
  // simulation and silicon: a fixed count cannot cover tCKD of 1..5 ns.
  reg latency_gate;
  assign latency_gate_o = latency_gate;

  // Capture-pipeline flush. The capture path delays each word by RX_CAP_DEPTH
  // clk0 cycles, but rx_receive_start tracks CS# with no matching delay, so
  // cutting rx_fifo_wr_en the moment the window closes drops the tail of every
  // burst and the read stalls in ST_DATA_B_POST_READ waiting for words that
  // were never written. Hold the write enable open afterwards instead.
  //
  // The structural minimum is RX_CAP_DEPTH - 1, not RX_CAP_DEPTH: the window
  // already overhangs the final beat by one cycle on its own, because
  // rx_receive_start falls a cycle after CS# rises and the registered write
  // enable grants one further edge. Measured on a 16-word read: 18 words'
  // worth of capture, the last 2 of them turnaround samples past the burst.
  //
  // Erring long costs nothing: rx_cap_left stops the FIFO writes once the
  // read's words are in, so the extra cycles write nothing, and the HALFWORD
  // gearbox realigns rx_half_w once the write enable drops. Erring short
  // leaves the read short of words it was sent, which is why the margin is on
  // the long side. Derived, not written as a literal, so it tracks
  // RX_CAP_DEPTH automatically.
  localparam integer RX_TAIL_MARGIN = 2;
  localparam [2:0]   RX_TAIL_CYCLES = (RX_CAP_DEPTH - 1) + RX_TAIL_MARGIN;
  // Three bits so the counter still holds the value if the depth or the
  // margin above is increased.
  reg [2:0] rx_tail_cnt;

  always @(posedge hyperbus_clk_i or negedge hyperbus_rstn)
    if(!hyperbus_rstn) begin
      dq_valid_cnt  <= 8'd0;
      latency_gate  <= 1'b0;
      rx_fifo_wr_en <= 1'b0;
      rx_tail_cnt   <= 3'd0;
    end
    else begin
      if (rx_receive_start) begin
        rx_tail_cnt <= RX_TAIL_CYCLES;
        if (dq_valid_cnt < rd_win_start) begin
          dq_valid_cnt <= dq_valid_cnt + 8'd1;
          latency_gate <= 1'b0;
        end else begin
          latency_gate <= 1'b1;
          if (beat0_mark_i)
            rx_fifo_wr_en <= 1'b1;
        end
      end else begin
        // A beat0_mark that arrives after the window has closed still counts.
        // The mark is one flop behind the sample that raised it, and that
        // sample was only accepted because latency_gate was open, so it is a
        // genuine beat 0. It lands here when a burst is short enough that its
        // first beat reaches the observer on the window's last open cycle --
        // a single-word read does -- and dropping it leaves the read waiting
        // in ST_DATA_B_POST_READ for a word that was on the bus. Bursts whose
        // capture started inside the window never reach this branch with
        // rx_fifo_wr_en low, so they are unaffected.
        if (beat0_mark_i && !rx_fifo_wr_en) begin
          rx_fifo_wr_en <= 1'b1;
          rx_tail_cnt   <= RX_TAIL_CYCLES;
        end
        else if (rx_fifo_wr_en && (rx_tail_cnt != 3'd0))
          rx_tail_cnt <= rx_tail_cnt - 3'd1;
        else
          rx_fifo_wr_en <= 1'b0;
        latency_gate  <= 1'b0;
        dq_valid_cnt  <= 8'd0;
      end
    end

  // Capture end. With the window closed, latency_gate low (so the observer
  // can raise no further beat0_mark), no mark pending and the tail run out,
  // this read can write nothing more: flip rx_done_tog and leave the
  // shortfall in rx_cap_left. The last write was at least one clock earlier,
  // so rx_miss_h is settled before the toggle can be seen.
  reg rx_active;
  reg rx_done_tog;
  // Its synchroniser lives here, not beside rx_done_s above: naming rx_done_tog
  // before this declaration would infer an implicit net and make the
  // line below a redeclaration.
  lscc_sync #(.SYNC_STAGE(2), .DEST_RST_MODE("ASYNC"), .RST_INIT(1'b0))
    u_rx_done_sync (.in_data(rx_done_tog), .dest_rst_n(rst_n), .dest_clk(clk_i), .out_data(rx_done_s));
  always @(posedge hyperbus_clk_i or negedge hyperbus_rstn)
    if (!hyperbus_rstn) begin
      rx_cap_left <= 10'd0;
      rx_active   <= 1'b0;
      rx_done_tog <= 1'b0;
    end else begin
      if (tx_req_ev)
        rx_cap_left <= rx_trans_size;
      else if (rx_fifo_wr_en_g)
        rx_cap_left <= rx_cap_left - 10'd1;
      if (rx_receive_start)
        rx_active <= 1'b1;
      else if (rx_active && !latency_gate && !beat0_mark_i && !rx_fifo_wr_en) begin
        rx_active   <= 1'b0;
        rx_done_tog <= ~rx_done_tog;
      end
    end
  assign rx_miss_h = rx_cap_left;
  // One word per clk0 cycle, or two cycles per word on a single x8 lane.
  assign data_cycles_o = HALFWORD ? {rx_cap_left, 1'b0} : {1'b0, rx_cap_left};

  // ---- RX FIFO -----------------------------------------------------------
  // Carries captured read data from clk0 back to the AXI domain. 36 bits wide
  // (32 data + tag bits), shallower than TX because reads are consumed as
  // they arrive rather than staged ahead.
  //
  // hb_fifo, not pmi_fifo_dc with pmi_fwft "enable": that FWFT stage can
  // strand the last word of a read behind Empty (see hb_fifo.v), and the
  // capture writes while the read pops, which is exactly that case.
  // REGMODE = 1 puts a popped word on Q the cycle after its pop, which is
  // when local_rvalid takes it.
  //
  // MUST be "HARD_IP". This selects the CONTROLLER as well as the storage:
  //   "EBR"     -> T_CTRL = "FABRIC"   pointers and flags built from LUTs
  //   "HARD_IP" -> T_CTRL = "HARD_IP"  pointers and flags inside the EBR
  // Both give EBR storage, so this is purely a controller choice. The
  // fabric controller carries empty_ext_r (lscc_fifo_dc.v:3290, present
  // only inside lscc_soft_fifo_dc), whose empty/full self-loop is 10
  // logic levels and misses 200 MHz by ~0.8 ns on LFMXO5-65T sp7. With
  // HARD_IP that path does not exist and no FIFO endpoint fails. The
  // pre-generated cores this replaced also used FIFO_CONTROLLER("HARD_IP").
  //
  // BUILD WITH SYNPLIFY, NOT LSE. LSE mangles pmi_fifo_dc's HARD_IP
  // parameter set into escaped module names up to 303 characters and
  // postsyn then fails to elaborate them (error 1025006). Synplify names the
  // same modules with short suffixes and the flow completes. LSE is fine for
  // the FABRIC build, which is how the limitation stayed hidden.
  hb_fifo #(
    .CDC_EN         (1),
    .FAMILY         (ARCH),
    .IMPLEMENTATION ("HARD_IP"),
    .RESET_MODE     ("async"),
    .FIFO_DWIDTH    (36),
    .FIFO_DEPTH     (256),
    .FWFT_EN        (1),
    .FWFT_REG_EN    (0),
    .REGMODE        (1)
  ) rx_fifo (
    .rst_n     (hyperbus_rstn),
    .rp_rst_n  (rst_n),
    .wr_clk_i  (hyperbus_clk_i),
    .rd_clk_i  (clk_i),
    .wr_en_i   (rx_fifo_wr_en_g),
    .rd_en_i   (rx_fifo_rd_en),
    .wr_data_i (rx_packed_data_phy),
    .rd_data_o (rx_packed_data_sys),
    .empty_o   (rx_fifo_empty),
    .full_o    (rx_fifo_full)
  );

  // A read never captures more words than it asked for, an AXI read asks for
  // at most 256, and the FIFO is empty when a read starts (see the check on
  // ST_DATA_C_RD_END), so a write into a full RX FIFO means one of those has
  // broken.
  // synthesis translate_off
  always @(posedge hyperbus_clk_i)
    if (rx_fifo_wr_en_g && rx_fifo_full)
      $error("hyperbus_controller: RX FIFO written while full -- a captured word was lost");
  // synthesis translate_on


  always @(posedge clk_i or negedge rst_n)
    if(!rst_n)
      rx_fifo_empty_ff0 <= 1'b1;
    else
      rx_fifo_empty_ff0 <= rx_fifo_empty;

  // Replay acknowledgement and capture end, each a clk0 toggle edge-detected
  // here.
  always @(posedge clk_i or negedge rst_n)
    if(!rst_n) begin
      tx_ack_s_q <= 1'b0;
      rx_done_s_q <= 1'b0;
    end
    else begin
      tx_ack_s_q <= tx_ack_s;
      rx_done_s_q <= rx_done_s;
    end

  // GO and drift-clear are single-cycle pulses on aclk. A level synchroniser
  // can miss them. Each one is a toggle launched one aclk after the data it
  // qualifies, then edge-detected on clk0. Status that is a level (busy,
  // cflag, drift) uses lscc_sync. tap_current, at_limit, done and the TOBS
  // snapshot come back the same way, as a toggle launched one clk0 after the
  // values it qualifies, and are taken on aclk from that edge.
  //
  // A third pulse, STEP_GO, used to sit alongside GO and carried TCKPH's CK
  // phase-step command to a PLL that lived inside this IP. Clock generation is
  // now the integrator's, so that register and this whole conduit were removed.
  //
  // Without read training (RD_TRAINING_EN = 0) none of this exists: there is
  // no tap controller to command and no drift to report, and every output
  // reads 0.
  localparam integer LANES = ((HYPERRAM_NUM == 2) || (DQ_IO_NUM == 16)) ? 2 : 1;

  // Line k's boot tap, k = lane*9 + line, at most 17.
  function [9:0] line_default;
    input [4:0] k;
    line_default = DEFAULT_TAPS_ALL[10*k +: 10];
  endfunction

  // With every line's default equal, the usual build, the boot tap is that
  // one value whatever the line. UNIFORM_ALL states it so that the 18-way
  // mux goes even where synthesis does not fold a variable part-select of a
  // parameter; left in, it sits between wb_line and the pos_mem write data
  // on clk_i. Same reason as UNIFORM in hb_tap_ctl, a different array.
  localparam UNIFORM_ALL = (DEFAULT_TAPS_ALL == {18{DEFAULT_TAPS_ALL[9:0]}});

  generate
    if (RD_TRAINING_EN != 0) begin : g_train
      reg        go_arm;
      reg        go_tog;
      reg [9:0]  tap_target_h;
      reg [8:0]  tap_bit_sel_h;
      wire go_s;      // go_tog, retimed into this domain by the library
      reg  go_s_q;    // one more cycle, for the edge detect below
      lscc_sync #(.SYNC_STAGE(2), .DEST_RST_MODE("ASYNC"), .RST_INIT(1'b0))
        u_go_sync (.in_data(go_tog), .dest_rst_n(hyperbus_rstn), .dest_clk(hyperbus_clk_i), .out_data(go_s));
      reg [9:0]  tap_target_c;
      reg [8:0]  tap_bit_sel_c;
      reg        tap_go_c;

      reg        dclr_arm;
      reg        dclr_tog;
      wire dclr_s;      // dclr_tog, retimed into this domain by the library
      reg  dclr_s_q;    // one more cycle, for the edge detect below
      lscc_sync #(.SYNC_STAGE(2), .DEST_RST_MODE("ASYNC"), .RST_INIT(1'b0))
        u_dclr_sync (.in_data(dclr_tog), .dest_rst_n(hyperbus_rstn), .dest_clk(hyperbus_clk_i), .out_data(dclr_s));
      reg        drift_clr_c;

      reg        done_tog;
      reg        done_d;
      reg        done_arm;
      wire done_s;      // done_tog, retimed into this domain by the library
      reg  done_s_q;    // one more cycle, for the edge detect below
      lscc_sync #(.SYNC_STAGE(2), .DEST_RST_MODE("ASYNC"), .RST_INIT(1'b0))
        u_done_sync (.in_data(done_tog), .dest_rst_n(rst_n), .dest_clk(clk_i), .out_data(done_s));
      reg [9:0]  tap_current_h;
      reg [9:0]  tap_current_aclk;
      reg        at_limit_h;
      reg        at_limit_aclk;

      reg        obs_tog;
      reg        obs_arm;
      reg        recv_d, recv_d2;
      reg [3:0]  pat_h;
      reg [7:0]  cnt_h;
      reg [1:0]  grp_h;
      wire obs_s;      // obs_tog, retimed into this domain by the library
      reg  obs_s_q;    // one more cycle, for the edge detect below
      lscc_sync #(.SYNC_STAGE(2), .DEST_RST_MODE("ASYNC"), .RST_INIT(1'b0))
        u_obs_sync (.in_data(obs_tog), .dest_rst_n(rst_n), .dest_clk(clk_i), .out_data(obs_s));
      reg [3:0]  pat_aclk;
      reg [7:0]  cnt_aclk;
      reg [1:0]  grp_aclk;

      wire tap_busy_aclk;
      wire drift_aclk;
      wire tap_cflag_aclk;
      // Status levels from the clk0 domain. These are data, not reset, so
      // they take a reset of their own -- rst_n, the clk_i domain's -- which
      // the hand-written synchroniser they replaced could not have, because
      // the same module also had to carry reset itself.
      lscc_sync #(.SYNC_STAGE(2), .DEST_RST_MODE("ASYNC"), .RST_INIT(1'b0))
        u_sync_busy  (.in_data(tap_busy_i),  .dest_rst_n(rst_n), .dest_clk(clk_i), .out_data(tap_busy_aclk));
      lscc_sync #(.SYNC_STAGE(2), .DEST_RST_MODE("ASYNC"), .RST_INIT(1'b0))
        u_sync_drift (.in_data(drift_i),     .dest_rst_n(rst_n), .dest_clk(clk_i), .out_data(drift_aclk));
      lscc_sync #(.SYNC_STAGE(2), .DEST_RST_MODE("ASYNC"), .RST_INIT(1'b0))
        u_sync_cflag (.in_data(tap_cflag_i), .dest_rst_n(rst_n), .dest_clk(clk_i), .out_data(tap_cflag_aclk));

      // Every line's position, for TLINE: entry lane*9 + line, line 8 being
      // RWDS. Every line a move selects ends at that move's (clamped) target,
      // so the positions are kept here rather than read back from the clk0
      // side: after each move the write-back below stores the reported
      // position into each selected line's entry, lane by lane. One block
      // RAM, which reset cannot clear, so the same sequencer first writes
      // every entry with its line's default -- where the delay cell's boot
      // LOAD puts it -- and axil_if clears its TWIN records with it. Until
      // that pass ends (tline_init_o) axil_if takes no access, so nothing
      // reads an entry from before the reset.
      reg [9:0]  pos_mem [0:31] /* synthesis syn_ramstyle = "block_ram" */;
      reg [9:0]  pos_rd;
      reg        wb_busy;       // writing entries
      reg        wb_init;       // ... the defaults, after a reset
      reg [3:0]  wb_line;
      reg        wb_lane;
      wire [4:0] wb_addr = wb_lane ? (5'd9 + {1'b0, wb_line}) : {1'b0, wb_line};
      wire       wb_last = (wb_line == 4'd8) && (wb_lane == (LANES - 1));
      wire       wb_we   = wb_busy && (wb_init || tap_bit_sel_h[wb_line]);
      wire [9:0] wb_data = wb_init ? (UNIFORM_ALL ? DEFAULT_TAPS_ALL[9:0]
                                                  : line_default(wb_addr))
                                   : tap_current_aclk;

      always @(posedge clk_i) begin
        if (wb_we)
          pos_mem[wb_addr] <= wb_data;
        pos_rd <= pos_mem[tline_idx_i];
      end
      assign tline_init_o      = wb_init;
      assign tline_init_addr_o = wb_addr;

      // TSTAT.DONE is set once the write-back of the move just reported has
      // finished, and cleared by the GO that starts the next move, so
      // software can never see DONE beside the previous move's position --
      // neither in TSTAT, loaded on the done_tog edge with AT_LIMIT, nor in
      // TLINE. A synchronised copy of the engine's done level would get there
      // first whenever clk_i is the faster clock, and could miss the level's
      // low between two moves whenever it is the slower.
      //
      // The engine honours GO only when idle, and the write-back uses the
      // bit_sel of the last GO, so a GO must not be taken while a move is
      // pending -- from its GO until its DONE, which covers the clocks
      // between the engine finishing and DONE rising -- or while the engine
      // is busy with its boot LOAD. axil_if refuses such a GO with SLVERR.
      reg tap_done_seen;
      reg mv_pend;
      assign tap_go_block_o = mv_pend | tap_busy_aclk;

      assign tap_busy_o     = tap_busy_aclk;
      assign tap_done_o     = tap_done_seen;
      assign tap_current_o  = tap_current_aclk;
      assign tap_at_limit_o = at_limit_aclk;
      assign tap_cflag_o    = tap_cflag_aclk;
      assign tline_pos_o    = pos_rd;
      assign rwds_pattern_o = pat_aclk;
      assign rwds_err_cnt_o = cnt_aclk;
      assign rwds_grp_o     = grp_aclk;
      assign drift_o        = drift_aclk;

      assign tap_target_o  = tap_target_c;
      assign tap_bit_sel_o = tap_bit_sel_c;
      assign tap_go_o      = tap_go_c;
      assign drift_clr_o   = drift_clr_c;

      always @(posedge clk_i or negedge rst_n) begin
        if (!rst_n) begin
          go_arm <= 1'b0;
          go_tog <= 1'b0;
          tap_target_h <= 10'd0;
          tap_bit_sel_h <= 9'd0;
          dclr_arm <= 1'b0;
          dclr_tog <= 1'b0;
          done_s_q <= 1'b0;
          tap_current_aclk <= DEFAULT_TAPS_ALL[9:0];
          at_limit_aclk <= 1'b0;
          tap_done_seen <= 1'b0;
          mv_pend <= 1'b0;
          wb_busy <= 1'b1;
          wb_init <= 1'b1;
          wb_line <= 4'd0;
          wb_lane <= 1'b0;
          obs_s_q <= 1'b0;
          pat_aclk <= 4'd0;
          cnt_aclk <= 8'd0;
          grp_aclk <= 2'd0;
        end else begin
          go_arm <= 1'b0;
          dclr_arm <= 1'b0;
          if (tap_go_i) begin
            tap_target_h <= tap_target_i;
            tap_bit_sel_h <= tap_bit_sel_i;
            go_arm <= 1'b1;
            mv_pend <= 1'b1;
          end else if (go_arm)
            go_tog <= ~go_tog;
          if (drift_clr_i) begin
            dclr_arm <= 1'b1;
          end else if (dclr_arm)
            dclr_tog <= ~dclr_tog;

          done_s_q <= done_s;
          if (done_s_q ^ done_s) begin
            tap_current_aclk <= tap_current_h;
            at_limit_aclk <= at_limit_h;
            wb_busy <= 1'b1;
            wb_line <= 4'd0;
            wb_lane <= 1'b0;
          end else if (wb_busy) begin
            if (wb_last) begin
              wb_busy <= 1'b0;
              wb_init <= 1'b0;
              if (!wb_init) begin
                tap_done_seen <= 1'b1;
                mv_pend <= 1'b0;
              end
            end else if (wb_line == 4'd8) begin
              wb_line <= 4'd0;
              wb_lane <= 1'b1;
            end else
              wb_line <= wb_line + 4'd1;
          end
          // After the set above: a completion arriving with a new GO belongs
          // to the previous move.
          if (tap_go_i)
            tap_done_seen <= 1'b0;
          obs_s_q <= obs_s;
          if (obs_s_q ^ obs_s) begin
            pat_aclk <= pat_h;
            cnt_aclk <= cnt_h;
            grp_aclk <= grp_h;
          end
        end
      end

      always @(posedge hyperbus_clk_i or negedge hyperbus_rstn) begin
        if (!hyperbus_rstn) begin
          go_s_q <= 1'b0;
          tap_target_c <= DEFAULT_TAPS_ALL[9:0];
          tap_bit_sel_c <= 9'd0;
          tap_go_c <= 1'b0;
          dclr_s_q <= 1'b0;
          drift_clr_c <= 1'b0;
          done_tog <= 1'b0;
          done_d <= 1'b0;
          done_arm <= 1'b0;
          tap_current_h <= DEFAULT_TAPS_ALL[9:0];
          at_limit_h <= 1'b0;
          obs_tog <= 1'b0;
          obs_arm <= 1'b0;
          recv_d <= 1'b0;
          recv_d2 <= 1'b0;
          pat_h <= 4'd0;
          cnt_h <= 8'd0;
          grp_h <= 2'd0;
        end else begin
          go_s_q <= go_s;
          tap_go_c <= 1'b0;
          if (go_s_q ^ go_s) begin
            tap_target_c <= tap_target_h;
            tap_bit_sel_c <= tap_bit_sel_h;
            tap_go_c <= 1'b1;
          end
          dclr_s_q <= dclr_s;
          drift_clr_c <= (dclr_s_q ^ dclr_s);

          done_d <= tap_done_i;
          done_arm <= 1'b0;
          if (tap_done_i && !done_d) begin
            tap_current_h <= tap_current_i;
            at_limit_h <= tap_at_limit_i;
            done_arm <= 1'b1;
          end else if (done_arm)
            done_tog <= ~done_tog;

          // Copy the observation one edge after the window closes: latency_gate,
          // which lets the observer count, only drops on the first edge, and the
          // observer can still count a mismatch on it.
          recv_d  <= rx_receive_start;
          recv_d2 <= recv_d;
          obs_arm <= 1'b0;
          if (recv_d2 && !recv_d) begin
            pat_h <= rwds_pattern_i;
            cnt_h <= rwds_err_cnt_i;
            grp_h <= rwds_grp_i;
            obs_arm <= 1'b1;
          end else if (obs_arm)
            obs_tog <= ~obs_tog;
        end
      end
    end else begin : g_no_train
      assign tap_busy_o     = 1'b0;
      assign tap_done_o     = 1'b0;
      assign tap_current_o  = 10'd0;
      assign tap_at_limit_o = 1'b0;
      assign tap_cflag_o    = 1'b0;
      assign tap_go_block_o = 1'b0;
      assign tline_pos_o    = 10'd0;
      assign tline_init_o   = 1'b0;
      assign tline_init_addr_o = 5'd0;
      assign rwds_pattern_o = 4'd0;
      assign rwds_err_cnt_o = 8'd0;
      assign rwds_grp_o     = 2'd0;
      assign drift_o        = 1'b0;
      assign tap_target_o   = 10'd0;
      assign tap_bit_sel_o  = 9'd0;
      assign tap_go_o       = 1'b0;
      assign drift_clr_o    = 1'b0;
    end
  endgenerate

endmodule
