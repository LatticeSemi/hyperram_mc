// -----------------------------------------------------------------------------
//   Copyright (c) 2025 by Lattice Semiconductor Corporation
//   ALL RIGHTS RESERVED
//   Subject to Lattice's Software License Agreement
// -----------------------------------------------------------------------------
// One x8 HyperBus lane: everything between the controller's parallel data and
// the pads that face one HyperRAM device (DQ[7:0], RWDS, CK, CK#, CS#,
// RESET#).
//
// Contains, per lane:
//   - 9 identical bidirectional slices (DQ[7:0] + RWDS), each an ODDR for
//     write, a BB tristate buffer at the pad, a runtime delay line, and an
//     IDDR for read capture
//   - the CK / CK# output pair, the only pads on the shifted clock
//   - CS# and RESET# output pads
//   - the tap controller that trains all nine delay lines (read training only)
//   - the RWDS observer that finds beat 0, and flags drift (read training
//     only)
//
// The lane is family-neutral: every primitive difference is inside hb_prim
// and hb_idelay, selected by ARCH.
//
// DQ, RWDS and RESET# are clocked by clk_i (clk0). CK, CK# and CS# are
// launched from clk270_i (CS# through its own ODDR, D0 the previous value
// and D1 the new one, so that it moves a quarter period after the clk0 edge
// that set it, like CK does -- see u_cs).
//
// The CK ODDR runs on the 270 deg clock with D0/D1 SWAPPED, which puts the CK
// rising edge at 90 deg -- the same waveform a 90 deg clock with the natural
// D0/D1 order would give. Driving it from 90 deg directly is what the earlier
// revision did, and it fails timing: clk_en is computed on clk0, so clk0 ->
// clk90 gives the term only 1.25 ns at 200 MHz. clk0 -> clk270 gives 3.75 ns.
// Do not "simplify" this back to a 90 deg clock with D0=clk_d2, D1=0: that
// both breaks timing and inverts CK.
//
// Beat order: ODDR D0 is the first (rising) beat and is dq_rawdata_o[i+8] /
// rwds_o[1]. On the way in, a word's first beat is returned in
// dq_rawdata_i[i+8] / rwds_i[1] and its second in [i+0] / rwds_i[0]; which
// IDDR samples those are is under "Read beat packing" below. Swapping the
// halves would byte-swap every transfer.
//
// clk_en == 0 runs CK. clk_en == 1 holds CK. The plan sketch that drives
// ODDR.D0 with clk_en directly is the opposite polarity of phy_rst.
//
// dq_out_en / rwds_out_en are already the BB.T polarity: 1 is high-Z.
// They are pipelined, reset to 1, and used as T with no inversion. Every
// pad has its own final register of the pipeline (fanout 1, so it packs
// into the I/O cell with the ODDR); which stage feeds it depends on the
// family (see the output-enable pipelines below).
//
// Each line's default tap comes in two forms from hyperram_mc, which derives
// both from the same parameters: DEL_VALUE_n, the string its delay cell
// reloads to (DQn, and RWDS as line 8), and DEFAULT_TAPS, the integers the tap
// controller walks from. RD_TRAINING_EN = 0 leaves the tap controller and the
// RWDS drift logic out; the delay cells then hold their DEL_VALUE for good.
// -----------------------------------------------------------------------------

