// -----------------------------------------------------------------------------
//   Copyright (c) 2025 by Lattice Semiconductor Corporation
//   ALL RIGHTS RESERVED
//   Subject to Lattice's Software License Agreement
// -----------------------------------------------------------------------------
// FIFO, single-clock or dual-clock, with an optional first-word-fall-through
// stage.
//
// pmi_fifo (CDC_EN = 0) or pmi_fifo_dc (CDC_EN = 1) with its own FWFT off
// (pmi_fwft "disable", no output register), and the FWFT stage of the AXI4
// interconnect IP's axi_fifo in front of it (hb_fifo_fwft, below). Structure
// and parameters follow axi_fifo.sv, with one difference: IMPLEMENTATION
// "HARD_IP" reaches the PMI FIFO as it is rather than as "EBR", because this
// IP needs the hard FIFO controller (see the RX FIFO in hyperbus_controller.v).
//
// Not pmi_fwft "enable": the FWFT stage pmi_fifo_dc adds for it,
// lscc_fifo_dc_fwft_fabric (Radiant 2026.1), can lose a word. If the word it
// holds is read in the read-clock cycle in which the core goes from empty to
// not empty, it fetches the next word and raises Empty in that same cycle;
// that word then stays behind Empty = 1 until the core has been not empty for
// two cycles running, which for the last word of a read never happens.
// pmi_fifo's own FWFT stage is not used either, so both kinds of FIFO have the
// same fall-through.
//
//   CDC_EN          0: pmi_fifo, on wr_clk_i. 1: pmi_fifo_dc
//   FAMILY          pmi_family, the normalised ARCH ("LIFCL" or "LAV-AT")
//   IMPLEMENTATION  pmi_implementation: "HARD_IP", "EBR" or "LUT"
//   RESET_MODE      pmi_resetmode, CDC_EN = 1 only: "async" or "sync".
//                   pmi_fifo has no reset mode; its reset is asynchronous
//   FWFT_EN         1: rd_data_o shows the head word while empty_o is low
//   FWFT_REG_EN     1: hold the head word in a register first (timing)
//   REGMODE         1: rd_data_o is the head word one read-clock cycle late
//
// rst_n resets the whole FIFO. With CDC_EN = 1, rp_rst_n resets its read side
// and the FWFT stage, which runs on rd_clk_i. With CDC_EN = 0 the FIFO and the
// FWFT stage run on wr_clk_i and rst_n resets both; rd_clk_i and rp_rst_n are
// not used. The almost-full and almost-empty flags are not used, and their
// levels are left at the PMI defaults.
// -----------------------------------------------------------------------------

