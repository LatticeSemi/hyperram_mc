// -----------------------------------------------------------------------------
//   Copyright (c) 2025 by Lattice Semiconductor Corporation
//   ALL RIGHTS RESERVED
//   Subject to Lattice's Software License Agreement
// -----------------------------------------------------------------------------
// One pad's runtime-adjustable input delay line, used to centre the read
// sample point inside the returning data eye.
//
// Behaviour: z is a delayed copy of a. The delay starts at DEL_VALUE taps and
// is then walked at runtime -- each pulse on move shifts it one tap, later if
// direction is 0 and earlier if 1. Asserting load_n (active low HERE, see
// below) reloads the line back to DEL_VALUE. cflag goes high when the line
// has hit its end and further moves in that direction do nothing.
//
// TIMING: MOVE -> CFLAG measures 6.309 ns on LFMXO5-65T speed grade 7, which
// is longer than one 200 MHz period. The move engine does not sample cflag.
// It is a level for the host, and every path out of this pin is a false path.
//
// One delay cell exists per pad and it is spent on the INPUT direction, so
// there is no per-bit write deskew anywhere in this design.
//
// MOVABLE 0 PICKS A DIFFERENT PRIMITIVE. Everything above describes a line
// that is walked at runtime, which is only wanted when read training is on.
// With training off the engine drives move, direction and coarse to 0 for
// ever, so a movable cell is paid for and never moved. MOVABLE 0 instantiates
// the static counterpart instead -- DELAYB on Nexus, DELAYE on Avant -- which
// holds DEL_VALUE and has no control interface at all.
//
// The two are the same cell electrically. Radiant's FPGA Libraries Reference
// Guide gives DELAYA and DELAYB the same architecture list, the same DEL_VALUE
// with a 12.5 ps step, the same DEL_MODE values, and the same COARSE_DELAY of
// "0NS" / "0P8NS" / "1P6NS" -- which is exactly what DELAYA's COARSE[1:0]
// selects (00 none, 01 800 ps, 10 1600 ps). DELAYA adds COARSE_DELAY_MODE to
// choose between that parameter and the pins; DELAYB has no pins, so it has no
// such choice. DELAYD and DELAYE stand in the same relation.
//
// So a static build keeps the delay it asks for: COARSE_DELAY "0NS" matches
// the coarse = 0 the engine would have driven, and DEL_VALUE is unchanged.
//
// load_n is active-low at this boundary on both families. The Avant polarity
// inversion lives only on the DELAYD.LOAD pin (constraint C6 in
// plan/IMPLEMENTATION_PLAN.md: DELAYD.LOAD is active high).
// DEL_VALUE is a string because every one of these primitives declares it as
// a string. coarse is Nexus only; Avant ignores it.
// -----------------------------------------------------------------------------

module hb_idelay #(
  parameter ARCH      = "LIFCL",
  parameter DEL_VALUE = "0",
  // 1: the delay can be walked at runtime. 0: it is fixed at DEL_VALUE and the
  // control inputs are ignored. The ports do not change either way, so the PHY
  // wires this the same regardless.
  parameter MOVABLE   = 1
) (
  input  wire       a,
  output wire       z,
  input  wire       load_n,
  input  wire       move,
  input  wire       direction,
  input  wire [1:0] coarse,
  output wire       cflag
);
  generate
    // ---- static: no control interface, delay fixed at DEL_VALUE -------------
    if (MOVABLE == 0) begin : g_static
      // cflag is an end-of-range flag for a line that cannot move, so there is
      // nothing for it to report. hyperbus_phy already ties tap_cflag low on
      // this path; this keeps the port driven rather than floating.
      assign cflag = 1'b0;
      if (ARCH == "LAV-AT") begin : g_avant_s
        DELAYE #(
          .DEL_MODE ("USER_DEFINED"),
          .DEL_VALUE(DEL_VALUE)
        ) u (.A(a), .Z(z));
      end else begin : g_nexus_s
        DELAYB #(
          .DEL_MODE    ("USER_DEFINED"),
          .DEL_VALUE   (DEL_VALUE),
          .COARSE_DELAY("0NS")
        ) u (.A(a), .Z(z));
      end
    end
    // Avant. DEL_SOURCE selects the DEL_VALUE parameter rather than a DDRDLL
    // code, so the CODE* pins are unused and tied off. LOAD is ACTIVE HIGH on
    // this primitive, hence the inversion of the module's active-low load_n.
    else if (ARCH == "LAV-AT") begin : g_avant
      DELAYD #(
        .DEL_MODE  ("USER_DEFINED"),
        .DEL_VALUE (DEL_VALUE),
        .DEL_SOURCE("DEL_VALUE")
      ) u (
        .A(a),
        .LOAD(~load_n),
        .MOVE(move),
        .DIRECTION(direction),
        .CODE8(1'b0), .CODE7(1'b0), .CODE6(1'b0), .CODE5(1'b0),
        .CODE4(1'b0), .CODE3(1'b0), .CODE2(1'b0), .CODE1(1'b0), .CODE0(1'b0),
        .Z(z),
        .CFLAG(cflag)
      );
    // Nexus. COARSE_DELAY_MODE DYNAMIC exposes the two coarse bits so the tap
    // controller can reach the full range; the fine line alone is too short.
    // Edge monitoring is off -- this delays data, it does not track an edge.
    end else begin : g_nexus
      DELAYA #(
        .DEL_MODE         ("USER_DEFINED"),
        .DEL_VALUE        (DEL_VALUE),
        .COARSE_DELAY_MODE("DYNAMIC"),
        .COARSE_DELAY     ("0NS"),
        .EDGE_MONITOR     ("DISABLED"),
        .WAIT_FOR_EDGE    ("DISABLED")
      ) u (
        .A(a),
        .LOAD_N(load_n),
        .MOVE(move),
        .DIRECTION(direction),
        .COARSE0(coarse[0]),
        .COARSE1(coarse[1]),
        .RANKSELECT(1'b0),
        .RANKENABLE(1'b0),
        .RANK0UPDATE(1'b0),
        .RANK1UPDATE(1'b0),
        .Z(z),
        .EDETERR(),
        .CFLAG(cflag)
      );
    end
  endgenerate
endmodule