module hyperbus_phy #(
  parameter ARCH                    = "LIFCL",
  parameter RD_TRAINING_EN          = 1,
  parameter DEL_VALUE_0             = "48",
  parameter DEL_VALUE_1             = "48",
  parameter DEL_VALUE_2             = "48",
  parameter DEL_VALUE_3             = "48",
  parameter DEL_VALUE_4             = "48",
  parameter DEL_VALUE_5             = "48",
  parameter DEL_VALUE_6             = "48",
  parameter DEL_VALUE_7             = "48",
  parameter DEL_VALUE_8             = "48",
  parameter [89:0] DEFAULT_TAPS     = {9{10'd48}}
) (
  input              rst_i,
  input              clk_i,
  input              clk270_i,

  input  wire        csn_raw,
  input  wire        reset_raw,
  input  wire        clk_en,
  input  wire        clk_post_en,
  input  wire [15:0] dq_rawdata_o,
  output wire [15:0] dq_rawdata_i,
  input  wire        dq_out_en,

  input  wire [1:0]  rwds_o,
  output wire [1:0]  rwds_i,
  input  wire        rwds_out_en,

  input  wire        latency_gate,
  input  wire [10:0] data_cycles,
  output wire        beat0_mark,
  // The word grouping in use: 1 when the first beat of the last burst landed
  // in the rising-edge sample (the "early" grouping), 0 for "late". For TOBS.
  output wire        grp_early_o,
  output wire [3:0]  rwds_pattern,
  output wire [7:0]  rwds_err_cnt,
  output wire        drift,
  input  wire        drift_clr,

  input  wire [9:0]  tap_target,
  input  wire        tap_go,
  input  wire [8:0]  tap_bit_sel,
  output wire        tap_busy,
  output wire        tap_done,
  output wire [9:0]  tap_current,
  output wire        tap_at_limit,
  output wire        tap_cflag,

  output wire        clk_lvds_o,
  output wire        clkn_lvds_o,
  output wire        csn_o,
  output wire        reset_o,
  inout  wire [7:0]  dq_io,
  inout  wire        rwds_io
);
  // ---------------------------------------------------------------------
  // Reset synchronisation. rst_i arrives asynchronous to both clocks, so it
  // is synchronised separately into each domain. Two domains means two
  // synchronisers; the CK ODDR's reset must be clk270-domain.
  // ---------------------------------------------------------------------
  wire clk_rst;
  wire clk270_rst;

  // rst_i is active HIGH; lscc_reset_async takes an active-low source and
  // offers both polarities out, so it is fed ~rst_i and dest_rst is taken.
  //
  // Its assert path is asynchronous, which is stronger than the INIT_VAL=1
  // this replaced. That only set the power-on VALUE of the flops, so the
  // output-enable path was safe at time 0 and then depended on a dest_clk
  // edge arriving to track rst_i. Here the reset is DRIVEN the moment rst_i
  // rises, with or without a clock, so BB.T is held tri-state from the start
  // and stays held however late the clock starts. Release is still retimed
  // onto two dest_clk edges, which is the part that has to be synchronous.
  lscc_reset_async #(.SYNC_STAGE(2)) clk_rst_sync (
    .src_rst_n  (~rst_i),
    .dest_clk   (clk_i),
    .dest_rst   (clk_rst),
    .dest_rst_n ()
  );
  lscc_reset_async #(.SYNC_STAGE(2)) clk270_rst_sync (
    .src_rst_n  (~rst_i),
    .dest_clk   (clk270_i),
    .dest_rst   (clk270_rst),
    .dest_rst_n ()
  );

  // ---------------------------------------------------------------------
  // Output-enable pipelines. Each BB.T is driven from a shift of the
  // controller's enable so the tristate turns on and off in step with the
  // DDR data it gates, rather than a cycle early and cutting the last beat.
  // They reset to 1 (high-Z), so the bus is released before anything else
  // is valid.
  //
  // The shared stages below are the lane's view of the enable; the stage
  // that reaches each pad is a register of that pad's own, in the slice
  // (see "The tristate register, one per pad" there), fed from the stage
  // BEFORE the lane's tap so the timing at the pad is the same.
  //
  // The tap is the output register's latency, which differs by family:
  // ODDRX1A (Avant) puts D0/D1 on the pad one clk_i cycle sooner than
  // ODDRX1 (Nexus), as measured with the Radiant 2026.1 simulation models,
  // so Avant takes the enable one stage earlier. Tapped at the Nexus depth,
  // an Avant pad would open a cycle after its first command byte and stay
  // driven a cycle after CS# rises.
  // ---------------------------------------------------------------------
  // 1 = high-Z. Reset to released. Three stages; the tap is chosen below.
  reg dq_out_en_ff0   = 1'b1, dq_out_en_ff1   = 1'b1, dq_out_en_ff2   = 1'b1;
  reg rwds_out_en_ff0 = 1'b1, rwds_out_en_ff1 = 1'b1, rwds_out_en_ff2 = 1'b1;
  reg clk_post_en_ff0 = 1'b1, clk_post_en_ff1 = 1'b1, clk_post_en_ff2 = 1'b1;

  always @(posedge clk_i or posedge clk_rst) begin
    if (clk_rst) begin
      dq_out_en_ff0 <= 1'b1;
      dq_out_en_ff1 <= 1'b1;
      dq_out_en_ff2 <= 1'b1;
    end else begin
      dq_out_en_ff0 <= dq_out_en;
      dq_out_en_ff1 <= dq_out_en_ff0;
      dq_out_en_ff2 <= dq_out_en_ff1;
    end
  end

  always @(posedge clk_i or posedge clk_rst) begin
    if (clk_rst) begin
      rwds_out_en_ff0 <= 1'b1;
      rwds_out_en_ff1 <= 1'b1;
      rwds_out_en_ff2 <= 1'b1;
    end else begin
      rwds_out_en_ff0 <= rwds_out_en;
      rwds_out_en_ff1 <= rwds_out_en_ff0;
      rwds_out_en_ff2 <= rwds_out_en_ff1;
    end
  end

  // The lane's enable at the pads' timing (the testbenches read the bus
  // direction from these). The pads themselves do not use them: each slice
  // below keeps its own copy of the stage BEFORE this one, see there.
  wire dq_t   = (ARCH == "LAV-AT") ? dq_out_en_ff1   : dq_out_en_ff2;
  wire rwds_t = (ARCH == "LAV-AT") ? rwds_out_en_ff1 : rwds_out_en_ff2;
  wire dq_t_src   = (ARCH == "LAV-AT") ? dq_out_en_ff0   : dq_out_en_ff1;
  wire rwds_t_src = (ARCH == "LAV-AT") ? rwds_out_en_ff0 : rwds_out_en_ff1;

  // clk_post_en is still driven by the controller. The pad is an OB, not an
  // OBZ; the pipe keeps the port from being dropped at the instantiation.
  always @(posedge clk_i or posedge clk_rst) begin
    if (clk_rst) begin
      clk_post_en_ff0 <= 1'b1;
      clk_post_en_ff1 <= 1'b1;
      clk_post_en_ff2 <= 1'b1;
    end else begin
      clk_post_en_ff0 <= clk_post_en;
      clk_post_en_ff1 <= clk_post_en_ff0;
      clk_post_en_ff2 <= clk_post_en_ff1;
    end
  end
  wire _clk_post_unused = clk_post_en_ff2;

  // ---------------------------------------------------------------------
  // CK generation. HyperBus requires CK to stop between bursts, so the ODDR
  // data pair is a gate term rather than a constant -- and that term is the
  // one signal that crosses clk0 -> clk270. See the header for why that
  // crossing dictates the 270 deg choice.
  // ---------------------------------------------------------------------
  // clk_en == 1 holds CK stopped. clk_en == 0 lets it toggle. Shaped on clk0;
  // the ODDR samples it on clk270. That is a timed path, not a synchroniser.
  reg  clk_d1_buf;
  wire clk_d2;
  always @(posedge clk_i or posedge clk_rst) begin
    if (clk_rst)
      clk_d1_buf <= 1'b1;
    else if (clk_en)
      clk_d1_buf <= 1'b0;
    else
      clk_d1_buf <= 1'b1;
  end
  assign clk_d2 = clk_en ? 1'b0 : clk_d1_buf;

  wire clk_p_o, clk_n_o;
  // D0/D1 swapped against the natural order on purpose -- see the header.
  // On clk270, D1 is what appears from 450 deg, i.e. 90 deg of the next
  // cycle, so CK still rises at 90 deg relative to clk0.
  hb_oddr #(.ARCH(ARCH)) u_clk (
    .d0   (1'b0),
    .d1   (clk_d2),
    .sclk (clk270_i),
    .rst  (clk270_rst),
    .q    (clk_p_o)
  );
  hb_oddr #(.ARCH(ARCH)) u_clkn (
    .d0   (1'b1),
    .d1   (~clk_d2),
    .sclk (clk270_i),
    .rst  (clk270_rst),
    .q    (clk_n_o)
  );
  OB clk_bb  (.I(clk_p_o), .O(clk_lvds_o));
  OB clkn_bb (.I(clk_n_o), .O(clkn_lvds_o));

  // ---------------------------------------------------------------------
  // RESET# and CS# output pads. Both are output-only and stay on clk0. While
  // reset is active RESET# is driven low and CS# is driven high (deselected).
  // ---------------------------------------------------------------------
  // RESET# glitch suppression. The ODDR model samples D before RST on the
  // same edge, which produced a one-delta high. Gate D to 0 while reset is
  // active.
  wire reset_raw_d = clk_rst ? 1'b0 : reset_raw;
  hb_oddr #(.ARCH(ARCH)) u_rst (
    .d0   (reset_raw_d),
    .d1   (reset_raw_d),
    .sclk (clk_i),
    .rst  (clk_rst),
    .q    (reset_o)
  );

  // CS# stays HIGH throughout reset. HyperRAM requires CS# high for all of
  // RESET# low and until at least tRH (200 ns) after RESET# rises, and allows
  // no bus transaction during tRP or tRPH (Infineon S27KS0641 section 7.7,
  // Winbond W958D6NW section 11.3.6). tRH is a minimum delay before CS# may
  // go LOW, so it is met by keeping CS# high; the controller's first access
  // comes after the tVCS wait, far beyond it.
  //
  // This ODDR is deliberately never reset. ODDRX1's output register has
  // OUT_SR = "RESET", so asserting RST forces Q low -- selecting the device --
  // whatever D is. Gating D to 1 instead drives CS# high from the first clk0
  // edge, and clk_rst is already asserted at time 0.
  //
  // CS# is launched from clk270 like CK, a quarter period after the clk0
  // edge that sets it: D0 carries the previous value until 90 deg of the
  // next clk0 cycle, D1 the new one from there.
  //
  // WHY. The last beat of a read is the only beat with no CK edge after it.
  // Every other beat is replaced by the next one; the last stays on DQ only
  // until the memory sees CS# high, and then it is released within tOZ
  // (DQ) / tDSZ (RWDS): 5 to 6 ns MAXIMUM in the HyperRAM datasheets, with
  // no minimum, so a fast part may release at once. The PHY samples that
  // beat at a fixed IDDR instant that can be up to half a period after it
  // arrives, a round trip after the CK edge that launched it. So CS# high,
  // plus whatever tOZ the part actually has, must reach the memory later
  // than the sample. The only term this design controls is where CS# rises
  // relative to the last CK falling edge (tCSH, minimum 0 in the datasheet,
  // no maximum short of tCSM), and that gap is the margin:
  //
  //   1.0.0 PHY, CK and CS# both on clk0      half a period (2.5 ns)  works
  //   1.1.0, CK moved to clk270, CS# on clk0  quarter period (1.25)   margin halved
  //   this: CS# on clk270 like CK             half a period           works
  //
  // (200 MHz figures. With a 2.7 ns tCKD and 2 ns of board each way, the
  // last beat is sampled at the FPGA 9.1 ns after the memory saw its CK
  // edge; CS# at 1.25 ns asked the part to hold 2.1 ns past CS# high, at
  // 2.5 ns 0.85 ns. Neither is guaranteed by a datasheet, but the half
  // period is what the 1.0.0 design was proven with.)
  //
  // CK stops after its last falling edge in every version; ending a
  // transaction with CS# high while the clock is idle is the normal HyperBus
  // end (the datasheet: "transfers can be ended at any time by bringing CS#
  // high when the clock is idle"). What was NOT done is to add margin with
  // a whole idle cycle: an experiment that held CS# low one more cycle with
  // CK already stopped passed every simulation, and on the board no read
  // completed afterwards -- the controller saw no RWDS edge inside its
  // window on any read, from the ID read at init on, and TOBS read 0 (see
  // phy_rst in hyperbus_controller). The bus was not probed and the cause
  // was not isolated; the datasheet allows the idle clock (CS# low with the
  // clock stable is its "Active Clock Stop" state, entered after
  // tACC + 30 ns, data held and driven), so it is not a timing violation on
  // paper. If more margin is ever needed, keep CK running for another cycle
  // (a clocked dummy beat) and end as here. CS# low to the first CK rising
  // edge stays a full clk0 period.
  wire csn_raw_d = clk_rst ? 1'b1 : csn_raw;
  reg  csn_raw_q;                      // csn_raw_d, one clk0 cycle ago
  always @(posedge clk_i or posedge clk_rst) begin
    if (clk_rst) csn_raw_q <= 1'b1;
    else         csn_raw_q <= csn_raw_d;
  end

  hb_oddr #(.ARCH(ARCH)) u_cs (
    .d0   (csn_raw_q),
    .d1   (csn_raw_d),
    .sclk (clk270_i),
    .rst  (1'b0),
    .q    (csn_o)
  );

  // ---------------------------------------------------------------------
  // Tap controller. One per lane, fanning out to all nine delay lines.
  // Without read training there is none: the cells are loaded once after
  // reset and never moved, and the coarse band stays at 0 (every Nexus
  // default is 0..63).
  // ---------------------------------------------------------------------
  wire [8:0]  ld_n, mv, dir, cflag;
  wire [17:0] coarse;
  wire [8:0]  q0, q1;

  generate
    if (RD_TRAINING_EN != 0) begin : g_tap
      hb_tap_ctl #(
        .ARCH         (ARCH),
        .MOVE_CYCLES  (2),
        .DEFAULT_TAPS (DEFAULT_TAPS)
      ) u_tap (
        .clk         (clk_i),
        .rst         (clk_rst),
        .tap_target  (tap_target),
        .go          (tap_go),
        .bit_sel     (tap_bit_sel),
        .busy        (tap_busy),
        .done        (tap_done),
        .tap_current (tap_current),
        .at_limit    (tap_at_limit),
        .load_n      (ld_n),
        .move        (mv),
        .direction   (dir),
        .coarse      (coarse)
      );
      // CFLAG is the delay cell's own end-of-range level. The move engine does
      // not look at it. Reduce the selected slices to one bit for the CSR.
      assign tap_cflag = |(cflag & tap_bit_sel);
    end else begin : g_no_tap
      // No boot LOAD here, and none is needed. It used to exist because the
      // Avant DELAYD sits at tap 0 rather than DEL_VALUE until it is loaded --
      // but with training off hb_idelay now takes DELAYE, which has no LOAD pin
      // and holds DEL_VALUE from the start. DELAYB is the same on Nexus. These
      // four assignments only keep the unused ports driven.
      assign ld_n         = {9{1'b1}};
      assign mv           = 9'd0;
      assign dir          = 9'd0;
      assign coarse       = 18'd0;
      assign tap_busy     = 1'b0;
      assign tap_done     = 1'b0;
      assign tap_current  = 10'd0;
      assign tap_at_limit = 1'b0;
      assign tap_cflag    = 1'b0;
    end
  endgenerate

  // ---------------------------------------------------------------------
  // The nine bidirectional slices. Index 0..7 are DQ, index 8 is RWDS --
  // RWDS is built identically because it is bidirectional too: a write mask
  // outbound, a read strobe inbound.
  //
  // Per slice the path is
  //   write : d0/d1 -> hb_oddr -> BB.I -> pad
  //   read  : pad -> BB.O -> hb_idelay -> hb_iddr -> q0/q1
  // One clock (clk_i) on both directions, because a bidirectional pad may
  // only have one. One delay cell, spent on the input side.
  // ---------------------------------------------------------------------
  genvar i;
  generate
    for (i = 0; i < 9; i = i + 1) begin : slice
      wire d0 = (i == 8) ? rwds_o[1] : dq_rawdata_o[i+8];
      wire d1 = (i == 8) ? rwds_o[0] : dq_rawdata_o[i];
      // The tristate register, one per pad with a fanout of one, so that
      // Radiant packs it into the I/O cell's own T register next to the
      // ODDR and the enable reaches the pad on the same path as the data.
      // Shared across the eight DQ pads of a lane it stays in the fabric,
      // and its route to each pad is unconstrained and differs per build:
      // in a 200 MHz LFMXO5-65T build the data reached the pads 1.69 ns
      // after the clock and the enable 2.80 to 3.82 ns after it, so on the
      // slowest pads the device sampled the first write beat (a quarter
      // period after the data edge) while the pad was still pulled down,
      // and bit 1 of each lane read back 0 in the first beat of every word.
      // RWDS never suffered because its register already had a fanout of
      // one. syn_preserve keeps synthesis from merging the nine copies back
      // into one; it is fed from the stage before the lane's tap, so the
      // enable timing is unchanged.
      //
      // The write-side race, at 200 MHz (READ_WRITE_PATH_FIXES.html,
      // Figures 13 and 14; 1 character = 0.25 ns, t = 0 at the clk0 edge
      // that launches beat A). CK is launched by its ODDR on clk270 with
      // D0/D1 swapped, so it rises 1.25 ns after the clk0 edge; CK and DQ
      // go through the same kind of I/O cell, so both reach the pad 1.69 ns
      // later and CK still rises a quarter period after the data. The
      // memory samples each beat on the CK edge at its pins.
      //
      //   ns                          -5                  0                   5
      //   clk0                    ____|---------|_________|---------|_________|---------|_
      //   clk270 (CK ODDR clk)    ___________________|---------|_________|---------|______
      //   CK launched (ODDR Q)    _________|---------|_________|---------|_________|------
      //   CK at the pad +1.69     ________________|---------|_________|---------|_________
      //   DQ launched (ODDR Q)    <-------CA2 word-------><---A----><---B----><---A1--->..
      //   DQ at the pad +1.69     <-----------CA2 word----------><---A----><---B----><-A1>
      //   memory samples                                              ^ A at 2.94
      //                                                                         ^ B 5.44
      //
      //   BEFORE
      //    enable launched        ------------------------|_______________________________
      //    enable at pad DQ9      ---------------------------------------|________________
      //    DQ9 pad, memory view                                  vvvvvvvv
      //                             ^ v = pull-down until the enable arrives:
      //                               A is sampled as 0 at 2.94
      //
      //   AFTER
      //    enable launched        ----|___________________________________________________
      //    enable at the pad      -----------|____________________________________________
      //    every DQ pad           <-----------CA2 word----------><---A----><---B----><-A1>
      //                             ^ driven from -3.31 ns, 6.25 ns before the sample
      //                             (low = driving; the enable is the BB.T polarity, 1 = released)
      //
      // Two changes, each enough on its own, both made:
      //   1. this register: the enable takes the data's path to the pad, so
      //      both edges of it arrive 1.69 ns after their clk0 edge, like the
      //      data, on every pad and in every build;
      //   2. the controller turns the DQ drivers on one HyperBus cycle
      //      before the first beat (the lead cycle before CA0, and the last
      //      latency cycle of a write; hyperbus_controller ST_DATA_0B_LEAD
      //      and ST_DATA_4_LATENCY), where nothing else drives DQ.
      // Only the turn-on edge moved. The turn-off edge is unchanged: the
      // drivers release in the cleanup entry after the last data beat, as
      // before. Margin to the memory's first sample: 6.25 ns from this
      // register (4.1 ns even on the old slowest route) against 1.25 ns.
      reg  t /* synthesis syn_preserve=1 */ = 1'b1;
      always @(posedge clk_i or posedge clk_rst) begin
        if (clk_rst) t <= 1'b1;
        else         t <= (i == 8) ? rwds_t_src : dq_t_src;
      end
      wire o_raw, pad_i, dly;
      hb_oddr #(.ARCH(ARCH)) u_o (
        .d0   (d0),
        .d1   (d1),
        .sclk (clk_i),
        .rst  (clk_rst),
        .q    (o_raw)
      );
      if (i == 8) begin : g_rwds
        BB u_b (.I(o_raw), .T(t), .O(pad_i), .B(rwds_io));
      end else begin : g_dq
        BB u_b (.I(o_raw), .T(t), .O(pad_i), .B(dq_io[i]));
      end
      // DEL_VALUE must reach the cell as a string parameter; a value built in
      // RTL arrives in the netlist as a number. Selecting among parameters
      // keeps it a string.
      localparam DEL = (i == 0) ? DEL_VALUE_0 : (i == 1) ? DEL_VALUE_1 :
                       (i == 2) ? DEL_VALUE_2 : (i == 3) ? DEL_VALUE_3 :
                       (i == 4) ? DEL_VALUE_4 : (i == 5) ? DEL_VALUE_5 :
                       (i == 6) ? DEL_VALUE_6 : (i == 7) ? DEL_VALUE_7 :
                                  DEL_VALUE_8;
      // MOVABLE follows RD_TRAINING_EN: with training off nothing ever moves
      // this line, so take the static primitive (DELAYB / DELAYE) and save the
      // movable cell's control interface. DEL_VALUE is unchanged either way.
      hb_idelay #(.ARCH(ARCH), .DEL_VALUE(DEL),
                  .MOVABLE(RD_TRAINING_EN != 0)) u_d (
        .a         (pad_i),
        .z         (dly),
        .load_n    (ld_n[i]),
        .move      (mv[i]),
        .direction (dir[i]),
        .coarse    (coarse[2*i +: 2]),
        .cflag     (cflag[i])
      );
      hb_iddr #(.ARCH(ARCH)) u_i (
        .d    (dly),
        .sclk (clk_i),
        .rst  (clk_rst),
        .q0   (q0[i]),
        .q1   (q1[i])
      );
    end
  endgenerate

  // ---------------------------------------------------------------------
  // Read beat packing: which two IDDR samples make a word.
  //
  // The IDDR takes a snapshot of each pad at every clk0 rising edge (q0)
  // and every falling edge (q1). CK leaves on the 270 deg clock, so beat A
  // of a word is launched a quarter period after the clk0 edge and arrives
  // back a round trip later (tCKD, pads, traces, clock tree); beat B follows
  // half a period after A. A beat is on the pin for half a period, so
  // exactly one snapshot falls inside it. Which KIND of snapshot that is
  // depends only on the round trip modulo one period, which differs from
  // board to board and moves with temperature. Two cases:
  //
  //   LATE  pairing: the first snapshot inside beat A is a falling edge.
  //                  A is in q1 of cycle N, B in q0 of cycle N+1:
  //                  word = {q1(N), q0(N+1)}   (the word straddles a cycle)
  //   EARLY pairing: the first snapshot inside beat A is a rising edge.
  //                  A is in q0 of cycle N, B in q1 of the same cycle:
  //                  word = {q0(N), q1(N)}     (the word sits in one cycle)
  //
  // Cycle by cycle at 200 MHz, one column per clk0 cycle (the pair of
  // snapshots captured in that cycle; register delays left out). RWDS is
  // drawn at 16 characters per 5 ns period: rising edge at the column's
  // left edge, falling edge at its middle.
  //
  //   LATE case (READ_WRITE_PATH_FIXES.html, Figure 9):
  //   round trip 0.6 ns, RWDS rises at the IDDR at 6.85 ns
  //                             cycle 0         cycle 1         cycle 2         cycle 3
  //                         +---------------+---------------+---------------+---------------+
  //   RWDS at the IDDR      ______________________|-------|_______|-------|_______|-------|_
  //   q0 (rising edge)         0 released      0 released        0 = B0          0 = B1
  //   q1 (falling edge)        0 released        1 = A0          1 = A1          1 = A2
  //   pair {q1,q0}               {0,0}           {1,0}           {1,0}           {1,0}
  //   changed vs prev?        (gate opens)    YES: beat 0       (found)         (found)
  //   beat0_mark / first_q0        -        mark, first_q0=0       -               -
  //   late {q1(N),q0(N+1)}       {-,-}         {A0,B0} ok      {A1,B1} ok         ...
  //   early {q0(N),q1(N)}        {-,-}           {-,A0}         {B0,A1}         {B1,A2}
  //   chosen                                      late            late            late
  //
  //   In cycle 1 the pair changes from {0,0} to {1,0}: the falling-edge bit
  //   moved and the rising-edge bit did not, so first_q0 = 0 and the word is
  //   the LATE candidate {q1(1), q0(2)} = {A0, B0}. The early candidate of
  //   that cycle would pair the released bus with A0.
  //
  //   EARLY case (READ_WRITE_PATH_FIXES.html, Figure 10):
  //   round trip 2.0 ns, RWDS rises at the IDDR at 8.25 ns
  //                             cycle 0         cycle 1         cycle 2         cycle 3
  //                         +---------------+---------------+---------------+---------------+
  //   RWDS at the IDDR      __________________________|-------|_______|-------|_______|-----
  //   q0 (rising edge)         0 released      0 released        1 = A0          1 = A1
  //   q1 (falling edge)        0 released      0 released        0 = B0          0 = B1
  //   pair {q1,q0}               {0,0}           {0,0}           {0,1}           {0,1}
  //   changed vs prev?        (gate opens)         no         YES: beat 0       (found)
  //   beat0_mark / first_q0        -               -        mark, first_q0=1       -
  //   late {q1(N),q0(N+1)}       {-,-}           {-,A0}         {B0,A1}         {B1,A2}
  //   early {q0(N),q1(N)}        {-,-}           {-,-}         {A0,B0} ok      {A1,B1} ok
  //   chosen                                                     early           early
  //
  //   RWDS arrives 1.4 ns later, so the first change is in cycle 2 and it is
  //   the rising-edge bit that moved: first_q0 = 1 and the word is the EARLY
  //   candidate {q0(2), q1(2)} = {A0, B0}. The late candidate would glue the
  //   released bus to A0, then B0 to A1: every word half of two words.
  //
  // Each pairing is right for exactly half a period of round trip. A fixed
  // pairing (the 1.0.0 PHY chose one at generation with DELAY_HALF_CYCLE;
  // this PHY first assumed LATE) therefore passes on one board and returns
  // every word as half of two words on another, at every tap: the delay
  // taps move the sample by at most 2.4 ns on Nexus and cannot carry a board
  // from one half into the other with margin.
  //
  // HOW THE PAIRING IS DECIDED, per burst, with no knowledge of the round
  // trip. RWDS is co-timed with DQ and its first edge of a burst arrives with
  // beat A (RWDS is high for A, low for B). RWDS goes through a pad slice of
  // its own, so hb_rwds_obs sees the same two snapshots per cycle,
  // sample = {rwds_q1, rwds_q0}. While latency_gate is high it compares each
  // cycle's pair with the previous cycle's (prev); the first cycle in which
  // they differ is the cycle beat A arrived (beat0_mark). In that cycle
  //
  //   first_q0 = (sample[0] != prev[0])
  //
  // asks whether the RISING-edge snapshot (bit 0 = rwds_q0) is the one that
  // changed. If it did, the rising edge saw the strobe edge first, A is in
  // q0, and the pairing is EARLY (first_q0 = 1). If only the falling-edge
  // snapshot changed, the falling edge saw it first, A is in q1, and the
  // pairing is LATE (first_q0 = 0).
  //
  // Below, q0_d1/q1_d1 hold last cycle's snapshots, so both candidate words
  // exist every cycle on the same timing: late = {q1_d1, q0}, early =
  // {q0_d1, q1_d1}. grp_early takes first_q0 on the cycle of beat0_mark,
  // latches it in grp_early_r for the rest of the burst (every later word
  // lands the same way as the first), and a new burst's mark overrides it.
  // grp_early_r is what TOBS[14:13] report, one bit per lane. The selected
  // word is one clk0 flop behind the IDDR either way, so the controller's
  // single dq_cap stage and the beat0_mark -> rx_fifo_wr_en alignment are
  // unchanged.
  //
  // Upper half = first beat, matching the write side (ODDR D0 takes
  // dq_rawdata_o[i+8]).
  // ---------------------------------------------------------------------
  reg [8:0] q0_d1, q1_d1;
  always @(posedge clk_i or posedge clk_rst) begin
    if (clk_rst) begin
      q0_d1 <= 9'b0;
      q1_d1 <= 9'b0;
    end else begin
      q0_d1 <= q0;
      q1_d1 <= q1;
    end
  end

  // Grouping select: the observer's first_q0 on the cycle of beat0_mark,
  // then the latched copy. Latched only; a new burst's mark overrides it.
  wire first_q0;
  reg  grp_early_r;
  always @(posedge clk_i or posedge clk_rst) begin
    if (clk_rst)             grp_early_r <= 1'b0;
    else if (beat0_mark)     grp_early_r <= first_q0;
  end
  wire grp_early = beat0_mark ? first_q0 : grp_early_r;
  assign grp_early_o = grp_early_r;

  // Candidates, both presented one cycle after the IDDR pair of cycle N:
  //   late  : first = q1_d1 (= q1(N)),  second = q0   (= q0(N+1))
  //   early : first = q0_d1 (= q0(N)),  second = q1_d1 (= q1(N))
  wire [8:0] first_beat  = grp_early ? q0_d1 : q1_d1;
  wire [8:0] second_beat = grp_early ? q1_d1 : q0;

  genvar j;
  generate
    for (j = 0; j < 8; j = j + 1) begin : pack
      assign dq_rawdata_i[j]    = second_beat[j];
      assign dq_rawdata_i[j+8]  = first_beat[j];
    end
  endgenerate
  assign rwds_i[0] = second_beat[8];
  assign rwds_i[1] = first_beat[8];

  // ---------------------------------------------------------------------
  // RWDS observer. Taps the RWDS slice's captured pair to locate beat 0 and
  // to watch for strobe drift. Observation only -- it drives nothing.
  // ---------------------------------------------------------------------
  hb_rwds_obs #(.DRIFT_EN(RD_TRAINING_EN)) u_obs (
    .clk           (clk_i),
    .rst           (clk_rst),
    .rwds_q0       (q0[8]),
    .rwds_q1       (q1[8]),
    .latency_gate  (latency_gate),
    .data_cycles   (data_cycles),
    .beat0_mark    (beat0_mark),
    .first_q0      (first_q0),
    .rwds_pattern  (rwds_pattern),
    .rwds_err_cnt  (rwds_err_cnt),
    .drift         (drift),
    .drift_clr     (drift_clr)
  );
endmodule