module hb_fifo #(
  parameter integer CDC_EN         = 1,
  parameter         FAMILY         = "LIFCL",
  parameter         IMPLEMENTATION = "HARD_IP",
  parameter         RESET_MODE     = "async",
  parameter integer FIFO_DWIDTH    = 36,
  parameter integer FIFO_DEPTH     = 256,
  parameter integer FWFT_EN        = 1,
  parameter integer FWFT_REG_EN    = 0,
  parameter integer REGMODE        = 0
) (
  input  wire                   rst_n,
  input  wire                   rp_rst_n,
  input  wire                   wr_clk_i,
  input  wire                   rd_clk_i,
  input  wire                   wr_en_i,
  input  wire                   rd_en_i,
  input  wire [FIFO_DWIDTH-1:0] wr_data_i,
  output wire [FIFO_DWIDTH-1:0] rd_data_o,
  output wire                   empty_o,
  output wire                   full_o
);
  wire                   empty_w;
  wire                   rd_en_w;
  wire [FIFO_DWIDTH-1:0] rd_data_w;

  // The FWFT stage is instantiated in each branch, on that FIFO's read clock
  // and read reset directly, so neither reaches it through an extra net.
  generate
    if (CDC_EN == 0) begin : _NO_CDC_EN
      pmi_fifo #(
        .pmi_data_width     (FIFO_DWIDTH),
        .pmi_data_depth     (FIFO_DEPTH),
        .pmi_regmode        ("noreg"),
        .pmi_implementation (IMPLEMENTATION),
        .pmi_fwft           ("disable"),
        .pmi_family         (FAMILY)
      ) sc_fifo (
        .Data        (wr_data_i),
        .Clock       (wr_clk_i),
        .WrEn        (wr_en_i),
        .RdEn        (rd_en_w),
        .Reset       (~rst_n),
        .Q           (rd_data_w),
        .Empty       (empty_w),
        .Full        (full_o),
        .AlmostEmpty (),
        .AlmostFull  ()
      );

      hb_fifo_fwft #(
        .FIFO_DWIDTH (FIFO_DWIDTH),
        .FWFT_EN     (FWFT_EN),
        .FWFT_REG_EN (FWFT_REG_EN),
        .REGMODE     (REGMODE)
      ) fifo_fwft (
        .rst_i     (~rst_n),
        .clk_i     (wr_clk_i),
        .empty_i   (empty_w),
        .rd_data_i (rd_data_w),
        .rd_en_o   (rd_en_w),
        .rd_en_i   (rd_en_i),
        .rd_data_o (rd_data_o),
        .empty_o   (empty_o)
      );
    end else begin : _CDC_EN
      pmi_fifo_dc #(
        .pmi_data_width_w   (FIFO_DWIDTH),
        .pmi_data_width_r   (FIFO_DWIDTH),
        .pmi_data_depth_w   (FIFO_DEPTH),
        .pmi_data_depth_r   (FIFO_DEPTH),
        .pmi_regmode        ("noreg"),
        .pmi_resetmode      (RESET_MODE),
        .pmi_implementation (IMPLEMENTATION),
        .pmi_fwft           ("disable"),
        .pmi_family         (FAMILY)
      ) dc_fifo (
        .Data        (wr_data_i),
        .WrClock     (wr_clk_i),
        .RdClock     (rd_clk_i),
        .WrEn        (wr_en_i),
        .RdEn        (rd_en_w),
        .Reset       (~rst_n),
        .RPReset     (~rp_rst_n),
        .Q           (rd_data_w),
        .Empty       (empty_w),
        .Full        (full_o),
        .AlmostEmpty (),
        .AlmostFull  ()
      );

      hb_fifo_fwft #(
        .FIFO_DWIDTH (FIFO_DWIDTH),
        .FWFT_EN     (FWFT_EN),
        .FWFT_REG_EN (FWFT_REG_EN),
        .REGMODE     (REGMODE)
      ) fifo_fwft (
        .rst_i     (~rp_rst_n),
        .clk_i     (rd_clk_i),
        .empty_i   (empty_w),
        .rd_data_i (rd_data_w),
        .rd_en_o   (rd_en_w),
        .rd_en_i   (rd_en_i),
        .rd_data_o (rd_data_o),
        .empty_o   (empty_o)
      );
    end
  endgenerate
endmodule

