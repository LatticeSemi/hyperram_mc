// -----------------------------------------------------------------------------
//   Copyright (c) 2025 by Lattice Semiconductor Corporation
//   ALL RIGHTS RESERVED
//   Subject to Lattice's Software License Agreement
// -----------------------------------------------------------------------------
// Per-lane RWDS observer. Watches the read strobe and does two jobs:
//
//   1. FINDS BEAT 0. The memory's read latency is not a fixed cycle count --
//      tCKD spans 1..5 ns -- so the controller cannot know by counting when
//      the first data beat lands. This module reports the first RWDS
//      transition after latency_gate rises as beat0_mark, one cycle wide, and
//      the controller starts filling the RX FIFO from it.
//   2. FLAGS DRIFT. A healthy read strobe alternates on every DDR edge. Any
//      departure increments rwds_err_cnt and latches drift, which firmware
//      reads as "the trained tap no longer fits, retrain".
//   3. REPORTS THE WORD GROUPING. first_q0 says which IDDR sample the first
//      strobe edge landed in, and hyperbus_phy pairs the beats from it (see
//      "Read beat packing" there).
//
// It is observation only -- it never drives a pad and never gates data.
//
// DRIFT, WHAT IT IS FOR. Read training (README section 12) sets each line's
// delay tap so that the IDDR sample lands in the middle of a beat, for the
// conditions at training time. The memory's tCKD and the FPGA's delay cells
// both move with temperature and voltage, so the sample can creep toward a
// beat edge over hours, and nothing in the data path would notice before a
// bit flips. This monitor is the IP's self-diagnosis: it notices first and
// tells firmware to retrain. It changes no data.
//
// HOW IT JUDGES. RWDS is the reference because it travels with DQ and has a
// known shape during a read: high for beat A, low for beat B, so the IDDR
// pair {q1, q0} of every data cycle should read {1,0} (A in one snapshot,
// B in the other), and every cycle should repeat the previous one. A cycle
// that does not fit means a snapshot landed on an RWDS edge, and since the
// DQ lines are trained to the same instant, their snapshots are at the edge
// of their beats too. Each such cycle counts in rwds_err_cnt (saturating);
// the first sets the sticky drift flag, which drives intr_o. Firmware clears
// it with a write of 1 to TOBS.DRIFT after retraining.
//
// WHAT WAS WRONG, AND THE FIX (2026-10-19). The scoring used to run for as
// long as latency_gate was high. The gate is the controller's coarse window
// and closes a few clk0 cycles after CS# rises, later than the last beat;
// after the last beat the memory holds RWDS at its final level until it
// releases the bus, so those trailing cycles read {0,0} and were counted as
// errors: every clean read on real hardware raised drift. (The zero-delay
// simulation model releases RWDS the moment CS# rises, so the held level
// never appeared in simulation.) The controller now supplies data_cycles,
// the number of clk0 cycles the read's data occupies (its word count,
// doubled on an x8 lane), and the `left` counter below scores exactly that
// many cycles after beat 0 and no more. The gate still decides when the
// search for beat 0 may begin; the count decides how many cycles after it
// are judged.
//
// LIMITS. It observes only while reads happen, so a system that idles for a
// long time learns of drift on its first read back; and it judges each
// lane's RWDS line, which stands in for that lane's DQ lines because they
// share the path and training keeps them aligned.
//
// rwds_q0 is the rising-edge IDDR sample, rwds_q1 the falling-edge sample.
//
// latency_gate blocks the refresh toggles RWDS emits during the command. The
// first change after the gate rises is beat 0 (one-cycle beat0_mark).
//
// A read strobe toggles every DDR edge. q0 is the first edge and q1 the next,
// so a correct strobe has q1 == ~q0, and the next cycle's q0 == ~this q1.
// That makes the 2-bit sample repeat from cycle to cycle. Counting a mismatch
// against a cycle-to-cycle invert would flag every good read.
//
// drift sets on the cycle the counter leaves zero and stays set until
// drift_clr. The clear also zeros the counter: otherwise the flag would set
// again on the following clock and a write-1 could never be read back as 0.
//
// DRIFT_EN = 0 (no read training) keeps only beat-0 detection: pattern,
// count and drift read 0, and their logic has no load and is left out.
// -----------------------------------------------------------------------------

