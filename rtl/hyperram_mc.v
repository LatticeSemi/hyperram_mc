// -----------------------------------------------------------------------------
//   Copyright (c) 2025 by Lattice Semiconductor Corporation
//   ALL RIGHTS RESERVED
//   Subject to Lattice's Software License Agreement
// -----------------------------------------------------------------------------
// HyperRAM memory controller, top level. Presents AXI4 for data and AXI4-Lite
// for configuration, and drives one or two HyperRAM devices.
//
// Structure, in the order the signals flow:
//   sys_rst_sync  lscc_reset_async: clk_i's reset, rst_n with its release retimed
//   axil_if    AXI4-Lite slave; holds the whole register map
//   axi2local  AXI4 slave; turns bursts into the internal read/write command
//   controller HyperBus protocol engine and the two clock-crossing FIFOs
//   hyperbus_phy  one instance per lane, pads and training
//
// Two clock domains. clk_i is the system/AXI domain. hyperbus_clk_i is the
// HyperBus domain and clocks everything on that side. They meet only in the
// FIFOs and in single-bit synchronisers.
//
// CLOCKS ARE SUPPLIED, NOT GENERATED. This IP contains no PLL. The integrator
// drives hyperbus_clk_i (0 deg) and hyperbus_clk270_i (270 deg) from their own
// PLL, and both go straight to the PHY: hyperbus_clk_i is what the rest of the
// design calls clk0, hyperbus_clk270_i is clk270. Two requirements follow.
//   1. Both phases must come from the SAME PLL, so their jitter is correlated
//      and largely cancels in the CK-to-DQ relationship, which is the one the
//      memory actually sees.
//   2. rst_n must be held low until that PLL has locked. There is no lock
//      input and no bring-up delay: the IP takes "rst_n released" to mean
//      "the clocks are already stable", which is the whole contract. The
//      release itself may come at any time: the IP retimes it into each
//      domain (lscc_reset_async, once per domain: clk_i here, clk0 and
//      clk270 inside the PHY).
// hyperbus_clk270_i clocks the CK/CK# output pair and nothing else. Everything
// else on the HyperBus side -- DQ, RWDS, CS#, RESET#, the controller's
// pad-facing registers and read capture -- runs on hyperbus_clk_i.
//
// An earlier revision generated both phases from an internal PLL, and carried
// an hb_clkgen/hb_bringup module that waited for PLL lock plus 16 clk0 cycles
// before releasing the PHY, then reported that through a phy_ready status bit.
// None of that survives the move to external clocks: there is no lock to wait
// for, the delay was measurably redundant (see the ddr_rst note below), and a
// "ready" bit that can never be observed low is a trap for firmware, so it was
// removed rather than left reading a constant.
//
// Geometry is set by DQ_IO_NUM and HYPERRAM_NUM: one x8 lane, two x8 lanes
// (independent devices), or one x16 lane (HyperRAM 3.0, one device).
//
// FAMILY is the raw Radiant family string. It is normalised to ARCH below;
// nothing downstream of that localparam should look at FAMILY again.
// -----------------------------------------------------------------------------

