// -----------------------------------------------------------------------------
//   Copyright (c) 2025 by Lattice Semiconductor Corporation
//   ALL RIGHTS RESERVED
//   Subject to Lattice's Software License Agreement
// -----------------------------------------------------------------------------
// Read-delay tap controller, one per lane. Owns all nine delay lines in the
// lane (8 DQ + RWDS) and walks them to a requested tap position.
//
// Interface behaviour: firmware writes tap_target and a bit_sel mask, then
// pulses go. busy rises, the engine reloads the selected lines to their
// defaults and then emits the right number of MOVE pulses to reach the
// target; busy falls and done rises when every selected line is there.
// tap_current reports the position the engine believes the lines are at.
// at_limit is the internal cap: the requested target was past the family
// maximum, so the walk was clamped. It is not the delay cell's CFLAG. Lines
// not selected by bit_sel are left alone, which is what makes per-bit deskew
// possible.
//
// Everything runs on clk0. load_n is active-low at this boundary on both
// families; hb_idelay absorbs the Avant pin polarity difference.
//
// Each line has its own default (DEFAULT_TAPS, line k in bits [10k+9:10k]),
// the DEL_VALUE its delay cell reloads to. A line's walk starts from its
// default, so lines with different defaults cannot share one walk: the
// selected lines are taken in groups of equal default, lowest line first, one
// group after another. With every default equal that is one group.
//
// Nexus cannot walk a full logical delta with MOVE pulses. A coarse band is
// not a fine step, and the target is clamped to cap before the walk starts.
// The sequence, per group, is:
//   1. LOAD, which puts the fine cell at DEL_VALUE (the default, which must be
//      0..63 so it is a fine-line position, not a logical tap).
//   2. Drive coarse to target/64. That is a pin update, not a MOVE.
//   3. Pulse until the fine part reaches target % 64.
// Avant has no coarse cell, so step 3 walks the whole tap to the target. The
// walk stops on reaching the target rather than counting pulses, so a group
// owes no arithmetic on its default beyond which way to go.
// The defaults here and the DEL_VALUE strings in hyperbus_phy come from the
// same parameters, so they cannot disagree.
// -----------------------------------------------------------------------------

