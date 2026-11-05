// -----------------------------------------------------------------------------
//   Copyright (c) 2025 by Lattice Semiconductor Corporation
//   ALL RIGHTS RESERVED
//   Subject to Lattice's Software License Agreement
// -----------------------------------------------------------------------------
// hb_pll -- the HyperBus clock source, computed rather than regenerated.
//
// GENERATED FILE. Produced by scripts/gen_hb_pll.py from the two Radiant
// cores in eval/. Do not hand-edit: re-run the script instead, which is also
// what to do if either core is ever regenerated.
//
// WHAT IT DOES. Takes a reference frequency, a system clock and a HyperBus
// clock as parameters, works out the PLL divider and phase settings for them,
// and instantiates the right primitive for the family: PLL on Nexus, PLLC on
// Avant. The two architectures share no PLL primitive and their parameter
// schemes are unrelated, so this is a choice between whole cores rather than a
// remapping of one.
//
// WHY COMPUTED. Radiant bakes the settings in as literals, so every frequency
// otherwise means regenerating a core. The arithmetic below was derived from
// the generators themselves and checked against them: 7 Nexus frequencies and
// 19 Avant ones, with every divider and phase value matching what Radiant
// produced, and every frequency Radiant refuses predicted as unreachable.
//
// THE MODEL. Both families pick the VCO the same way -- the highest multiple
// of lcm(reference, outputs) that lands inside the family's VCO band:
//
//     Nexus   800 .. 1600 MHz   (lifcl/pll plugin.py PARAM_RANGE FVCO)
//     Avant   700 .. 4000 MHz   (avant/pll_avant plugin.py PARAM_RANGE FVCO)
//
// A J+ PART DOES NOT CHANGE THAT BAND. There is no FVCO_JP anywhere in the
// Lattice plugins -- softip-ddr3_mc's PARAM_RANGE carries one FVCO, 800..1600,
// used for J+ and non-J+ alike. What a J+ part narrows is the PHASE-DETECTOR
// frequency: FPFD_JP is 10..160 MHz against FPFD_I's 18..500. The input divider
// here is fixed at 1, so the phase-detector frequency is the reference itself,
// and the Nexus branch checks it against whichever range IS_JP_DEVICE selects.
// At this design's 125 MHz reference both ranges are satisfied comfortably, so
// the dividers computed below are correct on J+ silicon unchanged.
//
// "Highest in band" is the JITTER optimisation target, which is the default
// and what both cores here were generated with. The POWER target picks the
// LOWEST in band instead; if that is ever wanted, this file is wrong and the
// selection has to change with it.
//
// REACHABILITY. Not every frequency can be made from a given reference with
// integer dividers. From 125 MHz, Nexus reaches only multiples of 25, and
// neither family reaches 133 or 166 -- lcm(125,133) is 16625, which no
// multiple of brings inside either band. An unreachable request is an
// elaboration error here, never a silently wrong clock.
// =============================================================================