module hb_rwds_obs #(
  parameter DRIFT_EN = 1
) (
  input  wire       clk,
  input  wire       rst,
  input  wire       rwds_q0,
  input  wire       rwds_q1,
  input  wire       latency_gate,
  // clk0 cycles of data in this burst (from the controller), the cycles on
  // which the strobe is expected to alternate. Sampled when beat 0 is found.
  input  wire [10:0] data_cycles,
  output reg        beat0_mark,
  // Valid with beat0_mark: 1 if the first strobe edge landed in the rising-edge
  // sample (q0), 0 if in the falling-edge sample (q1). hyperbus_phy groups the
  // data samples into words accordingly, so the grouping follows the round trip
  // instead of assuming it (see "Read beat packing" there).
  output reg        first_q0,
  output wire [3:0] rwds_pattern,
  output wire [7:0] rwds_err_cnt,
  output wire       drift,
  input  wire       drift_clr
);
  reg [3:0] pattern_r;
  reg [7:0] err_cnt_r;
  reg       drift_r;
  assign rwds_pattern = (DRIFT_EN != 0) ? pattern_r : 4'd0;
  assign rwds_err_cnt = (DRIFT_EN != 0) ? err_cnt_r : 8'd0;
  assign drift        = (DRIFT_EN != 0) ? drift_r   : 1'b0;
  // prev holds last cycle's edge pair, seen marks that beat 0 has been found,
  // gate_d delays the gate so its rising edge can be detected.
  reg [1:0] prev;
  reg       seen;
  reg       gate_d;
  wire [1:0] sample = {rwds_q1, rwds_q0};
  wire       gate_rise = latency_gate & ~gate_d;
  // Data cycles still to score after the beat-0 sample. The strobe is only
  // required to alternate while data is being returned; after the burst's
  // last beat the device holds RWDS at its final level until it releases the
  // bus (tDSZ after CS# rises), and a gate that scored those held samples
  // would flag clean reads as drift on real devices, where the hold is real
  // (the zero-delay model releases at once, which is why the gate alone used
  // to look sufficient). Loaded with the burst length when beat 0 is found,
  // counted down per scored cycle.
  reg [10:0] left;
  wire       scoring = seen && (left != 11'd0);
  // Previous edge is prev[1] once a beat has been accepted. This edge must be
  // its inverse, and the second edge of the pair must invert again.
  wire       mismatch = scoring && latency_gate
                      && ((rwds_q0 != ~prev[1]) || (rwds_q1 != ~rwds_q0));

  always @(posedge clk or posedge rst) begin
    if (rst) begin
      beat0_mark   <= 1'b0;
      first_q0     <= 1'b0;
      pattern_r    <= 4'd0;
      err_cnt_r    <= 8'd0;
      drift_r      <= 1'b0;
      prev         <= 2'd0;
      seen         <= 1'b0;
      gate_d       <= 1'b0;
      left         <= 11'd0;
    end else begin
      beat0_mark <= 1'b0;   // one-cycle pulse, so default it low every cycle
      gate_d     <= latency_gate;

      // Beat tracking. Three states: gate low (idle, just track the line);
      // gate high but beat 0 not yet found (watch for the first change);
      // beat 0 found (shift every sample into the pattern history).
      if (!latency_gate) begin
        seen <= 1'b0;
        left <= 11'd0;
        prev <= sample;
      end else if (!seen) begin
        if (sample != prev) begin
          seen         <= 1'b1;
          beat0_mark   <= 1'b1;
          first_q0     <= (sample[0] != prev[0]);
          pattern_r    <= {pattern_r[1:0], sample};
          left         <= data_cycles - 11'd1;   // this sample is data cycle 1
        end
        prev <= sample;
      end else begin
        if (left != 11'd0)
          left <= left - 11'd1;
        pattern_r <= {pattern_r[1:0], sample};
        prev      <= sample;
      end

      // Drift accounting. drift_clr wins over everything and must also zero
      // the counter, or a nonzero count would immediately re-set drift and
      // the RW1C bit could never read back as 0. A new burst (gate_rise)
      // restarts the count. Otherwise saturate at 0xFF rather than wrap.
      if (drift_clr) begin
        drift_r   <= 1'b0;
        err_cnt_r <= 8'd0;
      end else if (gate_rise) begin
        err_cnt_r <= 8'd0;
      end else if (mismatch && (err_cnt_r != 8'hFF)) begin
        err_cnt_r <= err_cnt_r + 8'd1;
        if (err_cnt_r == 8'd0)
          drift_r <= 1'b1;
      end
    end
  end
endmodule