module hb_tap_ctl #(
  parameter ARCH = "LIFCL",
  parameter MOVE_CYCLES = 2,
  parameter [89:0] DEFAULT_TAPS = {9{10'd48}}
) (
  input  wire        clk,
  input  wire        rst,
  input  wire [9:0]  tap_target,
  input  wire        go,
  input  wire [8:0]  bit_sel,
  output wire        busy,
  output wire        done,
  output wire [9:0]  tap_current,
  output wire        at_limit,
  output wire [8:0]  load_n,
  output wire [8:0]  move,
  output wire [8:0]  direction,
  output wire [17:0] coarse
);
  // MOVE pulse width, in clk0 cycles, high and low (constraint C7 in
  // plan/IMPLEMENTATION_PLAN.md: 6 ns minimum).
  //   2 cycles >= 6 ns requires tCK >= 3 ns, i.e. f(clk0) <= 333 MHz.
  //   The interface ceiling is 250 MHz, where 2 cycles gives 8 ns.
  localparam integer MOVE_W = (MOVE_CYCLES < 1) ? 1 : MOVE_CYCLES;

  localparam S_BOOT   = 4'd0;
  localparam S_IDLE   = 4'd1;
  localparam S_LOAD   = 4'd2;
  localparam S_GAP    = 4'd3;
  localparam S_COARSE = 4'd4;
  localparam S_HI     = 4'd5;
  localparam S_LO     = 4'd6;
  localparam S_DONE   = 4'd7;
  localparam S_PICK   = 4'd8;

  // Elaboration guards. Simulation-only; stripped from synthesis.
  // synthesis translate_off
  integer g;
  initial
    for (g = 0; g < 9; g = g + 1) begin
      if (DEFAULT_TAPS[10*g +: 10] > 511)
        $error("hb_tap_ctl: line %0d default %0d is outside 0..511", g, DEFAULT_TAPS[10*g +: 10]);
      if (ARCH != "LAV-AT" && DEFAULT_TAPS[10*g +: 10] > 63)
        $error("hb_tap_ctl: Nexus DEL_VALUE is the fine line. Line %0d default %0d > 63 would not match its logical tap after LOAD.",
               g, DEFAULT_TAPS[10*g +: 10]);
    end
  // synthesis translate_on

  // state    : sequencer position
  // cyc      : dwell counter, times the MOVE high and low halves
  // dir_r    : latched direction for the group being walked
  // current  : where the engine thinks the lines it has walked are
  // pend     : selected lines not yet walked
  // grp      : the group being walked -- pending lines sharing one default
  // tgt_r    : latched target, clamped to the cap
  // def_r    : the group's default
  // coarse_r : Nexus coarse band per line, 2 bits each
  // boot     : first pass after reset does a LOAD only, to set a known state
  reg [3:0]  state;
  reg [3:0]  cyc;
  reg        dir_r;
  reg [9:0]  current;
  reg        busy_r;
  reg        done_r;
  reg        at_limit_r;
  reg [8:0]  pend;
  reg [8:0]  grp;
  reg [9:0]  tgt_r;
  reg [9:0]  def_r;
  reg        load_cmd;
  reg        move_cmd;
  reg [17:0] coarse_r;
  reg        boot;

  wire avant = (ARCH == "LAV-AT");

  // Fan the command out to the nine lines, masked by grp so only the group
  // being walked moves. direction is common -- a group walks one way.
  assign busy        = busy_r;
  assign done        = done_r;
  assign tap_current = current;
  assign at_limit    = at_limit_r;
  assign load_n      = ~(grp & {9{load_cmd}});
  assign move        = grp & {9{move_cmd}};
  assign direction   = {9{dir_r}};
  assign coarse      = coarse_r;

  // The next group: the lowest pending line, and every pending line whose
  // default equals its. Both lookups depend only on the line index and the
  // constant defaults.
  function [3:0] lowest;
    input [8:0] m;
    integer k;
    begin
      lowest = 4'd0;
      for (k = 8; k >= 0; k = k - 1)
        if (m[k]) lowest = k;
    end
  endfunction

  function [8:0] same_default;
    input [3:0] k;
    integer j;
    begin
      for (j = 0; j < 9; j = j + 1)
        same_default[j] = (DEFAULT_TAPS[10*j +: 10] == DEFAULT_TAPS[10*k +: 10]);
    end
  endfunction

  // With every default equal, the usual build, the next group is every
  // pending line at that one default. UNIFORM states it so that the priority
  // encoder and the 9-way mux go even where synthesis does not fold a
  // variable part-select of a parameter; left in, they sit in front of dir_r
  // and coarse_r on clk0.
  localparam UNIFORM = (DEFAULT_TAPS == {9{DEFAULT_TAPS[9:0]}});

  wire [3:0] nxt     = lowest(pend);
  wire [9:0] nxt_def = UNIFORM ? DEFAULT_TAPS[9:0] : DEFAULT_TAPS[10*nxt +: 10];
  wire [8:0] nxt_grp = UNIFORM ? pend : (pend & same_default(nxt));

  // Walk control. LOAD lands a line on its default, not on 0, so a group
  // walks from that default toward the target, down if the target is below
  // it, until the two match. Nexus compares only the fine part: the coarse
  // band is set by pin and only the fine remainder is walked. Avant has no
  // coarse cell, so it compares the whole tap. cap clamps a target past the
  // end of the line, so a walk never passes 0 or cap.
  wire [9:0] cap = avant ? 10'd511 : 10'd191;
  wire [9:0] tgt_use = (tap_target > cap) ? cap : tap_target;
  wire [1:0] tgt_band = tgt_r[7:6];

  // The target is compared with every line's default and the result picked
  // after, not the default picked and then compared: each compare is tgt_r
  // against a constant, and only a 1-bit select follows the encoder.
  wire [8:0] dir_pre;
  genvar i;
  generate
    for (i = 0; i < 9; i = i + 1) begin : g_dir_pre
      assign dir_pre[i] = avant ? (tgt_r < DEFAULT_TAPS[10*i +: 10])
                                : (tgt_r[5:0] < DEFAULT_TAPS[10*i +: 6]);
    end
  endgenerate

  wire       dir_cmd = UNIFORM ? dir_pre[0] : dir_pre[nxt];
  wire       at_tgt  = avant ? (current == tgt_r) : (current[5:0] == tgt_r[5:0]);

  // Rewrite the coarse band of just the selected lines, leaving others held.
  function [17:0] band_vec;
    input [1:0] band;
    input [8:0] mask;
    integer k;
    begin
      band_vec = coarse_r;
      for (k = 0; k < 9; k = k + 1)
        if (mask[k])
          band_vec[2*k +: 2] = band;
    end
  endfunction

  // Main sequencer.
  //   S_BOOT   one LOAD after reset, so every line starts at its default
  //   S_IDLE   wait for go; latch the clamped target and the selected lines
  //   S_PICK   take the next group of pending lines with one default, and
  //            its direction; S_DONE once none is left
  //   S_LOAD   assert LOAD to snap the group back to its default
  //   S_GAP    LOAD settling, then set the Nexus coarse band if needed
  //   S_COARSE coarse band applied by pin; no MOVE involved
  //   S_HI     MOVE high for MOVE_W cycles, then count the step
  //   S_LO     MOVE low for MOVE_W cycles; loop to S_HI until the group is
  //            at the target, then back to S_PICK for the next group
  //   S_DONE   drop busy, raise done, wait for go to be released
  always @(posedge clk or posedge rst) begin
    if (rst) begin
      state      <= S_BOOT;
      cyc        <= 4'd0;
      dir_r      <= 1'b0;
      current    <= DEFAULT_TAPS[9:0];
      busy_r     <= 1'b1;
      done_r     <= 1'b0;
      at_limit_r <= 1'b0;
      pend       <= 9'd0;
      grp        <= 9'h1FF;
      tgt_r      <= 10'd0;
      def_r      <= DEFAULT_TAPS[9:0];
      load_cmd   <= 1'b1;
      move_cmd   <= 1'b0;
      coarse_r   <= 18'd0;          // every default is band 0 (0..63) on Nexus
      boot       <= 1'b1;
    end else begin
      case (state)
        S_BOOT, S_LOAD: begin
          load_cmd <= 1'b1;
          move_cmd <= 1'b0;
          busy_r   <= 1'b1;
          if (cyc == MOVE_W - 1) begin
            cyc   <= 4'd0;
            state <= S_GAP;
            if (!boot)
              current <= def_r;
          end else
            cyc <= cyc + 4'd1;
        end
        S_GAP: begin
          load_cmd <= 1'b0;
          if (cyc == MOVE_W - 1) begin
            cyc <= 4'd0;
            if (boot)
              state <= S_DONE;
            else if (!avant) begin
              coarse_r <= band_vec(tgt_band, grp);
              current  <= {2'b0, tgt_band, def_r[5:0]};
              state    <= S_COARSE;
            end else if (!at_tgt)
              state <= S_HI;
            else
              state <= S_PICK;
          end else
            cyc <= cyc + 4'd1;
        end
        // Coarse is a pin change, not a pulse, so it needs no dwell here.
        S_COARSE: begin
          if (!at_tgt)
            state <= S_HI;
          else
            state <= S_PICK;
        end
        S_PICK: begin
          if (pend == 9'd0)
            state <= S_DONE;
          else begin
            grp      <= nxt_grp;
            pend     <= pend & ~nxt_grp;
            def_r    <= nxt_def;
            dir_r    <= dir_cmd;
            cyc      <= 4'd0;
            coarse_r <= band_vec(nxt_def[7:6], nxt_grp);
            state    <= S_LOAD;
          end
        end
        // MOVE high half. The target is already clamped, so this loop runs
        // to completion. The delay cell's CFLAG is not an input here.
        S_HI: begin
          move_cmd <= 1'b1;
          if (cyc == MOVE_W - 1) begin
            cyc     <= 4'd0;
            state   <= S_LO;
            current <= dir_r ? (current - 10'd1) : (current + 10'd1);
          end else
            cyc <= cyc + 4'd1;
        end
        // MOVE low half. One pulse is complete when this dwell expires, so
        // this is where the group is checked against the target.
        S_LO: begin
          move_cmd <= 1'b0;
          if (cyc == MOVE_W - 1) begin
            cyc   <= 4'd0;
            state <= at_tgt ? S_PICK : S_HI;
          end else
            cyc <= cyc + 4'd1;
        end
        // The boot LOAD is not a firmware request, so it must not raise done.
        S_DONE: begin
          load_cmd <= 1'b0;
          move_cmd <= 1'b0;
          busy_r   <= 1'b0;
          if (!boot)
            done_r <= 1'b1;
          boot  <= 1'b0;
          state <= S_IDLE;
        end
        default: begin
          load_cmd <= 1'b0;
          move_cmd <= 1'b0;
          busy_r   <= 1'b0;
          if (go) begin
            pend       <= bit_sel;
            tgt_r      <= tgt_use;
            cyc        <= 4'd0;
            done_r     <= 1'b0;
            at_limit_r <= (tap_target > cap);
            busy_r     <= 1'b1;
            boot       <= 1'b0;
            state      <= S_PICK;
          end
        end
      endcase
    end
  end
endmodule