`timescale 1ns/1ps

// =============================================================================
// hb_pll_nexus -- PLL (LIFCL, LFD2NX, LFCPNX, LFMXO5, UT24C ...)
// =============================================================================
// CLKOP is the feedback source (FBK_MODE "INTCLKOP"), which PINS it to the
// reference frequency. The system clock is therefore not free on this family:
// SYS_MHZ must equal REF_MHZ, and the guard below refuses anything else rather
// than letting the design run at a frequency its parameters deny.
module hb_pll_nexus #(
    parameter integer REF_MHZ = 125,
    parameter integer SYS_MHZ = 125,
    parameter integer HB_MHZ  = 200
) (
    input  wire clki_i,
    input  wire rstn_i,
    output wire clkop_o,
    output wire clkos_o,
    output wire clkos2_o,
    output wire lock_o
);

  // Verilog-2001 throughout: plain functions, not `automatic` ones, and
  // bounded for-loops, not while-loops. These files carry a .v extension and a
  // synthesis flow is entitled to read them as Verilog-2001, where `automatic`
  // does not exist. The shape mirrors Lattice's own int_to_str in the Avant
  // core -- a for-loop in a constant function whose result feeds a primitive
  // parameter -- so nothing here is an idiom their flow has not already run.

  // Greatest common divisor, for the lcm below. Euclid converges in a handful
  // of steps at these magnitudes; the bound only makes the loop static.
  function integer hb_gcd;
    input integer a;
    input integer b;
    integer x, y, t, i;
    begin
      x = a; y = b;
      for (i = 0; i < 64; i = i + 1)
        if (y != 0) begin t = y; y = x % y; x = t; end
      hb_gcd = x;
    end
  endfunction

  // The highest multiple of lcm(a,b,c) inside [lo,hi]; 0 when there is none,
  // which is what makes an unreachable frequency detectable rather than
  // silently approximated.
  //
  // Computed, not searched. An earlier version swept k from 1 to hi and kept
  // the best hit; Synplify rejected it with CS162 "Loop iteration limit 2000
  // exceeded", because Avant's band tops out at 4000 and the loop was bounded
  // by hi. Nexus, bounded at 1600, slipped under the limit and synthesised --
  // so the fault only appeared on one family.
  //
  // The sweep was never needed: the largest multiple of l at or below hi is
  // (hi/l)*l under integer division. If that falls below lo then no multiple
  // is in band at all, since every other one is smaller. That is the same
  // answer in O(1), with no tool-specific loop_limit pragma to carry.
  function integer hb_fvco;
    input integer a;
    input integer b;
    input integer c;
    input integer lo;
    input integer hi;
    integer l, best;
    begin
      l = (a / hb_gcd(a, b)) * b;
      l = (l / hb_gcd(l, c)) * c;
      if (l <= 0) begin
        best = 0;                      // defensive: a zero frequency reached us
      end else begin
        best = (hi / l) * l;           // highest multiple of l at or below hi
        if (best < lo) best = 0;       // none in band
      end
      hb_fvco = best;
    end
  endfunction

  // One decimal digit as its character. An explicit case, as Lattice's own
  // int_to_str does it, rather than arithmetic on a character literal --
  // "0" + d relies on the literal's width and is the kind of thing a
  // synthesis front end is entitled to treat differently from a simulator.
  function [7:0] hb_digit;
    input integer d;
    begin
      case (d)
        0: hb_digit = "0";
        1: hb_digit = "1";
        2: hb_digit = "2";
        3: hb_digit = "3";
        4: hb_digit = "4";
        5: hb_digit = "5";
        6: hb_digit = "6";
        7: hb_digit = "7";
        8: hb_digit = "8";
        9: hb_digit = "9";
        default: hb_digit = "0";
      endcase
    end
  endfunction

  // Decimal text of a value, for the string-typed divider and phase fields.
  // DELC reaches 51 at 50 MHz, so two digits are not enough headroom; this
  // covers three. The Nexus core's own int_to_7b_str emits BINARY and cannot
  // be reused for these.
  function [8*3-1:0] hb_str;
    input integer v;
    integer h, t, o;
    begin
      h = (v / 100) % 10;
      t = (v / 10)  % 10;
      o =  v        % 10;
      if (v >= 100)     hb_str = {hb_digit(h), hb_digit(t), hb_digit(o)};
      else if (v >= 10) hb_str = {hb_digit(t), hb_digit(o)};
      else              hb_str = hb_digit(o);
    end
  endfunction

  localparam integer FVCO_MIN = 800;
  localparam integer FVCO_MAX = 1600;

  localparam integer FVCO_I = hb_fvco(REF_MHZ, HB_MHZ, HB_MHZ, FVCO_MIN, FVCO_MAX);
  localparam integer N_I    = (FVCO_I == 0) ? 1 : FVCO_I / REF_MHZ;  // feedback
  localparam integer M_I    = (FVCO_I == 0) ? 1 : FVCO_I / HB_MHZ;   // output

  localparam integer DELA_I = N_I - 1;
  localparam integer DELB_I = M_I - 1;
  localparam integer DELC_I = DELB_I + ((3 * M_I) / 4);
  localparam integer PHIC_I = 2 * ((3 * M_I) % 4);

  // PLLD takes FCLKI and FVCO as strings ("125.0", "1000.0") where PLL and
  // PLLA take reals. Both pairs are passed; the core uses whichever its branch
  // needs, so a non-J+ build simply ignores these two.
  localparam S_FVCO_F = {hb_str(FVCO_I),  ".0"};
  localparam S_CLKI_F = {hb_str(REF_MHZ), ".0"};

  localparam S_DELA = hb_str(DELA_I);
  localparam S_DELB = hb_str(DELB_I);
  localparam S_DELC = hb_str(DELC_I);
  localparam S_PHIC = hb_str(PHIC_I);

  localparam real REF_R  = REF_MHZ * 1.0;
  localparam real SYS_R  = SYS_MHZ * 1.0;
  localparam real HB_R   = HB_MHZ  * 1.0;
  localparam real FVCO_R = FVCO_I  * 1.0;

  // Phase-detector frequency. CLKI_DIVIDER_ACTUAL_STR is "1" below, so FPFD
  // IS the reference -- there is no input divider to work through.
  //
  // THIS, AND NOT THE VCO BAND, IS WHAT A J+ PART NARROWS. softip-ddr3_mc's
  // plugin.py PARAM_RANGE gives:
  //     FPFD_I    18 ..  500 MHz   integer mode, non-J+
  //     FPFD_JP   10 ..  160 MHz   J+ devices only
  //     FVCO     800 .. 1600 MHz   the SAME for both; there is no FVCO_JP
  // so the VCO search above is correct on a J+ part unchanged, and the only
  // thing that moves is which references are legal. At the 125 MHz this design
  // runs from, both ranges are satisfied with room either side.
`ifdef IS_JP_DEVICE
  localparam integer FPFD_MIN = 10;
  localparam integer FPFD_MAX = 160;
