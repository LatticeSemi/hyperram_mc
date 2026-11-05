// -----------------------------------------------------------------------------
//   Copyright (c) 2025 by Lattice Semiconductor Corporation
//   ALL RIGHTS RESERVED
//   Subject to Lattice's Software License Agreement
// -----------------------------------------------------------------------------
// Family-neutral wrappers for the two DDR I/O registers, so the rest of the
// PHY can instantiate them without a generate block at every call site.
// Nexus and Avant have the same DDR registers under different names; these
// two modules are the only place that difference appears.
//
//   hb_oddr : parallel pair d0,d1 in -> one DDR output stream out
//   hb_iddr : one DDR input stream in -> parallel pair q0,q1 out
//
// ARCH is the NORMALISED string from hyperram_mc ("LIFCL" or "LAV-AT"),
// never the raw FAMILY string. Anything that is not "LAV-AT" builds Nexus.
// -----------------------------------------------------------------------------

// Output DDR register. d0 and d1 are captured together on the rising edge of
// sclk; d0 is then driven for the first half period and d1 for the second.
// Both data inputs are sampled by the SAME edge -- d1 is not a falling-edge
// input. This is what lets the CK ODDR trade a 90 deg clock for a 270 deg one
// by swapping d0/d1 (see hyperbus_phy).
module hb_oddr #(parameter ARCH = "LIFCL")
(
  input  wire d0,
  input  wire d1,
  input  wire sclk,
  input  wire rst,
  output wire q
);
  // Same ports and behaviour on both families; only the primitive name differs.
  generate
    if (ARCH == "LAV-AT")
      ODDRX1A u (.D0(d0), .D1(d1), .SCLK(sclk), .RST(rst), .Q(q));
    else
      ODDRX1  u (.D0(d0), .D1(d1), .SCLK(sclk), .RST(rst), .Q(q));
  endgenerate
endmodule

// Input DDR register. Samples d on both edges of sclk and presents the pair
// on the following rising edge: q0 is the bit captured by the rising edge,
// q1 the bit captured by the falling edge. GSR is disabled so the global set/
// reset does not disturb capture; rst is the only reset.
module hb_iddr #(parameter ARCH = "LIFCL")
(
  input  wire d,
  input  wire sclk,
  input  wire rst,
  output wire q0,
  output wire q1
);
  // Same ports and behaviour on both families; only the primitive name differs.
  generate
    if (ARCH == "LAV-AT")
      IDDRX1A #(.GSR("DISABLED")) u (.D(d), .SCLK(sclk), .RST(rst), .Q0(q0), .Q1(q1));
    else
      IDDRX1  #(.GSR("DISABLED")) u (.D(d), .SCLK(sclk), .RST(rst), .Q0(q0), .Q1(q1));
  endgenerate
endmodule