module hyperram_mc
   #(
     parameter FAMILY            = "LIFCL",
     parameter HYPERRAM_NUM      = 2,
     parameter ID_W              = 1,
     // 1 holds the read-capture window open one clk0 cycle longer after CS#
     // rises, for a board whose read data arrives late (long tCKD plus input
     // delay).
     parameter RD_WINDOW_EXTEND  = 0,
     // 1 builds read training: a tap controller per lane, the TTAP, TSTAT,
     // TLINE, TWIN and TOBS registers, and the RWDS drift report behind TOBS
     // and intr_o. 0 leaves all of it out; every read-delay line then holds
     // its default tap, those registers answer SLVERR and intr_o is 0.
     parameter RD_TRAINING_EN    = 1,
     // Bring-up read delay, one value in two forms. DEFAULT_TAP_STR must be
     // the decimal text of DEFAULT_TAP; metadata derives it with str().
     parameter integer DEFAULT_TAP     = 48,
     parameter         DEFAULT_TAP_STR = "48",
     // Per-line read delay, as decimal text; "" takes DEFAULT_TAP_STR. L0 is
     // lane 0: device 0, or DQ[7:0] and RWDS0 of an x16 device. L1 is lane 1:
     // device 1, or DQ[15:8] and RWDS1; unused with one x8 device. Each line's
     // cell loads this value, and the tap controller walks the line from it.
     parameter DEFAULT_TAP_L0_D0_STR   = "",
     parameter DEFAULT_TAP_L0_D1_STR   = "",
     parameter DEFAULT_TAP_L0_D2_STR   = "",
     parameter DEFAULT_TAP_L0_D3_STR   = "",
     parameter DEFAULT_TAP_L0_D4_STR   = "",
     parameter DEFAULT_TAP_L0_D5_STR   = "",
     parameter DEFAULT_TAP_L0_D6_STR   = "",
     parameter DEFAULT_TAP_L0_D7_STR   = "",
     parameter DEFAULT_TAP_L0_RWDS_STR = "",
     parameter DEFAULT_TAP_L1_D0_STR   = "",
     parameter DEFAULT_TAP_L1_D1_STR   = "",
     parameter DEFAULT_TAP_L1_D2_STR   = "",
     parameter DEFAULT_TAP_L1_D3_STR   = "",
     parameter DEFAULT_TAP_L1_D4_STR   = "",
     parameter DEFAULT_TAP_L1_D5_STR   = "",
     parameter DEFAULT_TAP_L1_D6_STR   = "",
     parameter DEFAULT_TAP_L1_D7_STR   = "",
     parameter DEFAULT_TAP_L1_RWDS_STR = "",
     //Timing related
     parameter SYSBUS_CLOCK_MHZ  = 150,
     // hyperbus_clk_i frequency in MHz, rounded down. Sets the shortest
     // legal initial latency and the tCSM burst segment length.
     parameter HYPERBUS_CLOCK_MHZ = 200,
     // CR0[7:4] initial-latency code, NOT a clock count: 0 -> 5 clocks,
     // 1 -> 6, 2 -> 7. At least INITIAL_LATENCY_MIN below; longer is legal.
     // HyperRAM 1.0 devices reserve the 7-clock code.
     parameter INITIAL_LATENCY    = 2,
     // Power-up wait after the RESET# pulse, in 10 us units: at least 15
     // (150 us, the HyperRAM tVCS). MTR_EXT.TVCS holds it as
     // SYSBUS_CLOCK_MHZ x TVCS_10US x 10 clk_i cycles in 16 bits, so it is
     // also at most 65535 / (10 x SYSBUS_CLOCK_MHZ).
     parameter TVCS_10US         = 15,
     parameter DQ_IO_NUM         = 8,  //DQ IOs either 8-bit or 16-bits; if 16-bits, HYPERRAM_NUM has to be 1 only for Hyperram 3.0
     // Number of RWDS pads.  HyperRAM 3.0 x16 has 2 RWDS pins (RWDS0 + RWDS1);
     // every x8 config has one RWDS per device.
     parameter RWDS_IO_NUM       = (DQ_IO_NUM == 16) ? 2 : HYPERRAM_NUM,
     // Density of each HyperRAM device, in Mbit: 32, 64, 128, 256 or 512.
     parameter HYPERRAM_DENSITY  = 64,
     // Byte address width of the AXI4 data port: the size of the memory
     // attached, HYPERRAM_NUM x HYPERRAM_DENSITY Mbit, so no address bit
     // above the memory reaches the IP. At most 26 (64 MB), the reach of the
     // controller's word address.
     parameter AXI_ADDR_WIDTH    = $clog2(HYPERRAM_NUM * HYPERRAM_DENSITY) + 17
    )
   (
     input  wire        clk_i,
     input  wire        hyperbus_clk_i,    // HyperBus clock, 0 deg   -> clk0
     input  wire        hyperbus_clk270_i, // HyperBus clock, 270 deg -> clk270
     input  wire        rst_n,       // Reset, active low
     output wire        intr_o,      // Interrupt, active high. DRIFT, no enable bit; 0 without read training.

     // hyperbus channels
     output wire [HYPERRAM_NUM-1:0]       hyperbus_clk_o,
     output wire [HYPERRAM_NUM-1:0]       hyperbus_clkn_o,
     output wire [HYPERRAM_NUM-1:0]       hyperbus_csn_o,
     output wire [HYPERRAM_NUM-1:0]       hyperbus_resetn_o,
     inout  wire [RWDS_IO_NUM-1:0]        hyperbus_rwds_io,
     inout  wire [(HYPERRAM_NUM * DQ_IO_NUM)-1:0] hyperbus_dq_io,

     //AXIL for Control
     input  wire        s_axil_awvalid,
     output wire        s_axil_awready,
     input  wire [31:0] s_axil_awaddr,
     input  wire [2:0]  s_axil_awprot,
     input  wire        s_axil_wvalid,
     output wire        s_axil_wready,
     input  wire [31:0] s_axil_wdata,
     input  wire [3:0]  s_axil_wstrb,
     output wire        s_axil_bvalid,
     input  wire        s_axil_bready,
     output wire [1:0]  s_axil_bresp,
     input  wire        s_axil_arvalid,
     output wire        s_axil_arready,
     input  wire [31:0] s_axil_araddr,
     input  wire [2:0]  s_axil_arprot,
     output wire        s_axil_rvalid,
     input  wire        s_axil_rready,
     output wire [31:0] s_axil_rdata,
     output wire [1:0]  s_axil_rresp,

     //axi for data
     input  wire        s_axi_awvalid,
     output wire        s_axi_awready,
     input  wire [ID_W-1:0]       s_axi_awid,
     input  wire [AXI_ADDR_WIDTH-1:0] s_axi_awaddr,
     input  wire [7:0]  s_axi_awlen,
     input  wire [2:0]  s_axi_awsize,
     input  wire [1:0]  s_axi_awburst,
     input  wire [0:0]  s_axi_awlock,
     input  wire [3:0]  s_axi_awcache,
     input  wire [2:0]  s_axi_awprot,
     input  wire [3:0]  s_axi_awqos,
     input  wire        s_axi_wvalid,
     output wire        s_axi_wready,
     input  wire [31:0] s_axi_wdata,
     input  wire [3:0]  s_axi_wstrb,
     input  wire        s_axi_wlast,
     output wire        s_axi_bvalid,
     input  wire        s_axi_bready,
     output wire [ID_W-1:0]       s_axi_bid,
     output wire [1:0]  s_axi_bresp,
     input  wire        s_axi_arvalid,
     output wire        s_axi_arready,
     input  wire [ID_W-1:0]       s_axi_arid,
     input  wire [AXI_ADDR_WIDTH-1:0] s_axi_araddr,
     input  wire [7:0]  s_axi_arlen,
     input  wire [2:0]  s_axi_arsize,
     input  wire [1:0]  s_axi_arburst,
     input  wire [0:0]  s_axi_arlock,
     input  wire [3:0]  s_axi_arcache,
     input  wire [2:0]  s_axi_arprot,
     input  wire [3:0]  s_axi_arqos,
     output wire        s_axi_rvalid,
     input  wire        s_axi_rready,
     output wire [ID_W-1:0]       s_axi_rid,
     output wire [31:0] s_axi_rdata,
     output wire        s_axi_rlast,
     output wire [1:0]  s_axi_rresp,
     input  wire        s_axi_awuser,
     input  wire        s_axi_wuser,
     output wire        s_axi_buser,
     input  wire        s_axi_aruser,
     output wire        s_axi_ruser,

     // Device-ID readback (board debug / LED status).  These reflect the
     // HyperRAM Identification registers captured by the controller during
     // init; probe via Reveal or drive board status LEDs.
     output wire [15:0] hw_dbg_id0_o,
     output wire [15:0] hw_dbg_id1_o,
     output wire        hw_dbg_id_valid_o
);

  // Family normalisation. Every Nexus variant collapses to "LIFCL" and every
  // Avant variant to "LAV-AT", so the sub-modules only ever test two values.
  // An unmapped family falls through unchanged and trips the guard below.
  localparam ARCH =
    ((FAMILY == "LIFCL")  || (FAMILY == "LFCPNX") || (FAMILY == "LFD2NX") ||
     (FAMILY == "LFMNX")  || (FAMILY == "LFMXO5") || (FAMILY == "LFMXO5D") ||
     (FAMILY == "UT24C")  || (FAMILY == "UT24CP") || (FAMILY == "jd5r00"))  ? "LIFCL" :
    ((FAMILY == "LAV-AT") || (FAMILY == "LATG1")  || (FAMILY == "LN2-CT") ||
     (FAMILY == "LN2-MH") || (FAMILY == "kr6a00")) ? "LAV-AT" : FAMILY;

  // Shortest CR0[7:4] initial-latency code the HyperRAM speed-grade table
  // allows at the HyperBus clock: 5 clocks up to 133 MHz, 6 up to 166 MHz, 7
  // above. Only a 250 MHz-grade device (tACC 28 ns) runs 7 clocks above
  // 200 MHz. Anything shorter leaves the device less than tACC to fetch the
  // first word.
  localparam integer INITIAL_LATENCY_MIN = (HYPERBUS_CLOCK_MHZ <= 133) ? 0 :
                                           (HYPERBUS_CLOCK_MHZ <= 166) ? 1 : 2;
  // synthesis translate_off
  initial if ((INITIAL_LATENCY < INITIAL_LATENCY_MIN) || (INITIAL_LATENCY > 2))
    $error("hyperram_mc: INITIAL_LATENCY %0d is outside %0d..2 for HYPERBUS_CLOCK_MHZ %0d (0 -> 5 clocks, 1 -> 6, 2 -> 7).",
           INITIAL_LATENCY, INITIAL_LATENCY_MIN, HYPERBUS_CLOCK_MHZ);
  // synthesis translate_on

  // Supported HyperBus clock: 50 MHz up to 200 MHz on Nexus, 250 MHz on Avant.
  localparam integer HB_MHZ_MAX = (ARCH == "LAV-AT") ? 250 : 200;
  // synthesis translate_off
  initial if ((HYPERBUS_CLOCK_MHZ < 50) || (HYPERBUS_CLOCK_MHZ > HB_MHZ_MAX))
    $error("hyperram_mc: HYPERBUS_CLOCK_MHZ %0d is outside 50..%0d for FAMILY '%s'.",
           HYPERBUS_CLOCK_MHZ, HB_MHZ_MAX, FAMILY);
  // synthesis translate_on

  // synthesis translate_off
  initial if (ARCH != "LIFCL" && ARCH != "LAV-AT")
    $error("hyperram_mc: unsupported FAMILY '%s' - add it to the ARCH map in hyperram_mc.v",
           FAMILY);
  // synthesis translate_on

  // Geometry and memory size. Two x8 devices, one x8 device, or one x16
  // HyperRAM 3.0 device; the AXI4 address spans exactly the memory attached,
  // and the controller's 24-bit word address reaches 64 MB.
  // synthesis translate_off
  initial begin
    if (!((DQ_IO_NUM == 8 && (HYPERRAM_NUM == 1 || HYPERRAM_NUM == 2)) ||
          (DQ_IO_NUM == 16 && HYPERRAM_NUM == 1)))
      $error("hyperram_mc: HYPERRAM_NUM %0d with DQ_IO_NUM %0d is not a supported geometry (two x8, one x8, or one x16).",
             HYPERRAM_NUM, DQ_IO_NUM);
    if (!(HYPERRAM_DENSITY == 32 || HYPERRAM_DENSITY == 64 || HYPERRAM_DENSITY == 128 ||
          HYPERRAM_DENSITY == 256 || HYPERRAM_DENSITY == 512))
      $error("hyperram_mc: HYPERRAM_DENSITY %0d Mbit is not one of 32, 64, 128, 256, 512.",
             HYPERRAM_DENSITY);
    if (AXI_ADDR_WIDTH != $clog2(HYPERRAM_NUM * HYPERRAM_DENSITY) + 17)
      $error("hyperram_mc: AXI_ADDR_WIDTH %0d does not span the memory: %0d x %0d Mbit needs %0d.",
             AXI_ADDR_WIDTH, HYPERRAM_NUM, HYPERRAM_DENSITY,
             $clog2(HYPERRAM_NUM * HYPERRAM_DENSITY) + 17);
    if (AXI_ADDR_WIDTH > 26)
      $error("hyperram_mc: %0d x %0d Mbit is more than the 64 MB the controller addresses.",
             HYPERRAM_NUM, HYPERRAM_DENSITY);
  end
  // synthesis translate_on

  // Power-up wait. Shorter than tVCS and the memory may not be ready for the
  // CR0 write; past the 16 bits of MTR_EXT.TVCS and the count wraps short.
  localparam integer TVCS_10US_MIN = 15;
  localparam integer TVCS_10US_MAX = 65535 / (10 * SYSBUS_CLOCK_MHZ);
  // synthesis translate_off
  initial if ((TVCS_10US < TVCS_10US_MIN) || (TVCS_10US > TVCS_10US_MAX))
    $error("hyperram_mc: TVCS_10US %0d is outside %0d..%0d for SYSBUS_CLOCK_MHZ %0d (at least 150 us; SYSBUS_CLOCK_MHZ x TVCS_10US x 10 clk_i cycles must fit 16 bits).",
           TVCS_10US, TVCS_10US_MIN, TVCS_10US_MAX, SYSBUS_CLOCK_MHZ);
  // synthesis translate_on

  // Per-line default taps. Each line's delay cell takes its value as a
  // string (DEL_VALUE is a string parameter), so the strings are only ever
  // selected between, never built: a string assembled in RTL reaches the
  // netlist as a number. The tap controller and TLINE need the same values
  // as integers, which str2int gives.
  localparam TAP_L0_D0   = (DEFAULT_TAP_L0_D0_STR   == "") ? DEFAULT_TAP_STR : DEFAULT_TAP_L0_D0_STR;
  localparam TAP_L0_D1   = (DEFAULT_TAP_L0_D1_STR   == "") ? DEFAULT_TAP_STR : DEFAULT_TAP_L0_D1_STR;
  localparam TAP_L0_D2   = (DEFAULT_TAP_L0_D2_STR   == "") ? DEFAULT_TAP_STR : DEFAULT_TAP_L0_D2_STR;
  localparam TAP_L0_D3   = (DEFAULT_TAP_L0_D3_STR   == "") ? DEFAULT_TAP_STR : DEFAULT_TAP_L0_D3_STR;
  localparam TAP_L0_D4   = (DEFAULT_TAP_L0_D4_STR   == "") ? DEFAULT_TAP_STR : DEFAULT_TAP_L0_D4_STR;
  localparam TAP_L0_D5   = (DEFAULT_TAP_L0_D5_STR   == "") ? DEFAULT_TAP_STR : DEFAULT_TAP_L0_D5_STR;
  localparam TAP_L0_D6   = (DEFAULT_TAP_L0_D6_STR   == "") ? DEFAULT_TAP_STR : DEFAULT_TAP_L0_D6_STR;
  localparam TAP_L0_D7   = (DEFAULT_TAP_L0_D7_STR   == "") ? DEFAULT_TAP_STR : DEFAULT_TAP_L0_D7_STR;
  localparam TAP_L0_RWDS = (DEFAULT_TAP_L0_RWDS_STR == "") ? DEFAULT_TAP_STR : DEFAULT_TAP_L0_RWDS_STR;
  localparam TAP_L1_D0   = (DEFAULT_TAP_L1_D0_STR   == "") ? DEFAULT_TAP_STR : DEFAULT_TAP_L1_D0_STR;
  localparam TAP_L1_D1   = (DEFAULT_TAP_L1_D1_STR   == "") ? DEFAULT_TAP_STR : DEFAULT_TAP_L1_D1_STR;
  localparam TAP_L1_D2   = (DEFAULT_TAP_L1_D2_STR   == "") ? DEFAULT_TAP_STR : DEFAULT_TAP_L1_D2_STR;
  localparam TAP_L1_D3   = (DEFAULT_TAP_L1_D3_STR   == "") ? DEFAULT_TAP_STR : DEFAULT_TAP_L1_D3_STR;
  localparam TAP_L1_D4   = (DEFAULT_TAP_L1_D4_STR   == "") ? DEFAULT_TAP_STR : DEFAULT_TAP_L1_D4_STR;
  localparam TAP_L1_D5   = (DEFAULT_TAP_L1_D5_STR   == "") ? DEFAULT_TAP_STR : DEFAULT_TAP_L1_D5_STR;
  localparam TAP_L1_D6   = (DEFAULT_TAP_L1_D6_STR   == "") ? DEFAULT_TAP_STR : DEFAULT_TAP_L1_D6_STR;
  localparam TAP_L1_D7   = (DEFAULT_TAP_L1_D7_STR   == "") ? DEFAULT_TAP_STR : DEFAULT_TAP_L1_D7_STR;
  localparam TAP_L1_RWDS = (DEFAULT_TAP_L1_RWDS_STR == "") ? DEFAULT_TAP_STR : DEFAULT_TAP_L1_RWDS_STR;

  // Decimal text to integer. Characters other than digits are skipped, so a
  // string that is not plain decimal is caught by str_ok, not here. c - "0"
  // wraps for anything below "0", so one compare finds the digits.
  function integer str2int;
    input [8*8-1:0] s;
    integer i;
    reg [7:0] c;
    begin
      str2int = 0;
      for (i = 7; i >= 0; i = i - 1) begin
        c = s[8*i +: 8] - 8'd48;
        if (c < 8'd10)
          str2int = str2int * 10 + c;
      end
    end
  endfunction

  localparam [9:0] V_L0_D0 = str2int(TAP_L0_D0),   V_L0_D1 = str2int(TAP_L0_D1),
                   V_L0_D2 = str2int(TAP_L0_D2),   V_L0_D3 = str2int(TAP_L0_D3),
                   V_L0_D4 = str2int(TAP_L0_D4),   V_L0_D5 = str2int(TAP_L0_D5),
                   V_L0_D6 = str2int(TAP_L0_D6),   V_L0_D7 = str2int(TAP_L0_D7),
                   V_L0_RWDS = str2int(TAP_L0_RWDS);
  localparam [9:0] V_L1_D0 = str2int(TAP_L1_D0),   V_L1_D1 = str2int(TAP_L1_D1),
                   V_L1_D2 = str2int(TAP_L1_D2),   V_L1_D3 = str2int(TAP_L1_D3),
                   V_L1_D4 = str2int(TAP_L1_D4),   V_L1_D5 = str2int(TAP_L1_D5),
                   V_L1_D6 = str2int(TAP_L1_D6),   V_L1_D7 = str2int(TAP_L1_D7),
                   V_L1_RWDS = str2int(TAP_L1_RWDS);

  // Line n of a lane in bits [10n+9:10n], RWDS as line 8.
  localparam [89:0] TAPS_L0 = {V_L0_RWDS, V_L0_D7, V_L0_D6, V_L0_D5, V_L0_D4,
                               V_L0_D3,   V_L0_D2, V_L0_D1, V_L0_D0};
  localparam [89:0] TAPS_L1 = {V_L1_RWDS, V_L1_D7, V_L1_D6, V_L1_D5, V_L1_D4,
                               V_L1_D3,   V_L1_D2, V_L1_D1, V_L1_D0};

  // synthesis translate_off
  // 1 for one to eight decimal digits, nothing else.
  function str_ok;
    input [8*8-1:0] s;
    integer i;
    reg [7:0] c;
    reg digit;
    begin
      str_ok = 1'b1;
      digit  = 1'b0;
      for (i = 7; i >= 0; i = i - 1) begin
        c = s[8*i +: 8];
        if ((c >= 8'd48) && (c <= 8'd57))
          digit = 1'b1;
        else if ((c != 8'd0) || digit)
          str_ok = 1'b0;
      end
      if (!digit)
        str_ok = 1'b0;
    end
  endfunction

  // A line's default must be a tap its delay cell can load and the tap
  // controller can walk from: 0..511 on Avant; 0..63 on Nexus, where the
  // cell loads the fine line and the coarse band starts at 0.
  localparam integer TAP_DEF_MAX = (ARCH == "LAV-AT") ? 511 : 63;
  task check_tap;
    input [8*8-1:0] name;
    input [8*8-1:0] s;
    begin
      if (!str_ok(s))
        $error("hyperram_mc: DEFAULT_TAP_%0s_STR resolves to \"%0s\", which is not decimal text.", name, s);
      else if (str2int(s) > TAP_DEF_MAX)
        $error("hyperram_mc: DEFAULT_TAP_%0s_STR is %0d; the %0s range is 0..%0d.",
               name, str2int(s), ARCH, TAP_DEF_MAX);
    end
  endtask

  initial begin
    if (!str_ok(DEFAULT_TAP_STR) || (str2int(DEFAULT_TAP_STR) != DEFAULT_TAP))
      $error("hyperram_mc: DEFAULT_TAP_STR \"%0s\" is not the decimal text of DEFAULT_TAP %0d.",
             DEFAULT_TAP_STR, DEFAULT_TAP);
    check_tap("L0_D0", TAP_L0_D0);  check_tap("L0_D1", TAP_L0_D1);
    check_tap("L0_D2", TAP_L0_D2);  check_tap("L0_D3", TAP_L0_D3);
    check_tap("L0_D4", TAP_L0_D4);  check_tap("L0_D5", TAP_L0_D5);
    check_tap("L0_D6", TAP_L0_D6);  check_tap("L0_D7", TAP_L0_D7);
    check_tap("L0_RWDS", TAP_L0_RWDS);
    check_tap("L1_D0", TAP_L1_D0);  check_tap("L1_D1", TAP_L1_D1);
    check_tap("L1_D2", TAP_L1_D2);  check_tap("L1_D3", TAP_L1_D3);
    check_tap("L1_D4", TAP_L1_D4);  check_tap("L1_D5", TAP_L1_D5);
    check_tap("L1_D6", TAP_L1_D6);  check_tap("L1_D7", TAP_L1_D7);
    check_tap("L1_RWDS", TAP_L1_RWDS);
  end
  // synthesis translate_on

  // Training register plumbing: TTAP (read-delay taps), TSTAT (status),
  // TLINE (line positions), TOBS (RWDS observation). These run between
  // axil_if and the PHY, through the controller.
  //
  // There is no TCKPH. CK phase stepping rotated the internal PLL's 270 deg
  // output; with clock generation outside the IP there is no PLL to rotate, so
  // the register and its whole signal path were removed rather than left as a
  // control that writes to nothing. Adjust the 270 deg phase at the source.
  wire [9:0] ttap_target;
  wire [8:0] ttap_bit_sel;
  wire [5:0] ttap_lane_sel;   // TTAP[30:25], 0 = all lanes
  wire       ttap_go;
  wire       tstat_busy;
  wire       tstat_done;
  wire       tstat_at_limit;
  wire       tstat_cflag;
  wire [9:0] tstat_tap_current;
  wire [3:0] tobs_pattern;
  wire [7:0] tobs_err_cnt;
  wire       tobs_drift;
  wire [1:0] tobs_grp;
  wire       tobs_drift_clr;
  wire [4:0] tline_line;
  wire [9:0] tline_pos;
  wire       tline_init;
  wire [4:0] tline_init_addr;
  wire       tap_go_block;

  assign intr_o = tobs_drift;

  wire       csr_wrstoerr;
  wire       csr_wtrserr;
  wire       csr_wdecerr;
  wire       csr_wact;
  wire       csr_rdsstall;
  wire       csr_rrstoerr;
  wire       csr_rtrserr;
  wire       csr_rdecerr;
  wire       csr_rsamperr;
  wire       csr_ract;
  wire [7:0] mbar0_offset;
  wire       mcr0_maxen;
  wire       mcr0_maxlen;
  wire       mcr0_crt;
  wire       mcr0_devtype;
  wire [3:0] mtr_rcshi;
  wire [3:0] mtr_wcshi;
  wire [3:0] mtr_rcss;
  wire [3:0] mtr_wcss;
  wire [3:0] mtr_rcsh;
  wire [3:0] mtr_wcsh;
  wire [3:0] mtr_latency;
  wire [15:0] mtr_ext_tvcs;
  wire [1:0] mtr_ext_tdsv;
  wire [1:0] mtr_ext_tdsz;
  wire [1:0] mtr_ext_toz;
  wire [1:0] mtr_ext_tcsm;
  wire [1:0] mtr_ext_trwr;
  wire [7:0] mbar1_offset;
  wire       mcr1_maxen;
  wire       mcr1_maxlen;
  wire       mcr1_crt;
  wire       mcr1_devtype;
  wire [1:0] ccr_ram_size;
  wire [1:0] ccr_mode;
  wire       ccr_dynamic_latency_en;
  wire       ccr_reinit_req;
  wire       ccr_reinit_ack;
  wire [7:0] dpcr_dq_bit_sel;
  wire       dpcr_dir;
  wire       dpcr_loadn;
  wire [1:0] dpcr_coarse;

  defparam axil_regs.C_AXI_ADDR_WIDTH  = 32;
  defparam axil_regs.SYSBUS_CLOCK_MHZ = SYSBUS_CLOCK_MHZ;
  defparam axil_regs.HYPERBUS_CLOCK_MHZ = HYPERBUS_CLOCK_MHZ;
  defparam axil_regs.HYPERRAM_NUM = HYPERRAM_NUM;
  defparam axil_regs.DQ_IO_NUM = DQ_IO_NUM;
  defparam axil_regs.ARCH = ARCH;
  defparam axil_regs.RD_TRAINING_EN = RD_TRAINING_EN;
  defparam axil_regs.TVCS_10US = TVCS_10US;
  // ---------------------------------------------------------------------
  // clk_i's reset. rst_n may fall at any time and puts the clk_i logic in
  // reset at once; its release reaches that logic on the second clk_i edge
  // after it, so the release never lands near a clk_i edge. The PHY makes
  // its own clk0 and clk270 resets from rst_n (ddr_rst, below), and the
  // controller its clk0 reset from sys_rst_n.
  // ---------------------------------------------------------------------
  wire sys_rst_n;
  lscc_reset_async #(.SYNC_STAGE(2)) sys_rst_sync (
     .src_rst_n  (rst_n),
     .dest_clk   (clk_i),
     .dest_rst   (),            // active-high copy, not needed here
     .dest_rst_n (sys_rst_n)
  );
  // ---------------------------------------------------------------------
  // AXI4-Lite configuration slave and the register file behind it.
  // ---------------------------------------------------------------------
  axil_if #(.INITIAL_LATENCY(INITIAL_LATENCY)) axil_regs (
     .S_AXI_ACLK            (clk_i                 ),
     .S_AXI_ARESETN         (sys_rst_n             ),
     .S_AXI_AWVALID         (s_axil_awvalid        ),
     .S_AXI_AWREADY         (s_axil_awready        ),
     .S_AXI_AWADDR          (s_axil_awaddr         ),
     .S_AXI_AWPROT          (s_axil_awprot         ),
     .S_AXI_WVALID          (s_axil_wvalid         ),
     .S_AXI_WREADY          (s_axil_wready         ),
     .S_AXI_WDATA           (s_axil_wdata          ),
     .S_AXI_WSTRB           (s_axil_wstrb          ),
     .S_AXI_BVALID          (s_axil_bvalid         ),
     .S_AXI_BREADY          (s_axil_bready         ),
     .S_AXI_BRESP           (s_axil_bresp          ),
     .S_AXI_ARVALID         (s_axil_arvalid        ),
     .S_AXI_ARREADY         (s_axil_arready        ),
     .S_AXI_ARADDR          (s_axil_araddr         ),
     .S_AXI_ARPROT          (s_axil_arprot         ),
     .S_AXI_RVALID          (s_axil_rvalid         ),
     .S_AXI_RREADY          (s_axil_rready         ),
     .S_AXI_RDATA           (s_axil_rdata          ),
     .S_AXI_RRESP           (s_axil_rresp          ),
     .csr_wrstoerr          (csr_wrstoerr          ),
     .csr_wtrserr           (csr_wtrserr           ),
     .csr_wdecerr           (csr_wdecerr           ),
     .csr_wact              (csr_wact              ),
     .csr_rdsstall          (csr_rdsstall          ),
     .csr_rrstoerr          (csr_rrstoerr          ),
     .csr_rtrserr           (csr_rtrserr           ),
     .csr_rdecerr           (csr_rdecerr           ),
     .csr_rsamperr          (csr_rsamperr          ),
     .csr_ract              (csr_ract              ),
     .mbar0_offset          (mbar0_offset          ),
     .mcr0_maxen            (mcr0_maxen            ),
     .mcr0_maxlen           (mcr0_maxlen           ),
     .mcr0_crt              (mcr0_crt              ),
     .mcr0_devtype          (mcr0_devtype          ),
     .mtr_rcshi             (mtr_rcshi             ),
     .mtr_wcshi             (mtr_wcshi             ),
     .mtr_rcss              (mtr_rcss              ),
     .mtr_wcss              (mtr_wcss              ),
     .mtr_rcsh              (mtr_rcsh              ),
     .mtr_wcsh              (mtr_wcsh              ),
     .mtr_latency           (mtr_latency           ),
     .mtr_ext_tvcs          (mtr_ext_tvcs          ),
     .mtr_ext_tdsv          (mtr_ext_tdsv          ),
     .mtr_ext_tdsz          (mtr_ext_tdsz          ),
     .mtr_ext_toz           (mtr_ext_toz           ),
     .mtr_ext_tcsm          (mtr_ext_tcsm          ),
     .mtr_ext_trwr          (mtr_ext_trwr          ),
     .mbar1_offset          (mbar1_offset          ),
     .mcr1_maxen            (mcr1_maxen            ),
     .mcr1_maxlen           (mcr1_maxlen           ),
     .mcr1_crt              (mcr1_crt              ),
     .mcr1_devtype          (mcr1_devtype          ),
     .ccr_ram_size          (ccr_ram_size          ),
     .ccr_mode              (ccr_mode              ),
     .ccr_dynamic_latency_en(ccr_dynamic_latency_en),
     .ccr_reinit_req        (ccr_reinit_req         ),
     .ccr_reinit_ack        (ccr_reinit_ack         ),
     .dpcr_dq_bit_sel       (dpcr_dq_bit_sel       ),
     .dpcr_dir              (dpcr_dir              ),
     .dpcr_loadn            (dpcr_loadn            ),
     .dpcr_coarse           (dpcr_coarse           ),
     .ttap_target           (ttap_target           ),
     .ttap_bit_sel          (ttap_bit_sel          ),
     .ttap_lane_sel         (ttap_lane_sel         ),
     .ttap_go               (ttap_go               ),
     .tstat_busy            (tstat_busy            ),
     .tstat_done            (tstat_done            ),
     .tstat_at_limit        (tstat_at_limit        ),
     .tstat_cflag           (tstat_cflag           ),
     .tstat_tap_current     (tstat_tap_current     ),
     .tap_go_block_i        (tap_go_block          ),
     .tobs_pattern          (tobs_pattern          ),
     .tobs_err_cnt          (tobs_err_cnt          ),
     .tobs_drift            (tobs_drift            ),
     .tobs_grp              (tobs_grp              ),
     .tobs_drift_clr        (tobs_drift_clr        ),
     .tline_line_o          (tline_line            ),
     .tline_pos_i           (tline_pos             ),
     .tline_init_i          (tline_init            ),
     .tline_init_addr_i     (tline_init_addr       )
  );


  wire        axi_cache_rd;
  wire [29:0] axi_cache_raddr;
  wire [31:0] axi_cache_rdata;
  wire        axi_cache_rvalid;

  wire        cache_controller_valid;
  wire        cache_controller_wready;
  wire        cache_controller_wr;
  wire [23:0] cache_controller_addr;
  wire [7:0]  cache_controller_len;
  wire [31:0] cache_controller_wdata;
  wire        cache_controller_wvalid;
  wire [3:0]  cache_controller_wstrb;
  wire [31:0] cache_controller_rdata;
  wire        cache_controller_rvalid;
  wire        cache_controller_rready;
  wire        cache_controller_rerr;
  wire        core_busy;

  // ---------------------------------------------------------------------
  // AXI4 data slave. Converts AXI bursts into the controller's flat
  // address/length/data command interface.
  // ---------------------------------------------------------------------
  axi2local #(
  .ID_W(ID_W),
  .AXI_ADDR_WIDTH(AXI_ADDR_WIDTH)
  ) axi2local_bridge (
     .clk_i            (clk_i),
     .rst_n_i          (sys_rst_n),
     .core_busy        (core_busy),
     //axi slave interface
     .s_axi_awid    (s_axi_awid    ),
     .s_axi_awaddr  (s_axi_awaddr  ),
     .s_axi_awlen   (s_axi_awlen   ),
     .s_axi_awsize  (s_axi_awsize  ),
     .s_axi_awburst (s_axi_awburst ),
     .s_axi_awlock  (s_axi_awlock  ),
     .s_axi_awcache (s_axi_awcache ),
     .s_axi_awprot  (s_axi_awprot  ),
     .s_axi_awqos   (s_axi_awqos   ),
     .s_axi_awregion(4'b0          ),
     .s_axi_awuser  (s_axi_awuser  ),
     .s_axi_awvalid (s_axi_awvalid ),
     .s_axi_awready (s_axi_awready ),
     .s_axi_wdata   (s_axi_wdata   ),
     .s_axi_wstrb   (s_axi_wstrb   ),
     .s_axi_wlast   (s_axi_wlast   ),
     .s_axi_wuser   (s_axi_wuser   ),
     .s_axi_wvalid  (s_axi_wvalid  ),
     .s_axi_wready  (s_axi_wready  ),
     .s_axi_bid     (s_axi_bid     ),
     .s_axi_bresp   (s_axi_bresp   ),
     .s_axi_buser   (s_axi_buser   ),
     .s_axi_bvalid  (s_axi_bvalid  ),
     .s_axi_bready  (s_axi_bready  ),
     .s_axi_arid    (s_axi_arid    ),
     .s_axi_araddr  (s_axi_araddr  ),
     .s_axi_arlen   (s_axi_arlen   ),
     .s_axi_arsize  (s_axi_arsize  ),
     .s_axi_arburst (s_axi_arburst ),
     .s_axi_arlock  (s_axi_arlock  ),
     .s_axi_arcache (s_axi_arcache ),
     .s_axi_arprot  (s_axi_arprot  ),
     .s_axi_arqos   (s_axi_arqos   ),
     .s_axi_arregion(4'b0          ),
     .s_axi_aruser  (s_axi_aruser  ),
     .s_axi_arvalid (s_axi_arvalid ),
     .s_axi_arready (s_axi_arready ),
     .s_axi_rid     (s_axi_rid     ),
     .s_axi_rdata   (s_axi_rdata   ),
     .s_axi_rresp   (s_axi_rresp   ),
     .s_axi_rlast   (s_axi_rlast   ),
     .s_axi_ruser   (s_axi_ruser   ),
     .s_axi_rvalid  (s_axi_rvalid  ),
     .s_axi_rready  (s_axi_rready  ),
     //signals <-> controller in hyperbus clock domain
     .local_valid_o    (cache_controller_valid),
     .local_wready_i   (cache_controller_wready),
     .local_wr_o       (cache_controller_wr),
     .local_addr_o     (cache_controller_addr),
     .local_len_o      (cache_controller_len),
     .local_wdata_o    (cache_controller_wdata),
     .local_wvalid_o   (cache_controller_wvalid),
     .local_wstrb_o    (cache_controller_wstrb),
     .local_rdata_i    (cache_controller_rdata),
     .local_rvalid_i   (cache_controller_rvalid),
     .local_rerr_i     (cache_controller_rerr),
     .local_rready_o   (cache_controller_rready)
  );


  wire [HYPERRAM_NUM-1:0]        csn_raw;
  wire [HYPERRAM_NUM-1:0]        reset_raw;
  wire [HYPERRAM_NUM-1:0]        clk_en;
  wire [HYPERRAM_NUM-1:0]        clk_post_en;
  wire [(2 * HYPERRAM_NUM * DQ_IO_NUM) - 1:0]   dq_rawdata_o;
  wire [(2 * HYPERRAM_NUM * DQ_IO_NUM) - 1:0]   dq_rawdata_i;
  wire [HYPERRAM_NUM-1:0]        dq_out_en;
  wire [2 * RWDS_IO_NUM - 1:0]   rwds_o;
  wire [2 * RWDS_IO_NUM - 1:0]   rwds_i;
  wire [HYPERRAM_NUM-1:0]        rwds_out_en;

  localparam integer LANE_N = (DQ_IO_NUM == 16) ? 2 : HYPERRAM_NUM;

  // ---------------------------------------------------------------------
  // PHY reset. Active high, straight off the port, and that is the whole of
  // it -- there is no bring-up sequencer because there is nothing left to
  // wait for.
  //
  // It is safe to hand the PHY a raw asynchronous level because hyperbus_phy
  // synchronises rst_i itself, separately into clk0 and clk270, through two
  // lscc_reset_async instances. Their assert path is asynchronous, so the
  // domain reset is driven the moment rst_i rises, before any clock edge
  // exists -- which is what the old INIT_VAL=1 was approximating. The pads are
  // tri-stated from time zero before any clock exists, and reset RELEASE is
  // retimed into each domain by the PHY. Nothing else consumes ddr_rst.
  //
  // The 16-cycle hold this replaced existed to cover the settling time of the
  // PLL that used to live in this IP. Measured against a bare ~rst_n, it moved
  // every PHY reset node later by exactly 16 cycles and changed no final
  // state, so with the PLL external it was pure dead time -- and invisible
  // anyway against the 150 us tVCS wait the control FSM performs before it
  // touches the bus.
  //
  // hyperbus_clk_i and hyperbus_clk270_i are likewise connected straight to
  // their consumers below, with no alias net in between, so what the comments
  // in this IP call clk0 and clk270 is literally the pad.
  // ---------------------------------------------------------------------
  wire       ddr_rst = ~rst_n;

  wire [9:0] tap_target_c;
  wire [8:0] tap_bit_sel_c;
  wire       tap_go_c;
  wire       latency_gate;
  wire [10:0] data_cycles;
  wire       drift_clr_c;
  wire [LANE_N-1:0] beat0_lane;
  wire [LANE_N-1:0] tap_busy_lane;
  wire [LANE_N-1:0] tap_done_lane;
  wire [LANE_N-1:0] tap_limit_lane;
  wire [LANE_N-1:0] tap_cflag_lane;
  wire [LANE_N*10-1:0] tap_current_lane;
  wire [LANE_N*4-1:0]  pat_lane;
  wire [LANE_N*8-1:0]  err_lane;
  wire [LANE_N-1:0] drift_lane;
  wire [LANE_N-1:0] grp_lane;
  wire [1:0]        grp_lane2 = (LANE_N > 1) ? {grp_lane[LANE_N-1], grp_lane[0]} : {1'b0, grp_lane[0]};

  // ---------------------------------------------------------------------
  // Per-lane tap addressing (TTAP[30:25] LANE_SEL)
  // ---------------------------------------------------------------------
  // BIT_SEL picks the line within a lane; LANE_SEL picks the lanes. A move is
  // therefore addressed as (lane, bit) rather than broadcast to every lane.
  //
  // LANE_SEL = 0 means ALL LANES. That keeps every existing TTAP sequence
  // working unchanged -- software that never wrote these bits left them clear,
  // which now reads as "broadcast", exactly the old behaviour.
  wire [LANE_N-1:0] lane_sel_raw = ttap_lane_sel[LANE_N-1:0];
  wire [LANE_N-1:0] lane_mask    = (lane_sel_raw == {LANE_N{1'b0}})
                                   ? {LANE_N{1'b1}} : lane_sel_raw;

  // Only the selected lanes are told to go; the rest never see the pulse and
  // hold the tap they already have.
  wire [LANE_N-1:0] tap_go_lane  = {LANE_N{tap_go_c}} & lane_mask;

  // Status, gathered over the SELECTED lanes only.
  //
  // done needs the inverted mask ORed in, not simply masking: hb_tap_ctl's done
  // is a sticky LEVEL -- set when a move finishes, cleared when a GO is taken,
  // and reset to 0. An unselected lane that has never moved therefore sits at
  // done = 0 forever, and a plain &tap_done_lane would never report done again.
  // Treating unselected lanes as already done is what makes the AND correct.
  wire [LANE_N-1:0] busy_m  = tap_busy_lane  &  lane_mask;
  wire [LANE_N-1:0] done_m  = tap_done_lane  | ~lane_mask;
  wire [LANE_N-1:0] limit_m = tap_limit_lane &  lane_mask;
  wire [LANE_N-1:0] cflag_m = tap_cflag_lane &  lane_mask;

  wire tap_busy_sel  = |busy_m;
  wire tap_done_sel  = &done_m;
  wire tap_limit_sel = |limit_m;
  wire tap_cflag_sel = |cflag_m;

  // TAP_CURRENT reports the LOWEST selected lane. Walking high-to-low leaves
  // the lowest set bit assigned last, so it wins. With LANE_SEL = 0 (broadcast)
  // this is lane 0, which is what TSTAT reported before this change.
  reg [9:0] tap_current_sel;
  integer   lsel_i;
  always @(*) begin
    tap_current_sel = tap_current_lane[9:0];
    for (lsel_i = LANE_N-1; lsel_i >= 0; lsel_i = lsel_i - 1)
      if (lane_mask[lsel_i])
        tap_current_sel = tap_current_lane[lsel_i*10 +: 10];
  end

  defparam controller.HYPERRAM_NUM      = HYPERRAM_NUM;
  defparam controller.RD_WINDOW_EXTEND  = RD_WINDOW_EXTEND;
  defparam controller.DQ_IO_NUM         = DQ_IO_NUM;
  defparam controller.SYSBUS_CLOCK_MHZ  = SYSBUS_CLOCK_MHZ;
  defparam controller.HYPERBUS_CLOCK_MHZ = HYPERBUS_CLOCK_MHZ;
  defparam controller.RD_TRAINING_EN    = RD_TRAINING_EN;
  defparam controller.DEFAULT_TAPS_ALL  = {TAPS_L1, TAPS_L0};
  defparam controller.ARCH              = ARCH;
  // ---------------------------------------------------------------------
  // HyperBus protocol engine. Builds CA words, sequences bursts, owns the
  // latency counting, and carries the two dual-clock FIFOs that bridge the
  // AXI domain to clk0.
  // ---------------------------------------------------------------------
  hyperbus_controller #(.INITIAL_LATENCY_C(INITIAL_LATENCY)) controller(
     .clk_i                 (clk_i                  ),
     .rst_n                 (sys_rst_n              ),
     .hyperbus_clk_i        (hyperbus_clk_i         ),
     .csr_wrstoerr          (csr_wrstoerr           ),
     .csr_wtrserr           (csr_wtrserr            ),
     .csr_wdecerr           (csr_wdecerr            ),
     .csr_wact              (csr_wact               ),
     .csr_rdsstall          (csr_rdsstall           ),
     .csr_rrstoerr          (csr_rrstoerr           ),
     .csr_rtrserr           (csr_rtrserr            ),
     .csr_rdecerr           (csr_rdecerr            ),
     .csr_rsamperr          (csr_rsamperr           ),
     .csr_ract              (csr_ract               ),
     .mbar0_offset          (mbar0_offset           ),
     .mcr0_maxen            (mcr0_maxen             ),
     .mcr0_maxlen           (mcr0_maxlen            ),
     .mcr0_crt              (mcr0_crt               ),
     .mcr0_devtype          (mcr0_devtype           ),
     .mtr_rcshi             (mtr_rcshi              ),
     .mtr_wcshi             (mtr_wcshi              ),
     .mtr_rcss              (mtr_rcss               ),
     .mtr_wcss              (mtr_wcss               ),
     .mtr_rcsh              (mtr_rcsh               ),
     .mtr_wcsh              (mtr_wcsh               ),
     // Was tied to INITIAL_LATENCY, which made MTR[3:0] dead: software could
     // write it, read the new value back, and the hardware would ignore it.
     // Now driven from the register file. Safety comes from the shadow inside
     // the controller, which latches this on entry to ST_CTRL_2_SET_CR0 --
     // CR0 and the controller's own wait are programmed from the same latched
     // value, so they cannot disagree. MTR[3:0] resets to INITIAL_LATENCY, so
     // behaviour before any software write is unchanged.
     .mtr_latency           (mtr_latency            ),
     .mtr_ext_tvcs          (mtr_ext_tvcs           ),
     .mtr_ext_tdsv          (mtr_ext_tdsv           ),
     .mtr_ext_tdsz          (mtr_ext_tdsz           ),
     .mtr_ext_toz           (mtr_ext_toz            ),
     .mtr_ext_tcsm          (mtr_ext_tcsm           ),
     .mtr_ext_trwr          (mtr_ext_trwr           ),
     .mbar1_offset          (mbar1_offset           ),
     .mcr1_maxen            (mcr1_maxen             ),
     .mcr1_maxlen           (mcr1_maxlen            ),
     .mcr1_crt              (mcr1_crt               ),
     .mcr1_devtype          (mcr1_devtype           ),
     .ccr_ram_size          (ccr_ram_size           ),
     .ccr_mode              (ccr_mode               ),
     .ccr_dynamic_latency_en(ccr_dynamic_latency_en ),
     .ccr_reinit_req        (ccr_reinit_req          ),
     .ccr_reinit_ack        (ccr_reinit_ack          ),
     .dpcr_dq_bit_sel       (dpcr_dq_bit_sel        ),
     .dpcr_dir              (dpcr_dir               ),
     .dpcr_loadn            (dpcr_loadn             ),
     .dpcr_coarse           (dpcr_coarse            ),

     .local_valid           (cache_controller_valid ),
     .local_wready_o        (cache_controller_wready),
     .local_wr              (cache_controller_wr    ),
     .local_addr            (cache_controller_addr  ),
     .local_len_i           (cache_controller_len   ),
     .local_wdata           (cache_controller_wdata ),
     .local_wvalid          (cache_controller_wvalid),
     .local_wstrb           (cache_controller_wstrb ),
     .local_rdata           (cache_controller_rdata ),
     .local_rvalid_o        (cache_controller_rvalid),
     .local_rerr_o          (cache_controller_rerr  ),
     .local_rready_i        (cache_controller_rready),
     .core_busy             (core_busy              ),
     .csn_raw               (csn_raw                ),
     .reset_raw             (reset_raw              ),
     .clk_en                (clk_en                 ),
     .clk_post_en           (clk_post_en            ),
     .dq_rawdata_o          (dq_rawdata_o           ),
     .dq_rawdata_i          (dq_rawdata_i           ),
     .dq_out_en             (dq_out_en              ),
     .rwds_o                (rwds_o                 ),
     .rwds_i                (rwds_i                 ),
     .rwds_out_en           (rwds_out_en            ),
     .tap_target_i          (ttap_target            ),
     .tap_bit_sel_i         (ttap_bit_sel           ),
     .tap_go_i              (ttap_go                ),
     .tap_busy_o            (tstat_busy             ),
     .tap_done_o            (tstat_done             ),
     .tap_current_o         (tstat_tap_current      ),
     .tap_at_limit_o        (tstat_at_limit         ),
     .tap_cflag_o           (tstat_cflag            ),
     .tap_go_block_o        (tap_go_block           ),
     .tline_idx_i           (tline_line             ),
     .tline_pos_o           (tline_pos              ),
     .tline_init_o          (tline_init             ),
     .tline_init_addr_o     (tline_init_addr        ),
     .drift_clr_i           (tobs_drift_clr         ),
     .rwds_pattern_o        (tobs_pattern           ),
     .rwds_err_cnt_o        (tobs_err_cnt           ),
     .rwds_grp_o            (tobs_grp               ),
     .drift_o               (tobs_drift             ),
     .tap_target_o          (tap_target_c           ),
     .tap_bit_sel_o         (tap_bit_sel_c          ),
     .tap_go_o              (tap_go_c               ),
     .tap_busy_i            (tap_busy_sel           ),
     .tap_done_i            (tap_done_sel           ),
     .tap_current_i         (tap_current_sel        ),
     .tap_at_limit_i        (tap_limit_sel          ),
     .tap_cflag_i           (tap_cflag_sel          ),
     .latency_gate_o        (latency_gate           ),
     .data_cycles_o         (data_cycles            ),
     .beat0_mark_i          (|beat0_lane            ),
     .rwds_pattern_i        (pat_lane[3:0]          ),
     .rwds_err_cnt_i        (err_lane[7:0]          ),
     .rwds_grp_i            (grp_lane2              ),
     .drift_i               (|drift_lane            ),
     .drift_clr_o           (drift_clr_c            ),
     .hw_dbg_id0_o          (hw_dbg_id0_o           ),
     .hw_dbg_id1_o          (hw_dbg_id1_o           ),
     .hw_dbg_id_valid_o     (hw_dbg_id_valid_o      )
  );

  genvar i;
  // ---------------------------------------------------------------------
  // PHY instantiation. The x8 branch builds HYPERRAM_NUM independent lanes,
  // each with its own pads and its own tap controller. The x16 branch builds
  // a single wider lane for one HyperRAM 3.0 device. Lane status signals are
  // reduced across lanes before they reach the controller.
  // ---------------------------------------------------------------------
  generate
  if (DQ_IO_NUM == 8) begin : gen_dq_8
    for (i = 0; i < HYPERRAM_NUM ; i = i + 1) begin: channel
      localparam D0   = (i == 0) ? TAP_L0_D0   : TAP_L1_D0;
      localparam D1   = (i == 0) ? TAP_L0_D1   : TAP_L1_D1;
      localparam D2   = (i == 0) ? TAP_L0_D2   : TAP_L1_D2;
      localparam D3   = (i == 0) ? TAP_L0_D3   : TAP_L1_D3;
      localparam D4   = (i == 0) ? TAP_L0_D4   : TAP_L1_D4;
      localparam D5   = (i == 0) ? TAP_L0_D5   : TAP_L1_D5;
      localparam D6   = (i == 0) ? TAP_L0_D6   : TAP_L1_D6;
      localparam D7   = (i == 0) ? TAP_L0_D7   : TAP_L1_D7;
      localparam RWDS = (i == 0) ? TAP_L0_RWDS : TAP_L1_RWDS;
      hyperbus_phy #(
        .ARCH           (ARCH),
        .RD_TRAINING_EN (RD_TRAINING_EN),
        .DEL_VALUE_0    (D0),
        .DEL_VALUE_1    (D1),
        .DEL_VALUE_2    (D2),
        .DEL_VALUE_3    (D3),
        .DEL_VALUE_4    (D4),
        .DEL_VALUE_5    (D5),
        .DEL_VALUE_6    (D6),
        .DEL_VALUE_7    (D7),
        .DEL_VALUE_8    (RWDS),
        .DEFAULT_TAPS   ((i == 0) ? TAPS_L0 : TAPS_L1)
      ) phy (
        .rst_i          (ddr_rst),
        .clk_i          (hyperbus_clk_i),
        .clk270_i       (hyperbus_clk270_i),
        .csn_raw        (csn_raw[i]),
        .reset_raw      (reset_raw[i]),
        .clk_en         (clk_en[i]),
        .clk_post_en    (clk_post_en[i]),
        .dq_rawdata_o   (dq_rawdata_o[(16*i)+:16]),
        .dq_rawdata_i   (dq_rawdata_i[(16*i)+:16]),
        .dq_out_en      (dq_out_en[i]),
        .rwds_o         (rwds_o[(2*i)+:2]),
        .rwds_i         (rwds_i[(2*i)+:2]),
        .rwds_out_en    (rwds_out_en[i]),
        .latency_gate   (latency_gate),
        .data_cycles    (data_cycles),
        .beat0_mark     (beat0_lane[i]),
        .grp_early_o    (grp_lane[i]),
        .rwds_pattern   (pat_lane[(4*i)+:4]),
        .rwds_err_cnt   (err_lane[(8*i)+:8]),
        .drift          (drift_lane[i]),
        .drift_clr      (drift_clr_c),
        .tap_target     (tap_target_c),
        .tap_go         (tap_go_lane[i]),
        .tap_bit_sel    (tap_bit_sel_c),
        .tap_busy       (tap_busy_lane[i]),
        .tap_done       (tap_done_lane[i]),
        .tap_current    (tap_current_lane[(10*i)+:10]),
        .tap_at_limit   (tap_limit_lane[i]),
        .tap_cflag      (tap_cflag_lane[i]),
        .dq_io          (hyperbus_dq_io[(8*i)+:8]),
        .rwds_io        (hyperbus_rwds_io[i]),
        .clk_lvds_o     (hyperbus_clk_o[i]),
        .clkn_lvds_o    (hyperbus_clkn_o[i]),
        .csn_o          (hyperbus_csn_o[i]),
        .reset_o        (hyperbus_resetn_o[i])
      );
    end
  end else begin : gen_dq_16
      // One 16-bit device, two x8 lanes. Lane 0 drives the shared CK, CS# and
      // RESET#. Lane 1's copies of those pads are unused. Both lanes take the
      // same tap command: the register map has no lane field.
      wire clk_hi, clkn_hi, csn_hi, reset_hi;
      hyperbus_phy #(
        .ARCH           (ARCH),
        .RD_TRAINING_EN (RD_TRAINING_EN),
        .DEL_VALUE_0    (TAP_L0_D0),
        .DEL_VALUE_1    (TAP_L0_D1),
        .DEL_VALUE_2    (TAP_L0_D2),
        .DEL_VALUE_3    (TAP_L0_D3),
        .DEL_VALUE_4    (TAP_L0_D4),
        .DEL_VALUE_5    (TAP_L0_D5),
        .DEL_VALUE_6    (TAP_L0_D6),
        .DEL_VALUE_7    (TAP_L0_D7),
        .DEL_VALUE_8    (TAP_L0_RWDS),
        .DEFAULT_TAPS   (TAPS_L0)
      ) phy_lo (
        .rst_i          (ddr_rst),
        .clk_i          (hyperbus_clk_i),
        .clk270_i       (hyperbus_clk270_i),
        .csn_raw        (csn_raw[0]),
        .reset_raw      (reset_raw[0]),
        .clk_en         (clk_en[0]),
        .clk_post_en    (clk_post_en[0]),
        .dq_rawdata_o   (dq_rawdata_o[15:0]),
        .dq_rawdata_i   (dq_rawdata_i[15:0]),
        .dq_out_en      (dq_out_en[0]),
        .rwds_o         (rwds_o[1:0]),
        .rwds_i         (rwds_i[1:0]),
        .rwds_out_en    (rwds_out_en[0]),
        .latency_gate   (latency_gate),
        .data_cycles    (data_cycles),
        .beat0_mark     (beat0_lane[0]),
        .grp_early_o    (grp_lane[0]),
        .rwds_pattern   (pat_lane[3:0]),
        .rwds_err_cnt   (err_lane[7:0]),
        .drift          (drift_lane[0]),
        .drift_clr      (drift_clr_c),
        .tap_target     (tap_target_c),
        .tap_go         (tap_go_lane[0]),
        .tap_bit_sel    (tap_bit_sel_c),
        .tap_busy       (tap_busy_lane[0]),
        .tap_done       (tap_done_lane[0]),
        .tap_current    (tap_current_lane[9:0]),
        .tap_at_limit   (tap_limit_lane[0]),
        .tap_cflag      (tap_cflag_lane[0]),
        .dq_io          (hyperbus_dq_io[7:0]),
        .rwds_io        (hyperbus_rwds_io[0]),
        .clk_lvds_o     (hyperbus_clk_o[0]),
        .clkn_lvds_o    (hyperbus_clkn_o[0]),
        .csn_o          (hyperbus_csn_o[0]),
        .reset_o        (hyperbus_resetn_o[0])
      );
      hyperbus_phy #(
        .ARCH           (ARCH),
        .RD_TRAINING_EN (RD_TRAINING_EN),
        .DEL_VALUE_0    (TAP_L1_D0),
        .DEL_VALUE_1    (TAP_L1_D1),
        .DEL_VALUE_2    (TAP_L1_D2),
        .DEL_VALUE_3    (TAP_L1_D3),
        .DEL_VALUE_4    (TAP_L1_D4),
        .DEL_VALUE_5    (TAP_L1_D5),
        .DEL_VALUE_6    (TAP_L1_D6),
        .DEL_VALUE_7    (TAP_L1_D7),
        .DEL_VALUE_8    (TAP_L1_RWDS),
        .DEFAULT_TAPS   (TAPS_L1)
      ) phy_hi (
        .rst_i          (ddr_rst),
        .clk_i          (hyperbus_clk_i),
        .clk270_i       (hyperbus_clk270_i),
        .csn_raw        (csn_raw[0]),
        .reset_raw      (reset_raw[0]),
        .clk_en         (clk_en[0]),
        .clk_post_en    (clk_post_en[0]),
        .dq_rawdata_o   (dq_rawdata_o[31:16]),
        .dq_rawdata_i   (dq_rawdata_i[31:16]),
        .dq_out_en      (dq_out_en[0]),
        .rwds_o         (rwds_o[3:2]),
        .rwds_i         (rwds_i[3:2]),
        .rwds_out_en    (rwds_out_en[0]),
        .latency_gate   (latency_gate),
        .data_cycles    (data_cycles),
        .beat0_mark     (beat0_lane[1]),
        .grp_early_o    (grp_lane[1]),
        .rwds_pattern   (pat_lane[7:4]),
        .rwds_err_cnt   (err_lane[15:8]),
        .drift          (drift_lane[1]),
        .drift_clr      (drift_clr_c),
        .tap_target     (tap_target_c),
        .tap_go         (tap_go_lane[1]),
        .tap_bit_sel    (tap_bit_sel_c),
        .tap_busy       (tap_busy_lane[1]),
        .tap_done       (tap_done_lane[1]),
        .tap_current    (tap_current_lane[19:10]),
        .tap_at_limit   (tap_limit_lane[1]),
        .tap_cflag      (tap_cflag_lane[1]),
        .dq_io          (hyperbus_dq_io[15:8]),
        .rwds_io        (hyperbus_rwds_io[1]),
        .clk_lvds_o     (clk_hi),
        .clkn_lvds_o    (clkn_hi),
        .csn_o          (csn_hi),
        .reset_o        (reset_hi)
      );
  end
  endgenerate

endmodule