`else
  localparam integer FPFD_MIN = 18;
  localparam integer FPFD_MAX = 500;
`endif

  // synthesis translate_off
  initial begin
    if (FVCO_I == 0)
      $error("hb_pll_nexus: %0d MHz cannot be made from a %0d MHz reference -- no multiple of their lcm lands in the %0d..%0d MHz VCO band. Nexus reaches only multiples of 25 from 125 MHz.",
             HB_MHZ, REF_MHZ, FVCO_MIN, FVCO_MAX);
    if (REF_MHZ < FPFD_MIN || REF_MHZ > FPFD_MAX)
      $error("hb_pll_nexus: a %0d MHz reference is outside this device's %0d..%0d MHz phase-detector range. The input divider is 1, so the reference IS the phase-detector frequency. A J+ part (IS_JP_DEVICE) allows 10..160; every other Nexus part allows 18..500.",
             REF_MHZ, FPFD_MIN, FPFD_MAX);
    if (SYS_MHZ != REF_MHZ)
      $error("hb_pll_nexus: SYS_MHZ is %0d but the feedback mode INTCLKOP pins CLKOP to the reference, so it must be %0d.",
             SYS_MHZ, REF_MHZ);
  end
  // synthesis translate_on

  pll_core_200m_ipgen_lscc_pll #(
      .INTFBKDEL_SEL("DISABLED"),
      .PMU_WAITFORLOCK("ENABLED"),
      .REF_OSC_CTRL("1P0"),
      .REF_COUNTS("0001"),
      .EN_REFCLK_MON(0),
      .FVCO(FVCO_R),   // computed
      .CLKI_FREQ(REF_R),   // computed
      .CLKI_DIVIDER_ACTUAL_STR("1"),
      .FRAC_N_EN(0),
      .FBK_MODE("INTCLKOP"),
      .FBCLK_DIVIDER_ACTUAL_STR("1"),
      .SSC_N_CODE_STR("0b000000001"),
      .SSC_F_CODE_STR("0b000000000000000"),
      .SS_EN(0),
      .SSC_PROFILE("DOWN"),
      .SSC_TBASE_STR("0b000000000000"),
      .SSC_STEP_IN_STR("0b0000000"),
      .SSC_REG_WEIGHTING_SEL_STR("0b000"),
      .CLKOP_BYPASS(0),
      .ENCLKOP_EN(0),
      .CLKOP_FREQ_ACTUAL(SYS_R),   // computed
      .CLKOP_PHASE_ACTUAL(0.0),
      .DIVOP_ACTUAL_STR(S_DELA),   // computed
      .DELA(S_DELA),   // computed
      .PHIA("0"),
      .TRIM_EN_P(0),
      .CLKOP_TRIM_MODE("Falling"),
      .CLKOP_TRIM("0b0000"),
      .CLKOS_EN(1),
      .CLKOS_BYPASS(0),
      .ENCLKOS_EN(0),
      .CLKOS_FREQ_ACTUAL(HB_R),   // computed
      .CLKOS_PHASE_ACTUAL(0.0),
      .DIVOS_ACTUAL_STR(S_DELB),   // computed
      .DELB(S_DELB),   // computed
      .PHIB("0"),
      .TRIM_EN_S(0),
      .CLKOS_TRIM_MODE("Falling"),
      .CLKOS_TRIM("0b0000"),
      .CLKOS2_EN(1),
      .CLKOS2_BYPASS(0),
      .ENCLKOS2_EN(0),
      .CLKOS2_FREQ_ACTUAL(HB_R),   // computed
      .CLKOS2_PHASE_ACTUAL(270.0),
      .DIVOS2_ACTUAL_STR(S_DELB),   // computed
      .DELC(S_DELC),   // computed
      .PHIC(S_PHIC),   // computed
      .CLKOS3_EN(0),
      .CLKOS3_BYPASS(0),
      .ENCLKOS3_EN(0),
      .CLKOS3_FREQ_ACTUAL(100.0),
      .CLKOS3_PHASE_ACTUAL(0.0),
      .DIVOS3_ACTUAL_STR("7"),
      .DELD("7"),
      .PHID("0"),
      .CLKOS4_EN(0),
      .CLKOS4_BYPASS(0),
      .ENCLKOS4_EN(0),
      .CLKOS4_FREQ_ACTUAL(100.0),
      .CLKOS4_PHASE_ACTUAL(0.0),
      .DIVOS4_ACTUAL_STR("7"),
      .DELE("7"),
      .PHIE("0"),
      .CLKOS5_EN(0),
      .CLKOS5_BYPASS(0),
      .ENCLKOS5_EN(0),
      .CLKOS5_FREQ_ACTUAL(100.0),
      .CLKOS5_PHASE_ACTUAL(0.0),
      .DIVOS5_ACTUAL_STR("7"),
      .DELF("7"),
      .PHIF("0"),
      .PLL_REFCLK_FROM_PIN(0),
      .IO_TYPE("LVDS"),
      .DYN_PORTS_EN(0),
      .PLL_RST(1),
      .LOCK_EN(1),
      .PLL_LOCK_STICKY(0),
      .LMMI_EN(0),
      .APB_EN(0),
      .APB_SOFT_REG_EN(0),
      .LEGACY_EN(0),
      .POWERDOWN_EN(0),
      .IPI_CMP("0b0001"),
      .CSET("8P"),
      .CRIPPLE("1P"),
      .IPP_CTRL("0b0100"),
      .IPP_SEL("0b0111"),
      .BW_CTL_BIAS("0b0101"),
      .V2I_PP_RES("9K"),
      .KP_VCO("0b00011"),
      .V2I_KVCO_SEL("60"),
      .V2I_1V_EN("ENABLED"),
      .FVCO_STR(S_FVCO_F),   // computed
      .CLKI_FREQ_STR(S_CLKI_F)   // computed
  ) lscc_pll_inst (
      .clki_i(clki_i),
      .usr_fbclk_i(1'b0),
      .rstn_i(rstn_i),
      .legacy_i(1'b1),
      .pllpd_en_n_i(1'b1),
      .refdetreset(1'b0),
      .phasedir_i(1'b0),
      .phasestep_i(1'b0),
      .phaseloadreg_i(1'b0),
      .phasesel_i(3'b000),
      .enclkop_i(1'b1),
      .enclkos_i(1'b1),
      .enclkos2_i(1'b1),
      .enclkos3_i(1'b1),
      .enclkos4_i(1'b1),
      .enclkos5_i(1'b1),
      .clkop_o(clkop_o),
      .clkos_o(clkos_o),
      .clkos2_o(clkos2_o),
      .clkos3_o(),
      .clkos4_o(),
      .clkos5_o(),
      .lock_o(lock_o),
      .refdetlos(),
      .lmmi_clk_i(1'b0),
      .lmmi_resetn_i(1'b1),
      .lmmi_request_i(1'b0),
      .lmmi_wr_rdn_i(1'b0),
      .lmmi_offset_i(7'b0000000),
      .lmmi_wdata_i(8'b00000000),
      .lmmi_rdata_o(),
      .lmmi_rdata_valid_o(),
      .lmmi_ready_o(),
      .apb_pclk_i(1'b0),
      .apb_preset_n_i(1'b1),
      .apb_penable_i(1'b0),
      .apb_psel_i(1'b0),
      .apb_pwrite_i(1'b0),
      .apb_paddr_i(32'b00000000000000000000000000000000),
      .apb_pwdata_i(32'b00000000000000000000000000000000),
      .apb_pready_o(),
      .apb_pslverr_o(),
      .apb_prdata_o()
  );

endmodule

// =============================================================================
// hb_pll_avant -- PLLC (LAV-AT, LATG1, LN2-CT, LN2-MH, kr6a00)
// =============================================================================
// Feedback here is a separate integer divider, so CLKOP is NOT pinned to the
// reference the way it is on Nexus: the system clock is any FVCO/integer. The
// VCO still has to divide exactly into every output, which is why SYS_MHZ
// joins the lcm below rather than being free of it.
//
// PLL_BWADJ is the one setting with no counterpart on Nexus. The generator
// computes NB = ceil(Fbw_adj^2 * NF / 2), and with spread spectrum disabled
// Fbw_adj is forced to 1/sqrt(2), so Fbw_adj^2 is exactly 0.5 and NB reduces
// to ceil(NF/4). That is why this file must never be used with SSC enabled:
// Fbw_adj then becomes user-settable and the rule changes.
module hb_pll_avant #(
    parameter integer REF_MHZ = 125,
    parameter integer SYS_MHZ = 125,
    parameter integer HB_MHZ  = 200
) (
    input  wire clki_i,
    input  wire rstn_i,
    output wire clkop_o,
    output wire clkos_o,
    output wire clkos2_o,
    output wire lock_o
);

  // Verilog-2001 throughout: plain functions, not `automatic` ones, and
  // bounded for-loops, not while-loops. These files carry a .v extension and a
  // synthesis flow is entitled to read them as Verilog-2001, where `automatic`
  // does not exist. The shape mirrors Lattice's own int_to_str in the Avant
  // core -- a for-loop in a constant function whose result feeds a primitive
  // parameter -- so nothing here is an idiom their flow has not already run.

  // Greatest common divisor, for the lcm below. Euclid converges in a handful
  // of steps at these magnitudes; the bound only makes the loop static.
  function integer hb_gcd;
    input integer a;
    input integer b;
    integer x, y, t, i;
    begin
      x = a; y = b;
      for (i = 0; i < 64; i = i + 1)
        if (y != 0) begin t = y; y = x % y; x = t; end
      hb_gcd = x;
    end
  endfunction

  // The highest multiple of lcm(a,b,c) inside [lo,hi]; 0 when there is none,
  // which is what makes an unreachable frequency detectable rather than
  // silently approximated.
  //
  // Computed, not searched. An earlier version swept k from 1 to hi and kept
  // the best hit; Synplify rejected it with CS162 "Loop iteration limit 2000
  // exceeded", because Avant's band tops out at 4000 and the loop was bounded
  // by hi. Nexus, bounded at 1600, slipped under the limit and synthesised --
  // so the fault only appeared on one family.
  //
  // The sweep was never needed: the largest multiple of l at or below hi is
  // (hi/l)*l under integer division. If that falls below lo then no multiple
  // is in band at all, since every other one is smaller. That is the same
  // answer in O(1), with no tool-specific loop_limit pragma to carry.
  function integer hb_fvco;
    input integer a;
    input integer b;
    input integer c;
    input integer lo;
    input integer hi;
    integer l, best;
    begin
      l = (a / hb_gcd(a, b)) * b;
      l = (l / hb_gcd(l, c)) * c;
      if (l <= 0) begin
        best = 0;                      // defensive: a zero frequency reached us
      end else begin
        best = (hi / l) * l;           // highest multiple of l at or below hi
        if (best < lo) best = 0;       // none in band
      end
      hb_fvco = best;
    end
  endfunction

  localparam integer FVCO_MIN = 700;
  localparam integer FVCO_MAX = 4000;

  localparam integer FVCO_I = hb_fvco(REF_MHZ, SYS_MHZ, HB_MHZ, FVCO_MIN, FVCO_MAX);
  localparam integer NF_I   = (FVCO_I == 0) ? 1 : FVCO_I / REF_MHZ;

  localparam integer CLK0_DEL_I = (FVCO_I == 0) ? 1 : FVCO_I / SYS_MHZ;
  localparam integer CLK1_DEL_I = (FVCO_I == 0) ? 1 : FVCO_I / HB_MHZ;
  localparam integer CLK2_DEL_I = CLK1_DEL_I + ((3 * CLK1_DEL_I) / 4);
  localparam integer CLK2_PHI_I = 2 * ((3 * CLK1_DEL_I) % 4) + 1;

  // NB = ceil(NF/4), expressed without a ceiling operator.
  localparam integer NB_I = (NF_I + 3) / 4;

  localparam [25:0] CLKF_V = NF_I * 16384;
  localparam [11:0] BWADJ_V = NB_I - 1;
  localparam [10:0] OD0_V = CLK0_DEL_I - 1;
  localparam [10:0] OD1_V = CLK1_DEL_I - 1;
  localparam [10:0] OD2_V = CLK1_DEL_I - 1;   // shares the 0 deg divider

  localparam real REF_R  = REF_MHZ * 1.0;
  localparam real FVCO_R = FVCO_I  * 1.0;

  // synthesis translate_off
  initial begin
    if (FVCO_I == 0)
      $error("hb_pll_avant: %0d MHz system / %0d MHz HyperBus cannot be made from a %0d MHz reference -- no multiple of their lcm lands in the %0d..%0d MHz VCO band.",
             SYS_MHZ, HB_MHZ, REF_MHZ, FVCO_MIN, FVCO_MAX);
  end
  // synthesis translate_on

  pll_core_200m_avant_ipgen_lscc_pll #(
      .DEVICE_NAME("LAV-AT-G30"),
      .VCO_FREQ(FVCO_R),   // computed
      .REFCLK_FREQ(REF_R),   // computed
      .REFCLK_SEL(0),
      .FBKSEL_CLKOUT(0),
      .EXT_FBK_DELAY(3),
      .EN_USR_FBKCLK(0),
      .EN_EXT_CLKDIV(1),
      .EN_SYNC_CLK0(0),
      .WAIT_FOR_LOCK(0),
      .EN_FAST_LOCK(0),
      .EN_LOCK_DETECT(1),
      .EN_PLL_RST(1),
      .EN_CLK0_OUT(1),
      .EN_CLK1_OUT(1),
      .EN_CLK2_OUT(1),
      .EN_CLK3_OUT(0),
      .EN_CLK4_OUT(0),
      .EN_CLK5_OUT(0),
      .EN_CLK6_OUT(0),
      .EN_CLK7_OUT(0),
      .EN_CLK0_CLKEN(0),
      .EN_CLK1_CLKEN(0),
      .EN_CLK2_CLKEN(0),
      .EN_CLK3_CLKEN(0),
      .EN_CLK4_CLKEN(0),
      .EN_CLK5_CLKEN(0),
      .EN_CLK6_CLKEN(0),
      .EN_CLK7_CLKEN(0),
      .CLK0_BYP(0),
      .CLK1_BYP(0),
      .CLK2_BYP(0),
      .CLK3_BYP(0),
      .CLK4_BYP(0),
      .CLK5_BYP(0),
      .CLK6_BYP(0),
      .CLK7_BYP(0),
      .PHASE_SHIFT_TYPE(0),
      .CLK0_PHI(1),
      .CLK1_PHI(1),
      .CLK2_PHI(CLK2_PHI_I),   // computed
      .CLK3_PHI(1),
      .CLK4_PHI(1),
      .CLK5_PHI(1),
      .CLK6_PHI(1),
      .CLK7_PHI(1),
      .CLK0_DEL(CLK0_DEL_I),   // computed
      .CLK1_DEL(CLK1_DEL_I),   // computed
      .CLK2_DEL(CLK2_DEL_I),   // computed
      .CLK3_DEL(1),
      .CLK4_DEL(1),
      .CLK5_DEL(1),
      .CLK6_DEL(1),
      .CLK7_DEL(1),
      .PLL_SSEN(0),
      .PLL_DITHEN(1),
      .PLL_ENSAT(1),
      .PLL_INTFBK(1),
      .PLL_CLKR(6'h00),
      .PLL_CLKF(CLKF_V),   // computed
      .PLL_CLKV(26'h0000000),
      .PLL_CLKS(12'h000),
      .PLL_BWADJ(BWADJ_V),   // computed
      .PLL_CLKOD0(OD0_V),   // computed
      .PLL_CLKOD1(OD1_V),   // computed
      .PLL_CLKOD2(OD2_V),   // computed
      .PLL_CLKOD3(11'h000),
      .PLL_CLKOD4(11'h000),
      .PLL_CLKOD5(11'h000),
      .PLL_CLKOD6(11'h000),
      .PLL_CLKOD7(11'h013),
      .REG_INTERFACE("None"),
      .REG_MAPPING(0)
  ) lscc_pll_inst (
      .rst_n_i(rstn_i),
      .refclk_in_i(clki_i),
      .usr_fbkclk_i(1'b0),
      .phasedir_i(1'b0),
      .phasestep_i(1'b0),
      .phaseloadreg_i(1'b0),
      .phasesel_i(3'b000),
      .clken_clkop_i(1'b1),
      .clken_clkos_i(1'b1),
      .clken_clkos2_i(1'b1),
      .clken_clkos3_i(1'b1),
      .clken_clkos4_i(1'b1),
      .clken_clkos5_i(1'b1),
      .clken_clkophy_i(1'b1),
      .clken_testclk_i(1'b1),
      .refclk_out_o(),
      .div_change_refclk_o(),
      .div_change_fbkclk_o(),
      .slip_refclk_o(),
      .slip_fbkclk_o(),
      .pll_lock_o(lock_o),
      .clkout_clkop_o(clkop_o),
      .clkout_clkos_o(clkos_o),
      .clkout_clkos2_o(clkos2_o),
      .clkout_clkos3_o(),
      .clkout_clkos4_o(),
      .clkout_clkos5_o(),
      .clkout_clkophy_o(),
      .clkout_testclk_o(),
      .outresetack_clkop_o(),
      .outresetack_clkos_o(),
      .outresetack_clkos2_o(),
      .outresetack_clkos3_o(),
      .outresetack_clkos4_o(),
      .outresetack_clkos5_o(),
      .outresetack_clkophy_o(),
      .outresetack_testclk_o(),
      .stepack_clkop_o(),
      .stepack_clkos_o(),
      .stepack_clkos2_o(),
      .stepack_clkos3_o(),
      .stepack_clkos4_o(),
      .stepack_clkos5_o(),
      .stepack_clkophy_o(),
      .stepack_testclk_o(),
      .lmmi_clk_i(1'b0),
      .lmmi_resetn_i(1'b1),
      .lmmi_request_i(1'b0),
      .lmmi_wr_rdn_i(1'b0),
      .lmmi_offset_i(5'b00000),
      .lmmi_wdata_i(16'b0000000000000000),
      .lmmi_rdata_o(),
      .lmmi_rdata_valid_o(),
      .lmmi_ready_o(),
      .apb_pclk_i(1'b0),
      .apb_preset_n_i(1'b1),
      .apb_penable_i(1'b0),
      .apb_psel_i(1'b0),
      .apb_pwrite_i(1'b0),
      .apb_paddr_i(7'b0000000),
      .apb_pwdata_i(16'b0000000000000000),
      .apb_pready_o(),
      .apb_pslverr_o(),
      .apb_prdata_o()
  );

endmodule

// =============================================================================
// hb_pll -- family-aware front end
// =============================================================================
// The family-to-architecture map is the same one rtl/hyperram_mc.v:208 uses, so
// the two can never disagree about which family is which. An unmapped family
// falls through to the Nexus branch, where its missing primitive is an
// elaboration error naming PLL -- louder than a silently wrong clock.
module hb_pll #(
    parameter         FAMILY  = "LFMXO5",
    parameter integer REF_MHZ = 125,
    parameter integer SYS_MHZ = 125,
    parameter integer HB_MHZ  = 200
) (
    input  wire ref_clk_i,
    input  wire rst_n_i,
    output wire clk_sys_o,
    output wire clk_hb_o,
    output wire clk_hb270_o,
    output wire lock_o
);
  localparam PLL_ARCH =
    ((FAMILY == "LAV-AT") || (FAMILY == "LATG1")  || (FAMILY == "LN2-CT") ||
     (FAMILY == "LN2-MH") || (FAMILY == "kr6a00")) ? "LAV-AT" : "LIFCL";

  generate
    if (PLL_ARCH == "LAV-AT") begin : g_avant
      hb_pll_avant #(.REF_MHZ(REF_MHZ), .SYS_MHZ(SYS_MHZ), .HB_MHZ(HB_MHZ)) u_pll_avant (
          .clki_i(ref_clk_i), .rstn_i(rst_n_i),
          .clkop_o(clk_sys_o), .clkos_o(clk_hb_o), .clkos2_o(clk_hb270_o),
          .lock_o(lock_o));
    end else begin : g_nexus
      hb_pll_nexus #(.REF_MHZ(REF_MHZ), .SYS_MHZ(SYS_MHZ), .HB_MHZ(HB_MHZ)) u_pll_nexus (
          .clki_i(ref_clk_i), .rstn_i(rst_n_i),
          .clkop_o(clk_sys_o), .clkos_o(clk_hb_o), .clkos2_o(clk_hb270_o),
          .lock_o(lock_o));
    end
  endgenerate

endmodule