// -----------------------------------------------------------------------------
// hb_fifo_fwft -- the FWFT stage of axi_fifo (axi_fifo_fwft_handler in the
// AXI4 interconnect IP), logic unchanged, written in Verilog-2001 and renamed
// so the two IPs' sources can share a library.
//
// It only works against a FIFO whose data appears the read-clock cycle after
// a read and whose empty flag is a register on the read clock: pmi_fifo or
// pmi_fifo_dc with pmi_fwft "disable" and pmi_regmode "noreg", as above.
//
// Unlike the PMI FIFOs' own FWFT, each rd_en_i takes one word out of the
// FIFO: reading N words takes N rd_en_i, and empty_o rises after the last.
// REGMODE is a number: 0 or 1.
// -----------------------------------------------------------------------------
module hb_fifo_fwft #(
  parameter integer FIFO_DWIDTH = 8,
  parameter integer FWFT_EN     = 1,
  parameter integer FWFT_REG_EN = 0,
  parameter integer REGMODE     = 0
) (
  input  wire                   rst_i,
  input  wire                   clk_i,
  // FIFO side
  input  wire                   empty_i,
  input  wire [FIFO_DWIDTH-1:0] rd_data_i,
  output wire                   rd_en_o,
  // user side
  input  wire                   rd_en_i,
  output wire [FIFO_DWIDTH-1:0] rd_data_o,
  output wire                   empty_o
);
  wire [FIFO_DWIDTH-1:0] rd_data_o_nxt;

  generate
    if (FWFT_EN == 0) begin : _FWFT_DISABLE
      assign empty_o       = empty_i;
      assign rd_en_o       = rd_en_i;
      assign rd_data_o_nxt = rd_data_i;
    end else begin : _FWFT_ENABLE
      reg  data_valid_o /* synthesis syn_preserve=1 */;
      reg  data_valid;
      wire data_valid_nxt;
      wire rd_en_r;

      // Reads the FIFO whenever it is not empty and the stage is free or is
      // being read: once after empty_i falls, then with each rd_en_r.
      assign rd_en_o        = ~empty_i & (~data_valid | (rd_en_r & data_valid));
      // Holds a word until rd_en_r takes it with the FIFO empty.
      assign data_valid_nxt = rd_en_o ? 1'b1 :
                              rd_en_r ? 1'b0 : data_valid;

      // Two copies: one for use here, one for the port, kept apart.
      always @(posedge clk_i or posedge rst_i)
        if (rst_i) begin
          data_valid   <= 1'b0;
          data_valid_o <= 1'b0;
        end else begin
          data_valid   <= data_valid_nxt;
          data_valid_o <= data_valid_nxt;
        end

      if (FWFT_REG_EN == 0) begin : _FWFT_NO_REG
        assign rd_en_r       = rd_en_i;
        assign empty_o       = ~data_valid_o;
        assign rd_data_o_nxt = rd_data_i;
      end else begin : _FWFT_REG
        reg                   data_valid_r;
        reg                   data_valid_r_o /* synthesis syn_preserve=1 */;
        wire                  data_valid_r_nxt;
        // The head word, held here to ease routing from the EBR.
        reg [FIFO_DWIDTH-1:0] rd_data_r;

        // Loads the head register once after data_valid rises, then with
        // each rd_en_i.
        assign rd_en_r          = data_valid & (~data_valid_r | (rd_en_i & data_valid_r));
        // Holds until rd_en_i takes the word with nothing behind it.
        assign data_valid_r_nxt = rd_en_r ? 1'b1 :
                                  rd_en_i ? 1'b0 : data_valid_r;
        assign empty_o          = ~data_valid_r_o;
        assign rd_data_o_nxt    = rd_data_r;

        always @(posedge clk_i or posedge rst_i)
          if (rst_i) begin
            data_valid_r   <= 1'b0;
            data_valid_r_o <= 1'b0;
            rd_data_r      <= {FIFO_DWIDTH{1'b0}};
          end else begin
            data_valid_r   <= data_valid_r_nxt;
            data_valid_r_o <= data_valid_r_nxt;
            if (rd_en_r)
              rd_data_r    <= rd_data_i;
          end
      end
    end

    if (REGMODE == 0) begin : _NO_REGMODE
      assign rd_data_o = rd_data_o_nxt;
    end else begin : _REGMODE
      reg [FIFO_DWIDTH-1:0] rd_data_o_r;
      assign rd_data_o = rd_data_o_r;
      always @(posedge clk_i or posedge rst_i)
        if (rst_i)
          rd_data_o_r <= {FIFO_DWIDTH{1'b0}};
        else
          rd_data_o_r <= rd_data_o_nxt;
    end
  endgenerate
endmodule
