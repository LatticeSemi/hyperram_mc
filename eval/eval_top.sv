// -----------------------------------------------------------------------------
//   Copyright (c) 2025 by Lattice Semiconductor Corporation
//   ALL RIGHTS RESERVED
//   Subject to Lattice's Software License Agreement
// -----------------------------------------------------------------------------
// Eval Design Top Level for HyperRAM Memory Controller
// Target Board: LFMXO5-65T-EVN
// =============================================================================

`timescale 1ns/1ps

// =============================================================================
// CLOCKING -- ONE PATH, SIMULATION AND HARDWARE ALIKE
// =============================================================================
// pll_core_200m drives both HyperBus phases and the system clock in every
// configuration. There is no behavioural clock generator any more, so what
// simulation exercises is what the board runs: the same primitive, the same
// divider and phase settings, and the PLL's real lock time, which holds the
// design in reset until LOCK rises.
//
// This file no longer tests `ifdef SIMULATION at all. The two things that did
// differ between simulation and hardware -- the push-button debounce bypass and
// the source of the traffic generator's arguments -- are now selected by the
// SIM parameter below, which a testbench overrides and a hardware build leaves
// at 0. See that parameter for why a macro could not do the job.
//
// Nor is it inferred from `ifndef SYNTHESIS, which is how the J10 copy does
// it: Synplify defines SYNTHESIS but LSE does not, so an LSE build would
// silently take the simulation branch.
// =============================================================================

// Both families' PLL cores. pll_core_wrapper instantiates exactly one of them,
// chosen by FAMILY, so only that one is elaborated; the other is compiled and
// left unused. They cannot be selected by `ifdef because FAMILY arrives as a
// PARAMETER from dut_params.v, which the preprocessor has never seen.
// The two Radiant cores supply the inner modules that hb_pll drives; their own
// top levels are no longer instantiated, because they hardcode one frequency.
// dut_params.v FIRST, and at file scope, because it carries `define
// IS_JP_DEVICE and the PLL core below selects the PLLD primitive on it.
// Preprocessing is sequential: included after the core, as it used to be, the
// `ifdef had already been evaluated and every J+ part reached PLL instead,
// failing postsyn with
//     ERROR 52371000 - Current device doesn't support PLL instance ...
//                      Please use primitive PLLD instead.
// The localparams it also carries land in $unit scope from here, which the
// module below sees exactly as it did when they were declared inside it.
`include "dut_params.v"
`include "pll_core_200m.v"
`include "pll_core_200m_avant.v"
`include "hb_pll.v"

// lscc_iplib's synchronisers, which this file instantiates directly.
//
// THEY HAVE TO BE INCLUDED, not merely present. In Radiant only eval_top.sv is
// added to the project -- every other file here arrives through the `includes
// above -- so a file that nothing includes is never compiled, however correctly
// it was packaged. Leaving these out is what produced
//     Error: Module 'lscc_sync' is not defined.
//     For instance 'u_train_start_sync' at path 'tb_top.u_dut'
// on a generated IP, where the IP's own copies are uniquified into the wrapper
// under renamed modules and so cannot satisfy a plain `lscc_sync` here.
//
// eval/lscc_sync.sv and eval/lscc_reset_async.sv are SYMLINKS into subip/, the
// same way rtl/ carries them, so this repository stores a path and the
// generated IP packages real files.
//
// GUARDED because sim.do compiles both from the submodule directly, for every
// target, and a second definition here would clash. Same arrangement as
// tb_top.sv's memory model and TB_TOP_MODEL_COMPILED.
`ifndef EVAL_LSCC_COMPILED
`include "lscc_sync.sv"
`include "lscc_reset_async.sv"
`endif

// The ports are declared in the body (Verilog-2001 non-ANSI style): the
// HyperBus widths come from dut_params.v, which has to be included first.
module eval_top #(
    // 1 makes the push-button debounce a pass-through and takes the traffic
    // generator's base address and burst length from the ports instead of the
    // board straps. A testbench sets it; a hardware build leaves it 0.
    //
    // A PARAMETER, not an `ifdef SIMULATION, because a macro cannot be
    // delivered reliably to this file. Radiant's Simulation Wizard regenerates
    // sim.mdo on every run, so there is nowhere durable to put
    // +define+SIMULATION, and the wizard compiles eval_top.sv BEFORE
    // tb_top.sv -- so tb_top.sv's own `define SIMULATION never reaches here
    // even under -mfcu, because a macro only applies from its definition
    // onward in source order. Hardcoding `define SIMULATION here was the old
    // workaround, and it forced the simulation branch into synthesis as well.
    // A parameter override travels through every flow: the wizard, sim.do, and
    // a hand-written project alike.
    parameter integer SIM = 0
) (
    ref_clk_i, rst_n_i,
    hyperbus_clk_o, hyperbus_clkn_o, hyperbus_csn_o, hyperbus_resetn_o,
    hyperbus_rwds_io, hyperbus_dq_io,
    tg_start_i, tg_mode_i, tg_base_addr_i, tg_burst_len_i,
    tg_done_o, tg_pass_o, tg_error_o,
    dbg_axi_awvalid, dbg_axi_awready, dbg_axi_wvalid, dbg_axi_wready,
    dbg_axi_bvalid, dbg_axi_arvalid, dbg_axi_arready, dbg_axi_rvalid,
    dbg_axi_rready,
    led_rst_n, tg_dev_id0_o, tg_dev_id1_o, tg_hearbeat_o,
    train_start_i, train_done_o, train_pass_o
);

    // =========================================================================
    // DUT Parameters (from IP generation - dynamic per configuration)
    // =========================================================================

    // System Clock and Reset
    input  wire        ref_clk_i;           // SYSBUS_CLOCK_MHZ reference clock
    input  wire        rst_n_i;             // Active low reset

    // HyperRAM Interface, named and sized as the IP's ports so that the
    // generated dut_inst.v connects them directly: CK, CK#, CS# and RESET# per
    // device; RWDS per x8 device or per byte lane of an x16 device; DQ x8 per
    // device or x16.
    output wire [HYPERRAM_NUM-1:0]           hyperbus_clk_o;
    output wire [HYPERRAM_NUM-1:0]           hyperbus_clkn_o;
    output wire [HYPERRAM_NUM-1:0]           hyperbus_csn_o;
    output wire [HYPERRAM_NUM-1:0]           hyperbus_resetn_o;
    inout  wire [RWDS_IO_NUM-1:0]            hyperbus_rwds_io;
    inout  wire [HYPERRAM_NUM*DQ_IO_NUM-1:0] hyperbus_dq_io;

    // Traffic Generator Control
    input  wire        tg_start_i;          // Start traffic test
    input  wire [1:0]  tg_mode_i;           // 00: linear, 01: wrap (refused, SLVERR), 10: random, 11: data_mask
//`ifdef SIMULATION
    input  wire [31:0] tg_base_addr_i;      // Test region base (simulation)
    input  wire [15:0] tg_burst_len_i;      // Number of bursts (simulation)
//`endif

    // Status and Debug
    output wire        tg_done_o;           // Test complete
    output wire        tg_pass_o;           // Test passed
    output wire        tg_error_o;          // Test error
    //output wire [31:0] tg_error_addr_o;     // Error address
    //output wire [31:0] tg_error_expected_o; // Expected data
    //output wire [31:0] tg_error_actual_o;   // Actual data

//`ifdef debug
    output wire        dbg_axi_awvalid;
    output wire        dbg_axi_awready;
    output wire        dbg_axi_wvalid;
    output wire        dbg_axi_wready;
    output wire        dbg_axi_bvalid;
    output wire        dbg_axi_arvalid;
    output wire        dbg_axi_arready;
    output wire        dbg_axi_rvalid;
    output wire        dbg_axi_rready;
//`endif
    output wire        led_rst_n;

    // Device-ID status LEDs (active-low: LOW = ID matches expected = LED green
    // bright ON; HIGH = reset or ID mismatch = LED off).
    output wire        tg_dev_id0_o;
    output wire        tg_dev_id1_o;

    // Heartbeat LED: blinks at ~1 Hz (0.5 s ON / 0.5 s OFF) off ref_clk_i so a
    // live input clock is visible on the board even before the PLL locks.
    output wire        tg_hearbeat_o;

    // Read-delay tap training. train_start_i is a push button (active low, like
    // the others); train_done_o / train_pass_o are active-low LEDs, matching
    // every other indicator on this board.
    input  wire        train_start_i;
    output wire        train_done_o;
    output wire        train_pass_o;

    // Additional parameters not provided by IP generation. AXI_ADDR_WIDTH, the
    // IP's address width (the memory's size), comes from dut_params.v; the
    // traffic generator keeps a 32-bit address and the IP takes its low bits.
    localparam AXI_DATA_WIDTH = 32;
    localparam TG_ADDR_WIDTH  = 32;

    // =========================================================================
    // Clock frequencies this eval design is built for
    // =========================================================================
    // pll_core_200m.v is ONE Radiant-generated core with fixed divider and
    // phase settings, so this top level runs at exactly one pair of clocks.
    // Both are checked here because getting either wrong is silent: the design
    // would elaborate, simulate and synthesise, and only the timing would be
    // wrong.
    //
    // SYSBUS_CLOCK_MHZ is NOT free to choose. The core's FBK_MODE is
    // "INTCLKOP", so the feedback is taken from CLKOP and that pins CLKOP to
    // the reference frequency -- the 125 MHz board oscillator on
    // LFMXO5-65T-EVN. Making the system clock anything else means changing the
    // feedback topology, which re-derives the dividers of every output,
    // including both HyperBus phases. The parameter also has to MATCH the real
    // clock rather than merely being legal: the IP sizes the HyperRAM tVCS
    // power-up wait as SYSBUS_CLOCK_MHZ x TVCS_10US x 10 cycles of clk_i, so a
    // parameter below the true frequency cuts that wait short.
    //
    // HYPERBUS_CLOCK_MHZ is no longer pinned here. hb_pll computes the PLL
    // settings for whatever is asked and refuses, at elaboration, anything the
    // PLL cannot actually make -- so the check belongs there, where it knows
    // the VCO band, and not in this file.
    //
    // SYSBUS_CLOCK_MHZ stays pinned, for a reason that is about the BOARD
    // rather than the PLL: LFMXO5-65T-EVN has a 125 MHz oscillator, and
    // tb_top.sv drives ref_clk_i at 1_000_000/SYSBUS_CLOCK_MHZ ps, so this
    // parameter sets the reference frequency as well as the system clock. On
    // Nexus the two are the same thing anyway -- the INTCLKOP feedback pins
    // CLKOP to the reference -- and hb_pll_nexus enforces that itself.
    localparam integer EVAL_SYSBUS_CLOCK_MHZ = 125;
    // synthesis translate_off
    initial
        if (SYSBUS_CLOCK_MHZ != EVAL_SYSBUS_CLOCK_MHZ)
            $error("eval_top: SYSBUS_CLOCK_MHZ is %0d; this eval design is built for the board's %0d MHz oscillator, which is both the PLL reference and (through the INTCLKOP feedback) the system clock.",
                   SYSBUS_CLOCK_MHZ, EVAL_SYSBUS_CLOCK_MHZ);
    // synthesis translate_on

    // Traffic generator address/burst defaults (board straps inputs to 0 -> use these)
    localparam [31:0] TG_BASE_ADDR  = 32'h0000_0000;
    localparam [15:0] TG_BURST_LEN  = 16'h0000;
    wire [31:0] tg_base_addr_eff  = SIM ? tg_base_addr_i : TG_BASE_ADDR;
    wire [15:0] tg_burst_len_eff  = SIM ? tg_burst_len_i : TG_BURST_LEN;

    // =========================================================================
    // Input Debounce (push-button rst_n_i and tg_start_i)
    // =========================================================================
    // Debounce the two mechanical push-button inputs before they fan out to any
    // internal logic.  Both buttons are active-low; the debounce block filters
    // them on the free-running ref_clk_i (present before the PLL locks) and its
    // pb_o_n preserves the active-low polarity of pb_i_n. With SIM = 1 the
    // block is a transparent pass-through, so the 100M-count debounce timer
    // does not stall the testbench.
    localparam DEBOUNCE_SIM = SIM;

    // Simulating with SIM = 0 is almost always a mistake, and it is SILENT and
    // total: the debounce waits 100,000,000 clocks before releasing, so
    // rst_n_sync stays low for the whole run. The AXI-Lite slave then never
    // asserts AWREADY, the traffic generator never leaves reset, and every
    // test times out with no clue as to why. Stripped from synthesis, so a
    // real hardware build is unaffected.
    // synthesis translate_off
    initial if (SIM == 0) begin
        $display("");
        $display("eval_top: instantiated with SIM = 0, the hardware setting, so");
        $display("eval_top: the push-button debounce needs 100,000,000 clocks to");
        $display("eval_top: release and the design will stay in reset all run.");
        $display("eval_top: a testbench must instantiate eval_top #(.SIM(1)).");
        $display("");
        $fatal(1, "eval_top: refusing to simulate a hardware-configured build");
    end
    // synthesis translate_on
    wire rst_n_i_deb;
    wire tg_start_i_deb;

    eval_debounce #(
        .SIM(DEBOUNCE_SIM)
    ) u_debounce_rst_n (
        .clk_i (ref_clk_i),
        .pb_i_n(rst_n_i),
        .pb_o_n(rst_n_i_deb)
    );

    eval_debounce #(
        .SIM(DEBOUNCE_SIM)
    ) u_debounce_tg_start (
        .clk_i (ref_clk_i),
        .pb_i_n(tg_start_i),
        .pb_o_n(tg_start_i_deb)
    );

    // =========================================================================
    // Clock Generation
    // =========================================================================
    wire clk_sys;           // System clock, 125 MHz (CLKOP)
    wire hyperbus_clk;      // HyperBus clock, 200 MHz, 0 deg   (CLKOS)
    wire hyperbus_clk270;   // HyperBus clock, 200 MHz, 270 deg (CLKOS2)
    wire pll_lock;

    // The IP contains no PLL. Both HyperBus phases are generated HERE and fed
    // to hyperram_mc on hyperbus_clk_i and hyperbus_clk270_i, so they must come
    // from the same PLL -- see the header of rtl/hyperram_mc.v. Correlated
    // jitter between the two is what bounds the CK-to-DQ relationship the
    // memory sees, which a second PLL could not give.
    //
    // ref_clk_i is the 125 MHz board oscillator, and it is the PLL's INPUT --
    // not the system clock. The system clock is CLKOP, a PLL output, and the
    // feedback mode ties it to the reference: see the SYSBUS_CLOCK_MHZ check
    // above for why it is 125 MHz and not free to choose.
    pll_core_wrapper #(
        .FAMILY  (FAMILY),
        .REF_MHZ (SYSBUS_CLOCK_MHZ),   // the board oscillator feeding the PLL
        .SYS_MHZ (SYSBUS_CLOCK_MHZ),   // CLKOP, which the IP sees as clk_i
        .HB_MHZ  (HYPERBUS_CLOCK_MHZ)  // CLKOS and CLKOS2
    ) u_pll (
        .ref_clk_i    (ref_clk_i),
        .rst_n_i      (rst_n_i_deb),
        .clk_sys_o    (clk_sys),
        .clk_200_o    (hyperbus_clk),
        .clk_200_270_o(hyperbus_clk270),
        .lock_o       (pll_lock)
    );

    // -------------------------------------------------------------------------
    // System reset: asynchronous assert, SYNCHRONOUS release
    // -------------------------------------------------------------------------
    // This was `rst_n_sync = rst_n_i_deb & pll_lock`, a plain AND of a signal
    // registered on ref_clk_i with a PLL status pin. Every clk_sys flop in the
    // design then came out of reset on a ref_clk_i edge, and ref_clk_i has no
    // defined phase relationship to clk_sys -- one is the PLL's input, the
    // other its output. Release could land arbitrarily close to a clk_sys edge,
    // so flops left reset in different cycles depending on where it fell. The
    // same construct, on another MachXO5-NX board, was measured producing 25
    // hold violations. Deassertion has to be synchronous to the domain it
    // releases.
    //
    // Assertion stays asynchronous and immediate. A held reset must not depend
    // on clk_sys running, and clk_sys does not run until the PLL locks -- which
    // is exactly when this signal is low.
    wire rst_n_async = rst_n_i_deb & pll_lock;
    wire rst_n_sync;
    lscc_reset_async #(.SYNC_STAGE(2)) u_sys_rst_sync (
        .src_rst_n  (rst_n_async),
        .dest_clk   (clk_sys),
        .dest_rst   (),
        .dest_rst_n (rst_n_sync)
    );

    assign led_rst_n = (rst_n_i_deb) ? 1'b0: 1'b1;

    // -------------------------------------------------------------------------
    // tg_start clock-domain crossing (ref_clk_i -> clk_sys)
    // -------------------------------------------------------------------------
    // The debounce block registers tg_start_i on the pre-PLL ref_clk_i, but every
    // consumer below runs on clk_sys (a PLL output).  Re-synchronise the debounced
    // level into clk_sys with a 2-FF synchroniser so the crossing is metastability
    // safe; the ref_clk_i->clk_sys launch is declared false_path in constraints.pdc
    // (tg_start is a slow, level user push-button).  Idle (button released) is
    // active-high on tg_start_i_deb, so the sync resets to 1'b1.
    wire tg_start_i_deb_sync;
    lscc_sync #(.SYNC_STAGE(2), .DEST_RST_MODE("ASYNC"), .RST_INIT(1'b1))
      u_tg_start_sync (
        .in_data    (tg_start_i_deb),
        .dest_rst_n (rst_n_sync),
        .dest_clk   (clk_sys),
        .out_data   (tg_start_i_deb_sync)
    );

    // =========================================================================
    // DUT Signal Aliases (matching port names expected by dut_inst.v)
    // =========================================================================
    wire clk_i;
    wire rst_n;
    wire hyperbus_clk_i;
    wire hyperbus_clk270_i;

    // The generated Radiant wrapper does not export the optional device-ID
    // debug ports. Keep the board indicators inactive in this evaluation top.
    wire [15:0] hw_dbg_id0_o      = 16'h0000;
    wire [15:0] hw_dbg_id1_o      = 16'h0000;
    wire        hw_dbg_id_valid_o = 1'b0;
    wire        intr_o;

    assign clk_i                 = clk_sys;
    assign rst_n                 = rst_n_sync;
    assign hyperbus_clk_i        = hyperbus_clk;
    assign hyperbus_clk270_i     = hyperbus_clk270;

    // =========================================================================
    // Internal Signals (AXI interfaces for traffic generator <-> DUT)
    // =========================================================================

    // The traffic generator's own AXI-Lite port, before the arbiter. DECLARED
    // HERE, ahead of the generator instance below, and not beside the trainer
    // further down: an undeclared name in a port connection is taken as an
    // implicit 1-bit net, and with no `default_nettype none to make that an
    // error the 32-bit declaration arriving later is silently too late. The
    // same forward reference has already cost this file once.
    wire        tg_axil_awvalid, tg_axil_awready, tg_axil_wvalid, tg_axil_wready;
    wire        tg_axil_bvalid,  tg_axil_bready,  tg_axil_arvalid, tg_axil_arready;
    wire        tg_axil_rvalid,  tg_axil_rready;
    wire [31:0] tg_axil_awaddr,  tg_axil_wdata,   tg_axil_araddr,  tg_axil_rdata;
    wire [2:0]  tg_axil_awprot,  tg_axil_arprot;
    wire [3:0]  tg_axil_wstrb;
    wire [1:0]  tg_axil_bresp,   tg_axil_rresp;

    // AXI4-Lite Control Interface
    wire        s_axil_awvalid;
    wire        s_axil_awready;
    wire [31:0] s_axil_awaddr;
    wire [2:0]  s_axil_awprot;
    wire        s_axil_wvalid;
    wire        s_axil_wready;
    wire [31:0] s_axil_wdata;
    wire [3:0]  s_axil_wstrb;
    wire        s_axil_bvalid;
    wire        s_axil_bready;
    wire [1:0]  s_axil_bresp;
    wire        s_axil_arvalid;
    wire        s_axil_arready;
    wire [31:0] s_axil_araddr;
    wire [2:0]  s_axil_arprot;
    wire        s_axil_rvalid;
    wire        s_axil_rready;
    wire [31:0] s_axil_rdata;
    wire [1:0]  s_axil_rresp;

    // AXI4 Data Interface
    wire [ID_W-1:0]  s_axi_awid;
    wire [TG_ADDR_WIDTH-1:0]  tg_axi_awaddr;
    wire [AXI_ADDR_WIDTH-1:0] s_axi_awaddr = tg_axi_awaddr[AXI_ADDR_WIDTH-1:0];
    wire [7:0]       s_axi_awlen;
    wire [2:0]       s_axi_awsize;
    wire [1:0]       s_axi_awburst;
    wire             s_axi_awlock;
    wire [3:0]       s_axi_awcache;
    wire [2:0]       s_axi_awprot;
    wire [3:0]       s_axi_awqos;
    wire             s_axi_awvalid;
    wire             s_axi_awready;
    wire [31:0]      s_axi_wdata;
    wire [3:0]       s_axi_wstrb;
    wire             s_axi_wlast;
    wire             s_axi_wvalid;
    wire             s_axi_wready;
    wire [ID_W-1:0]  s_axi_bid;
    wire [1:0]       s_axi_bresp;
    wire             s_axi_bvalid;
    wire             s_axi_bready;
    wire [ID_W-1:0]  s_axi_arid;
    wire [TG_ADDR_WIDTH-1:0]  tg_axi_araddr;
    wire [AXI_ADDR_WIDTH-1:0] s_axi_araddr = tg_axi_araddr[AXI_ADDR_WIDTH-1:0];
    wire [7:0]       s_axi_arlen;
    wire [2:0]       s_axi_arsize;
    wire [1:0]       s_axi_arburst;
    wire             s_axi_arlock;
    wire [3:0]       s_axi_arcache;
    wire [2:0]       s_axi_arprot;
    wire [3:0]       s_axi_arqos;
    wire             s_axi_arvalid;
    wire             s_axi_arready;
    wire [ID_W-1:0]  s_axi_rid;
    wire [31:0]      s_axi_rdata;
    wire [1:0]       s_axi_rresp;
    wire             s_axi_rlast;
    wire             s_axi_rvalid;
    wire             s_axi_rready;
    wire             s_axi_awuser;
    wire             s_axi_wuser;
    wire             s_axi_buser;
    wire             s_axi_aruser;
    wire             s_axi_ruser;

    // =========================================================================
    // Traffic Generator
    // =========================================================================
    wire        train_busy_w, train_done_w, train_pass_w, train_bus_err_w;
    wire [9:0]  train_best_tap_w, train_win_lo_w, train_win_hi_w;
    wire [31:0] train_win_map_w;
    wire        tr_tg_start;

    // While the trainer holds the bus it drives the generator;
    // otherwise the button does, exactly as before.
    wire tg_start_eff = train_busy_w ? tr_tg_start : ~tg_start_i_deb_sync;
    wire tg_done_w;
    wire tg_pass_w;
    wire tg_error_w;
    wire [31:0] tg_err_addr_w;
    wire [31:0] tg_err_expect_w;
    wire [31:0] tg_err_actual_w;

    // Sticky first-failure snapshot for board debug (probe with Reveal).
    reg        hw_dbg_err_valid;
    reg [31:0] hw_dbg_err_addr;
    reg [31:0] hw_dbg_err_expect;
    reg [31:0] hw_dbg_err_actual;
    always @(posedge clk_sys or negedge rst_n_sync) begin
        if (!rst_n_sync) begin
            hw_dbg_err_valid  <= 1'b0;
            hw_dbg_err_addr   <= 32'h0;
            hw_dbg_err_expect <= 32'h0;
            hw_dbg_err_actual <= 32'h0;
        end else if (~tg_start_i_deb_sync) begin
            hw_dbg_err_valid  <= 1'b0;
        end else if (tg_error_w && !hw_dbg_err_valid) begin
            hw_dbg_err_valid  <= 1'b1;
            hw_dbg_err_addr   <= tg_err_addr_w;
            hw_dbg_err_expect <= tg_err_expect_w;
            hw_dbg_err_actual <= tg_err_actual_w;
        end
    end

    traffic_generator #(
        .AXI_DATA_WIDTH(AXI_DATA_WIDTH),
        .AXI_ADDR_WIDTH(TG_ADDR_WIDTH),
        .AXI_ID_WIDTH  (ID_W)
    ) u_traffic_gen (
        .clk_i              (clk_sys),
        .rst_n_i            (rst_n_sync),

        // Control
        .start_i            (tg_start_eff),
        .mode_i             (tg_mode_i),
        .base_addr_i        (tg_base_addr_eff),
        .burst_len_i        (tg_burst_len_eff),

        // Status
        .done_o             (tg_done_w),
        .pass_o             (tg_pass_w),
        .error_o            (tg_error_w),
        .error_addr_o       (tg_err_addr_w),
        .error_expected_o   (tg_err_expect_w),
        .error_actual_o     (tg_err_actual_w),

        // AXI4-Lite Master (Control path)
        .m_axil_awvalid     (tg_axil_awvalid),
        .m_axil_awready     (tg_axil_awready),
        .m_axil_awaddr      (tg_axil_awaddr),
        .m_axil_awprot      (tg_axil_awprot),
        .m_axil_wvalid      (tg_axil_wvalid),
        .m_axil_wready      (tg_axil_wready),
        .m_axil_wdata       (tg_axil_wdata),
        .m_axil_wstrb       (tg_axil_wstrb),
        .m_axil_bvalid      (tg_axil_bvalid),
        .m_axil_bready      (tg_axil_bready),
        .m_axil_bresp       (tg_axil_bresp),
        .m_axil_arvalid     (tg_axil_arvalid),
        .m_axil_arready     (tg_axil_arready),
        .m_axil_araddr      (tg_axil_araddr),
        .m_axil_arprot      (tg_axil_arprot),
        .m_axil_rvalid      (tg_axil_rvalid),
        .m_axil_rready      (tg_axil_rready),
        .m_axil_rdata       (tg_axil_rdata),
        .m_axil_rresp       (tg_axil_rresp),

        // AXI4 Master (Data path)
        .m_axi_awid         (s_axi_awid),
        .m_axi_awaddr       (tg_axi_awaddr),
        .m_axi_awlen        (s_axi_awlen),
        .m_axi_awsize       (s_axi_awsize),
        .m_axi_awburst      (s_axi_awburst),
        .m_axi_awlock       (s_axi_awlock),
        .m_axi_awcache      (s_axi_awcache),
        .m_axi_awprot       (s_axi_awprot),
        .m_axi_awqos        (s_axi_awqos),
        .m_axi_awvalid      (s_axi_awvalid),
        .m_axi_awready      (s_axi_awready),
        .m_axi_wdata        (s_axi_wdata),
        .m_axi_wstrb        (s_axi_wstrb),
        .m_axi_wlast        (s_axi_wlast),
        .m_axi_wvalid       (s_axi_wvalid),
        .m_axi_wready       (s_axi_wready),
        .m_axi_bid          (s_axi_bid),
        .m_axi_bresp        (s_axi_bresp),
        .m_axi_bvalid       (s_axi_bvalid),
        .m_axi_bready       (s_axi_bready),
        .m_axi_arid         (s_axi_arid),
        .m_axi_araddr       (tg_axi_araddr),
        .m_axi_arlen        (s_axi_arlen),
        .m_axi_arsize       (s_axi_arsize),
        .m_axi_arburst      (s_axi_arburst),
        .m_axi_arlock       (s_axi_arlock),
        .m_axi_arcache      (s_axi_arcache),
        .m_axi_arprot       (s_axi_arprot),
        .m_axi_arqos        (s_axi_arqos),
        .m_axi_arvalid      (s_axi_arvalid),
        .m_axi_arready      (s_axi_arready),
        .m_axi_rid          (s_axi_rid),
        .m_axi_rdata        (s_axi_rdata),
        .m_axi_rresp        (s_axi_rresp),
        .m_axi_rlast        (s_axi_rlast),
        .m_axi_rvalid       (s_axi_rvalid),
        .m_axi_rready       (s_axi_rready),
        .m_axi_awuser       (s_axi_awuser),
        .m_axi_wuser        (s_axi_wuser),
        .m_axi_buser        (s_axi_buser),
        .m_axi_aruser       (s_axi_aruser),
        .m_axi_ruser        (s_axi_ruser)
    );

    // =========================================================================
    // HyperRAM Memory Controller (from external include file)
    // =========================================================================
    // Radiant's generated dut_inst.v instantiates the IP and connects each of
    // its ports to the net of the same name: the HyperBus ports of this module,
    // and the clock, reset, interrupt and AXI nets declared above.
    `include "dut_inst.v"

//`ifdef debug
    // =========================================================================
    // Debug Signal Assignments (simulation)
    // =========================================================================
    assign dbg_axi_awvalid = s_axi_awvalid;
    assign dbg_axi_awready = s_axi_awready;
    assign dbg_axi_wvalid  = s_axi_wvalid;
    assign dbg_axi_wready  = s_axi_wready;
    assign dbg_axi_bvalid  = s_axi_bvalid;
    assign dbg_axi_arvalid = s_axi_arvalid;
    assign dbg_axi_arready = s_axi_arready;
    assign dbg_axi_rvalid  = s_axi_rvalid;
    assign dbg_axi_rready  = s_axi_rready;
//`endif

    // =========================================================================
    // Read-delay tap training
    // =========================================================================
    // The trainer owns AXI-Lite only. For its pass/fail verdict it RUNS THE
    // TRAFFIC GENERATOR rather than carrying its own burst engine, so it
    // measures exactly what the application measures and there is no second
    // copy of the comparison logic to keep in step. AXI4 therefore stays with
    // the traffic generator and needs no arbitration at all.
    //
    // LANE_SEL / BIT_SEL pick what is trained. Every lane, every DQ.
    //
    // This started as lane 1, bits 1 and 3 -- DQ9 and DQ11 -- the pair the
    // board was first seen failing on. Captured waveforms then put errors on
    // DQ15 and on DQ7 of lane 0 as well, neither of which that selection
    // trained, so a sweep could not have fixed them however well it ran. The
    // trained set has to cover the failing set.
    //
    // All sixteen lines therefore land on ONE common tap. That costs nothing
    // here because every DEFAULT_TAP_L*_D* holds the SAME value -- 48 in the
    // shipped configuration, DEFAULT_TAP, because the "Per-line Default Taps"
    // setting is off -- so there is no per-line skew compensation to overwrite.
    // What matters is that they are uniform, not what the value is: hb_tap_ctl
    // moves lines sharing one default as a single group (nxt_grp is just pend
    // when UNIFORM). Should the defaults ever become per-line, a single sweep
    // like this would flatten them and the trainer would need to sweep each
    // line against its own default instead.
    //
    // RWDS (line 8) is trained together with the DQ lines. The PHY selects
    // the word grouping per burst from the RWDS edge (hb_rwds_obs first_q0),
    // so RWDS and DQ must keep their relative timing: sweeping DQ alone can
    // put RWDS on the other side of a sample instant and mis-group every
    // word. Earlier the line was left out, which was right only while the
    // grouping was fixed and RWDS served drift observation alone.
    wire [5:0] train_lane_sel = 6'b000000;    // 0 = every lane
    wire [8:0] train_bit_sel  = 9'b111111111; // DQ0..DQ7 and RWDS (line 8)

    wire        tr_axil_awvalid, tr_axil_awready, tr_axil_wvalid, tr_axil_wready;
    wire        tr_axil_bvalid,  tr_axil_bready,  tr_axil_arvalid, tr_axil_arready;
    wire        tr_axil_rvalid,  tr_axil_rready;
    wire [31:0] tr_axil_awaddr,  tr_axil_wdata,   tr_axil_araddr,  tr_axil_rdata;
    wire [2:0]  tr_axil_awprot,  tr_axil_arprot;
    wire [3:0]  tr_axil_wstrb;
    wire [1:0]  tr_axil_bresp,   tr_axil_rresp;


    // Debounce the training button on ref_clk_i like the others, then
    // re-synchronise into clk_sys.
    wire train_start_deb;
    eval_debounce #(.SIM(DEBOUNCE_SIM)) u_debounce_train (
        .clk_i (ref_clk_i),
        .pb_i_n(train_start_i), .pb_o_n(train_start_deb)
    );
    // The 2-FF crossing is the library's; train_start_q is an ordinary
    // same-domain delay for the edge detect below, not part of it.
    wire train_start_sync;
    lscc_sync #(.SYNC_STAGE(2), .DEST_RST_MODE("ASYNC"), .RST_INIT(1'b1))
      u_train_start_sync (
        .in_data    (train_start_deb),
        .dest_rst_n (rst_n_sync),
        .dest_clk   (clk_sys),
        .out_data   (train_start_sync)
    );
    reg train_start_q;
    always @(posedge clk_sys or negedge rst_n_sync)
        if (!rst_n_sync) train_start_q <= 1'b1;
        else             train_start_q <= train_start_sync;
    // One pulse on the press edge. A level would relaunch the sweep the instant
    // it finished, because the trainer returns to IDLE with start still held.
    wire train_start_pulse = train_start_q & ~train_start_sync;

    tap_trainer u_tap_trainer (
        .clk_i(clk_sys), .rst_n_i(rst_n_sync),
        .start_i(train_start_pulse),
        .lane_sel_i(train_lane_sel), .bit_sel_i(train_bit_sel),
        .m_axil_awvalid(tr_axil_awvalid), .m_axil_awready(tr_axil_awready),
        .m_axil_awaddr (tr_axil_awaddr),  .m_axil_awprot (tr_axil_awprot),
        .m_axil_wvalid (tr_axil_wvalid),  .m_axil_wready (tr_axil_wready),
        .m_axil_wdata  (tr_axil_wdata),   .m_axil_wstrb  (tr_axil_wstrb),
        .m_axil_bvalid (tr_axil_bvalid),  .m_axil_bready (tr_axil_bready),
        .m_axil_bresp  (tr_axil_bresp),
        .m_axil_arvalid(tr_axil_arvalid), .m_axil_arready(tr_axil_arready),
        .m_axil_araddr (tr_axil_araddr),  .m_axil_arprot (tr_axil_arprot),
        .m_axil_rvalid (tr_axil_rvalid),  .m_axil_rready (tr_axil_rready),
        .m_axil_rdata  (tr_axil_rdata),   .m_axil_rresp  (tr_axil_rresp),
        .tg_start_o(tr_tg_start), .tg_done_i(tg_done_w), .tg_pass_i(tg_pass_w),
        .busy_o(train_busy_w), .done_o(train_done_w), .pass_o(train_pass_w),
        .best_tap_o(train_best_tap_w),
        .win_lo_o(train_win_lo_w), .win_hi_o(train_win_hi_w),
        .win_map_o(train_win_map_w), .bus_err_o(train_bus_err_w)
    );

    // The trainer holds the bus for the whole sweep, so the select never
    // changes mid-transaction.
    axil_mux u_axil_mux (
        .sel_trainer(train_busy_w),
        .a_awvalid(tg_axil_awvalid), .a_awready(tg_axil_awready),
        .a_awaddr (tg_axil_awaddr),  .a_awprot (tg_axil_awprot),
        .a_wvalid (tg_axil_wvalid),  .a_wready (tg_axil_wready),
        .a_wdata  (tg_axil_wdata),   .a_wstrb  (tg_axil_wstrb),
        .a_bvalid (tg_axil_bvalid),  .a_bready (tg_axil_bready),
        .a_bresp  (tg_axil_bresp),
        .a_arvalid(tg_axil_arvalid), .a_arready(tg_axil_arready),
        .a_araddr (tg_axil_araddr),  .a_arprot (tg_axil_arprot),
        .a_rvalid (tg_axil_rvalid),  .a_rready (tg_axil_rready),
        .a_rdata  (tg_axil_rdata),   .a_rresp  (tg_axil_rresp),
        .b_awvalid(tr_axil_awvalid), .b_awready(tr_axil_awready),
        .b_awaddr (tr_axil_awaddr),  .b_awprot (tr_axil_awprot),
        .b_wvalid (tr_axil_wvalid),  .b_wready (tr_axil_wready),
        .b_wdata  (tr_axil_wdata),   .b_wstrb  (tr_axil_wstrb),
        .b_bvalid (tr_axil_bvalid),  .b_bready (tr_axil_bready),
        .b_bresp  (tr_axil_bresp),
        .b_arvalid(tr_axil_arvalid), .b_arready(tr_axil_arready),
        .b_araddr (tr_axil_araddr),  .b_arprot (tr_axil_arprot),
        .b_rvalid (tr_axil_rvalid),  .b_rready (tr_axil_rready),
        .b_rdata  (tr_axil_rdata),   .b_rresp  (tr_axil_rresp),
        .m_awvalid(s_axil_awvalid), .m_awready(s_axil_awready),
        .m_awaddr (s_axil_awaddr),  .m_awprot (s_axil_awprot),
        .m_wvalid (s_axil_wvalid),  .m_wready (s_axil_wready),
        .m_wdata  (s_axil_wdata),   .m_wstrb  (s_axil_wstrb),
        .m_bvalid (s_axil_bvalid),  .m_bready (s_axil_bready),
        .m_bresp  (s_axil_bresp),
        .m_arvalid(s_axil_arvalid), .m_arready(s_axil_arready),
        .m_araddr (s_axil_araddr),  .m_arprot (s_axil_arprot),
        .m_rvalid (s_axil_rvalid),  .m_rready (s_axil_rready),
        .m_rdata  (s_axil_rdata),   .m_rresp  (s_axil_rresp)
    );

    // Active-low LEDs, like every other indicator here. train_pass_o lights
    // only on a window at least MIN_WIDTH wide AND no AXI error in the sweep.
    assign train_done_o = ~train_done_w;
    assign train_pass_o = ~(train_done_w & train_pass_w & ~train_bus_err_w);

    // =========================================================================
    // Board LED outputs (sticky latch for 1-cycle traffic-gen status pulses)
    // =========================================================================
    // The latches are sticky and are armed only by a button press, so a sweep
    // would otherwise write its own history into them: the trainer runs the
    // generator once per tap, and a sweep that works necessarily FAILS at some
    // taps and passes at others -- latching red and green both on, which says
    // nothing about anything. Gate the status inputs off while the trainer owns
    // the generator, and clear the latches when a sweep starts, so these LEDs
    // keep meaning "the last run the operator asked for". The training verdict
    // has its own two LEDs.
    led_out u_led_out (
        .clk_i        (clk_sys),
        .rst_n_i      (rst_n_sync),
        .start_i      (~tg_start_i_deb_sync | train_start_pulse),
        .done_i       (tg_done_w  & ~train_busy_w),
        .pass_i       (tg_pass_w  & ~train_busy_w),
        .error_i      (tg_error_w & ~train_busy_w),
        .dev_id0_i    (hw_dbg_id0_o),
        .dev_id1_i    (hw_dbg_id1_o),
        .dev_id_valid_i(hw_dbg_id_valid_o),
        .done_o       (tg_done_o),
        .pass_o       (tg_pass_o),
        .error_o      (tg_error_o),
        .dev_id0_o    (tg_dev_id0_o),
        .dev_id1_o    (tg_dev_id1_o)
    );

    // =========================================================================
    // Heartbeat LED
    // =========================================================================
    // Blinks tg_hearbeat_o at ~1 Hz (0.5 s HIGH / 0.5 s LOW) directly off the
    // free-running ref_clk_i input, reset by the raw rst_n_i push-button.  A
    // visibly blinking LED confirms the board reference clock is alive/toggling.
    hearbeat_led #(
        .CLK_HZ (SYSBUS_CLOCK_MHZ * 1_000_000)
    ) u_hearbeat_led (
        .clk_i       (ref_clk_i),
        .rst_n_i     (rst_n_i),
        .heartbeat_o (tg_hearbeat_o)
    );

endmodule


// =============================================================================
// Evaluation-board push-button debounce
// =============================================================================
// Kept in this source so adding eval_top.sv to a Radiant project does not also
// require a separately managed debounce.v include. SIM bypasses the long
// hardware counter while preserving the active-low button polarity.
module eval_debounce #(
    parameter integer SIM = 0,
    parameter integer COUNTER_CYCLES = 100_000_000
) (
    input  wire clk_i,
    input  wire pb_i_n,
    output wire pb_o_n
);
    localparam integer COUNTER_WIDTH =
        (COUNTER_CYCLES <= 1) ? 1 : $clog2(COUNTER_CYCLES + 1);

    generate
        if (SIM != 0) begin : g_sim_bypass
            assign pb_o_n = pb_i_n;
        end else begin : g_hw_debounce
            reg [COUNTER_WIDTH-1:0] stable_count = {COUNTER_WIDTH{1'b0}};
            reg pb_debounced = 1'b0;

            // The press is taken asynchronously and the RELEASE is retimed
            // onto two clk_i edges -- an async-assert/sync-release bridge
            // with the button as its own reset, which is exactly what
            // lscc_reset_async is. It is the one synchroniser here that
            // cannot take an external reset: this block debounces the reset
            // button itself, so any reset fed in would be circular.
            wire pb_sync;
            lscc_reset_async #(.SYNC_STAGE(2)) u_pb_sync (
                .src_rst_n  (pb_i_n),
                .dest_clk   (clk_i),
                .dest_rst   (),
                .dest_rst_n (pb_sync)
            );

            always @(posedge clk_i or negedge pb_i_n) begin
                if (!pb_i_n) begin
                    stable_count <= {COUNTER_WIDTH{1'b0}};
                    pb_debounced <= 1'b0;
                end else if (!pb_sync) begin
                    stable_count <= {COUNTER_WIDTH{1'b0}};
                    pb_debounced <= 1'b0;
                end else if (!pb_debounced) begin
                    if (stable_count == COUNTER_CYCLES - 1) begin
                        pb_debounced <= 1'b1;
                    end else begin
                        stable_count <= stable_count + 1'b1;
                    end
                end
            end

            assign pb_o_n = pb_debounced;
        end
    endgenerate
endmodule


// =============================================================================
// Traffic Generator Module
// =============================================================================
// Writes a burst, reads it back and checks it, for each burst of the test.
// Every write and read response is checked as well. The IP carries out INCR
// bursts only and refuses WRAP with SLVERR, so wrap mode expects SLVERR on B
// and on every R beat, and has no data to compare (a refused write leaves
// memory alone and a refused read returns zeros). The other modes expect OKAY.
module traffic_generator #(
    parameter AXI_DATA_WIDTH = 32,
    parameter AXI_ADDR_WIDTH = 32,
    parameter AXI_ID_WIDTH   = 4
)(
    input  wire        clk_i,
    input  wire        rst_n_i,

    // Control Interface
    input  wire        start_i,
    input  wire [1:0]  mode_i,        // 00: linear, 01: wrap (refused, SLVERR), 10: random, 11: data_mask
    input  wire [31:0] base_addr_i,
    input  wire [15:0] burst_len_i,

    // Status
    output reg         done_o,
    output reg         pass_o,
    output reg         error_o,
    output reg  [31:0] error_addr_o,
    output reg  [31:0] error_expected_o,
    output reg  [31:0] error_actual_o,

    // AXI4-Lite Master Interface (Control)
    output reg         m_axil_awvalid,
    input  wire        m_axil_awready,
    output reg  [31:0] m_axil_awaddr,
    output wire [2:0]  m_axil_awprot,
    output reg         m_axil_wvalid,
    input  wire        m_axil_wready,
    output reg  [31:0] m_axil_wdata,
    output wire [3:0]  m_axil_wstrb,
    input  wire        m_axil_bvalid,
    output reg         m_axil_bready,
    input  wire [1:0]  m_axil_bresp,
    output reg         m_axil_arvalid,
    input  wire        m_axil_arready,
    output reg  [31:0] m_axil_araddr,
    output wire [2:0]  m_axil_arprot,
    input  wire        m_axil_rvalid,
    output reg         m_axil_rready,
    input  wire [31:0] m_axil_rdata,
    input  wire [1:0]  m_axil_rresp,

    // AXI4 Master Interface (Data)
    output reg  [AXI_ID_WIDTH-1:0] m_axi_awid,
    output reg  [31:0] m_axi_awaddr,
    output reg  [7:0]  m_axi_awlen,
    output reg  [2:0]  m_axi_awsize,
    output reg  [1:0]  m_axi_awburst,
    output wire        m_axi_awlock,
    output wire [3:0]  m_axi_awcache,
    output wire [2:0]  m_axi_awprot,
    output wire [3:0]  m_axi_awqos,
    output reg         m_axi_awvalid,
    input  wire        m_axi_awready,
    output reg  [31:0] m_axi_wdata,
    output reg  [3:0]  m_axi_wstrb,
    output reg         m_axi_wlast,
    output reg         m_axi_wvalid,
    input  wire        m_axi_wready,
    input  wire [AXI_ID_WIDTH-1:0] m_axi_bid,
    input  wire [1:0]  m_axi_bresp,
    input  wire        m_axi_bvalid,
    output reg         m_axi_bready,
    output reg  [AXI_ID_WIDTH-1:0] m_axi_arid,
    output reg  [31:0] m_axi_araddr,
    output reg  [7:0]  m_axi_arlen,
    output reg  [2:0]  m_axi_arsize,
    output reg  [1:0]  m_axi_arburst,
    output wire        m_axi_arlock,
    output wire [3:0]  m_axi_arcache,
    output wire [2:0]  m_axi_arprot,
    output wire [3:0]  m_axi_arqos,
    output reg         m_axi_arvalid,
    input  wire        m_axi_arready,
    input  wire [AXI_ID_WIDTH-1:0] m_axi_rid,
    input  wire [31:0] m_axi_rdata,
    input  wire [1:0]  m_axi_rresp,
    input  wire        m_axi_rlast,
    input  wire        m_axi_rvalid,
    output reg         m_axi_rready,
    output wire        m_axi_awuser,
    output wire        m_axi_wuser,
    input  wire        m_axi_buser,
    output wire        m_axi_aruser,
    input  wire        m_axi_ruser
);

    // Fixed AXI signals
    assign m_axil_awprot = 3'b000;
    assign m_axil_wstrb  = 4'hF;
    assign m_axil_arprot = 3'b000;
    assign m_axi_awlock  = 1'b0;
    assign m_axi_awcache = 4'h0;
    assign m_axi_awprot  = 3'b000;
    assign m_axi_awqos   = 4'h0;
    assign m_axi_arlock  = 1'b0;
    assign m_axi_arcache = 4'h0;
    assign m_axi_arprot  = 3'b000;
    assign m_axi_arqos   = 4'h0;
    assign m_axi_awuser  = 1'b0;
    assign m_axi_wuser   = 1'b0;
    assign m_axi_aruser  = 1'b0;

    // Mode constants
    localparam MODE_LINEAR    = 2'b00;
    localparam MODE_WRAP      = 2'b01;
    localparam MODE_RANDOM    = 2'b10;
    localparam MODE_DATA_MASK = 2'b11;

    // State machine
    localparam ST_IDLE          = 4'd0;
    localparam ST_INIT          = 4'd1;
    localparam ST_WRITE_ADDR    = 4'd2;
    localparam ST_WRITE_DATA    = 4'd3;
    localparam ST_WRITE_RESP    = 4'd4;
    localparam ST_READ_ADDR     = 4'd5;
    localparam ST_READ_DATA     = 4'd6;
    localparam ST_CHECK         = 4'd7;
    localparam ST_NEXT          = 4'd8;
    localparam ST_DONE          = 4'd9;
    localparam ST_ERROR         = 4'd10;

    reg [3:0]  state, next_state;
    reg [31:0] current_addr;
    reg [15:0] burst_cnt;
    reg [7:0]  beat_cnt;
    reg [31:0] lfsr;  // For random/PRBS data generation
    reg [15:0] total_bursts;
    reg [7:0]  beats_per_burst;

    // LFSR for pseudo-random data generation
    wire [31:0] lfsr_next;
    assign lfsr_next = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};

    // Current beat address calculation (combinational)
    wire [31:0] current_beat_addr;
    assign current_beat_addr = current_addr + {beat_cnt, 2'b00};

    // Next beat address calculation (combinational - for pre-loading next data)
    wire [31:0] next_beat_addr;
    assign next_beat_addr = current_addr + {beat_cnt + 1'b1, 2'b00};

    // Current expected pattern (combinational - for immediate use in comparisons)
    wire [31:0] current_pattern;
    assign current_pattern = gen_pattern(current_beat_addr, mode_i, lfsr);

    // Next beat pattern (combinational - for pre-loading wdata during handshake)
    wire [31:0] next_pattern;
    assign next_pattern = gen_pattern(next_beat_addr, mode_i, lfsr_next);

    // Data pattern generation
    function [31:0] gen_pattern;
        input [31:0] addr;
        input [1:0]  mode;
        input [31:0] lfsr_val;
        begin
            case (mode)
                MODE_LINEAR:    gen_pattern = addr;
                MODE_WRAP:      gen_pattern = {addr[15:0], addr[31:16]};
                MODE_RANDOM:    gen_pattern = lfsr_val;
                MODE_DATA_MASK: gen_pattern = 32'hA5A5_5A5A;
                default:        gen_pattern = addr;
            endcase
        end
    endfunction

    // Burst type based on mode
    wire [1:0] burst_type;
    assign burst_type = (mode_i == MODE_WRAP) ? 2'b10 : 2'b01; // WRAP or INCR

    // The response every B and R beat must carry: SLVERR for the refused WRAP
    // bursts, OKAY otherwise. error_is_resp says whether a failure recorded in
    // error_expected_o/error_actual_o is a response (0 = data).
    localparam [1:0] RESP_OKAY   = 2'b00;
    localparam [1:0] RESP_SLVERR = 2'b10;
    wire [1:0] resp_exp = (mode_i == MODE_WRAP) ? RESP_SLVERR : RESP_OKAY;
    reg        error_is_resp;

    // State machine
    always @(posedge clk_i or negedge rst_n_i) begin
        if (!rst_n_i) begin
            state <= ST_IDLE;
        end else begin
            state <= next_state;
        end
    end

    always @(*) begin
        next_state = state;
        case (state)
            ST_IDLE: begin
                if (start_i) next_state = ST_INIT;
            end
            ST_INIT: begin
                next_state = ST_WRITE_ADDR;
            end
            ST_WRITE_ADDR: begin
                if (m_axi_awvalid && m_axi_awready) next_state = ST_WRITE_DATA;
            end
            ST_WRITE_DATA: begin
                if (m_axi_wvalid && m_axi_wready && m_axi_wlast) next_state = ST_WRITE_RESP;
            end
            ST_WRITE_RESP: begin
                if (m_axi_bvalid && m_axi_bready) next_state = ST_READ_ADDR;
            end
            ST_READ_ADDR: begin
                if (m_axi_arvalid && m_axi_arready) next_state = ST_READ_DATA;
            end
            ST_READ_DATA: begin
                if (m_axi_rvalid && m_axi_rready) begin
                    if (m_axi_rlast) next_state = ST_CHECK;
                end
            end
            ST_CHECK: begin
                if (error_o) next_state = ST_ERROR;
                else next_state = ST_NEXT;
            end
            ST_NEXT: begin
                // burst_len_i is a count, not the last zero-based index.
                if ((burst_cnt + 1'b1) >= total_bursts) next_state = ST_DONE;
                else next_state = ST_WRITE_ADDR;
            end
            ST_DONE: begin
                next_state = ST_IDLE;
            end
            ST_ERROR: begin
                next_state = ST_IDLE;
            end
            default: next_state = ST_IDLE;
        endcase
    end

    // Main control logic
    always @(posedge clk_i or negedge rst_n_i) begin
        if (!rst_n_i) begin
            done_o           <= 1'b0;
            pass_o           <= 1'b0;
            error_o          <= 1'b0;
            error_addr_o     <= 32'h0;
            error_expected_o <= 32'h0;
            error_actual_o   <= 32'h0;
            error_is_resp    <= 1'b0;
            current_addr     <= 32'h0;
            burst_cnt        <= 16'h0;
            beat_cnt         <= 8'h0;
            lfsr             <= 32'hDEAD_BEEF;
            total_bursts     <= 16'h0;
            beats_per_burst  <= 8'h0;

            // AXI4-Lite signals
            m_axil_awvalid <= 1'b0;
            m_axil_awaddr  <= 32'h0;
            m_axil_wvalid  <= 1'b0;
            m_axil_wdata   <= 32'h0;
            m_axil_bready  <= 1'b0;
            m_axil_arvalid <= 1'b0;
            m_axil_araddr  <= 32'h0;
            m_axil_rready  <= 1'b0;

            // AXI4 signals
            m_axi_awid     <= {AXI_ID_WIDTH{1'b0}};
            m_axi_awaddr   <= 32'h0;
            m_axi_awlen    <= 8'h0;
            m_axi_awsize   <= 3'b010; // 4 bytes
            m_axi_awburst  <= 2'b01;  // INCR
            m_axi_awvalid  <= 1'b0;
            m_axi_wdata    <= 32'h0;
            m_axi_wstrb    <= 4'hF;
            m_axi_wlast    <= 1'b0;
            m_axi_wvalid   <= 1'b0;
            m_axi_bready   <= 1'b0;
            m_axi_arid     <= {AXI_ID_WIDTH{1'b0}};
            m_axi_araddr   <= 32'h0;
            m_axi_arlen    <= 8'h0;
            m_axi_arsize   <= 3'b010; // 4 bytes
            m_axi_arburst  <= 2'b01;  // INCR
            m_axi_arvalid  <= 1'b0;
            m_axi_rready   <= 1'b0;
        end else begin
            // Default signal values
            m_axil_bready <= 1'b1;
            m_axil_rready <= 1'b1;
            m_axi_bready  <= 1'b1;
            m_axi_rready  <= 1'b1;

            case (state)
                ST_IDLE: begin
                    done_o  <= 1'b0;
                    pass_o  <= 1'b0;
                    error_o <= 1'b0;
                    error_is_resp <= 1'b0;
                    if (start_i) begin
                        lfsr <= 32'hDEAD_BEEF;
                    end
                end

                ST_INIT: begin
                    current_addr    <= base_addr_i;
                    burst_cnt       <= 16'h0;
                    beat_cnt        <= 8'h0;
                    // A zero request still performs one burst, matching AXI LEN
                    // semantics and the board default.
                    total_bursts    <= (burst_len_i == 0) ? 16'd1 : burst_len_i;
                    beats_per_burst <= 8'd15;  // 16 beats per burst (len = 15)
                end

                ST_WRITE_ADDR: begin
                    // FIX: Reset LFSR at start of each burst so write and read use same sequence
                    lfsr          <= 32'hDEAD_BEEF;
                    m_axi_awvalid <= 1'b1;
                    m_axi_awaddr  <= current_addr;
                    m_axi_awlen   <= beats_per_burst;
                    m_axi_awburst <= burst_type;
                    m_axi_awid    <= burst_cnt[AXI_ID_WIDTH-1:0];
                    beat_cnt      <= 8'h0;
                    // Pre-load beat 0's data - use literal DEADBEEF since lfsr reset is non-blocking
                    m_axi_wdata   <= gen_pattern(current_addr, mode_i, 32'hDEAD_BEEF);
                    // Pre-set wlast for single-beat burst (beats_per_burst = 0)
                    m_axi_wlast   <= (beats_per_burst == 8'd0);

                    if (m_axi_awvalid && m_axi_awready) begin
                        m_axi_awvalid <= 1'b0;
                    end
                end

                ST_WRITE_DATA: begin
                    m_axi_wvalid  <= 1'b1;
                    m_axi_wstrb   <= (mode_i == MODE_DATA_MASK) ? 4'b0101 : 4'hF;
                    // NOTE: wdata is pre-loaded in ST_WRITE_ADDR and during handshakes
                    // Do NOT assign wdata here unconditionally - it would overwrite the pre-loaded value!

                    if (m_axi_wvalid && m_axi_wready) begin
                        // DEBUG: Print write data for random mode
                        if (mode_i == MODE_RANDOM && burst_cnt == 0)
                            $display("[%0t] WRITE beat %0d: wdata=0x%08h lfsr=0x%08h", $time, beat_cnt, m_axi_wdata, lfsr);
                        lfsr <= lfsr_next;

                        if (beat_cnt == beats_per_burst) begin
                            // This IS the last beat - deassert after this handshake
                            m_axi_wvalid <= 1'b0;
                            m_axi_wlast  <= 1'b0;
                            beat_cnt     <= 8'h0;
                        end else begin
                            beat_cnt <= beat_cnt + 1'b1;
                            // Pre-load NEXT beat's data so wdata VALUE is correct on next handshake
                            m_axi_wdata <= next_pattern;
                            // Set wlast if NEXT beat will be the last
                            if ((beat_cnt + 1'b1) == beats_per_burst) begin
                                m_axi_wlast <= 1'b1;
                            end
                        end
                    end
                end

                ST_WRITE_RESP: begin
                    // bready is held high by default; check the response taken.
                    if (m_axi_bvalid && m_axi_bready && (m_axi_bresp !== resp_exp)) begin
                        error_o          <= 1'b1;
                        error_is_resp    <= 1'b1;
                        error_addr_o     <= current_addr;
                        error_expected_o <= {30'h0, resp_exp};
                        error_actual_o   <= {30'h0, m_axi_bresp};
                    end
                end

                ST_READ_ADDR: begin
                    // Reset LFSR for read verification
                    lfsr <= 32'hDEAD_BEEF;

                    m_axi_arvalid <= 1'b1;
                    m_axi_araddr  <= current_addr;
                    m_axi_arlen   <= beats_per_burst;
                    m_axi_arburst <= burst_type;
                    m_axi_arid    <= burst_cnt[AXI_ID_WIDTH-1:0];
                    beat_cnt      <= 8'h0;

                    if (m_axi_arvalid && m_axi_arready) begin
                        m_axi_arvalid <= 1'b0;
                    end
                end

                ST_READ_DATA: begin
                    // Use combinational current_pattern for comparison (no 1-cycle delay)
                    if (m_axi_rvalid && m_axi_rready) begin
                        // DEBUG: Print read data for random mode
                        if (mode_i == MODE_RANDOM && burst_cnt == 0)
                            $display("[%0t] READ  beat %0d: rdata=0x%08h expect=0x%08h lfsr=0x%08h", $time, beat_cnt, m_axi_rdata, current_pattern, lfsr);
                        // Check the response, then the data using the
                        // combinational current_pattern. A refused (wrap)
                        // read carries no data to compare.
                        if (m_axi_rresp !== resp_exp) begin
                            error_o          <= 1'b1;
                            error_is_resp    <= 1'b1;
                            error_addr_o     <= current_beat_addr;
                            error_expected_o <= {30'h0, resp_exp};
                            error_actual_o   <= {30'h0, m_axi_rresp};
                        end else if (mode_i == MODE_WRAP) begin
                            // nothing to compare
                        end else if (mode_i == MODE_DATA_MASK) begin
                            // Only check masked bytes (strobe 0101 = bytes 0 and 2).
                            // Unknown (X/Z) read data must also fail (^x === 1'bx),
                            // otherwise "!=" against X resolves to X and is silently ignored.
                            if ((^{m_axi_rdata[7:0], m_axi_rdata[23:16]} === 1'bx) ||
                                (m_axi_rdata[7:0] != current_pattern[7:0]) ||
                                (m_axi_rdata[23:16] != current_pattern[23:16])) begin
                                error_o          <= 1'b1;
                                error_is_resp    <= 1'b0;
                                error_addr_o     <= current_beat_addr;
                                error_expected_o <= current_pattern;
                                error_actual_o   <= m_axi_rdata;
                            end
                        end else begin
                            if ((^m_axi_rdata === 1'bx) ||
                                (m_axi_rdata != current_pattern)) begin
                                error_o          <= 1'b1;
                                error_is_resp    <= 1'b0;
                                error_addr_o     <= current_beat_addr;
                                error_expected_o <= current_pattern;
                                error_actual_o   <= m_axi_rdata;
                            end
                        end

                        beat_cnt <= beat_cnt + 1'b1;
                        lfsr     <= lfsr_next;
                    end
                end

                ST_CHECK: begin
                    // Error check already done in READ_DATA state
                end

                ST_NEXT: begin
                    burst_cnt    <= burst_cnt + 1'b1;
                    current_addr <= current_addr + ((beats_per_burst + 1) << 2);
                end

                ST_DONE: begin
                    done_o <= 1'b1;
                    pass_o <= ~error_o;
                end

                ST_ERROR: begin
                    done_o <= 1'b1;
                    pass_o <= 1'b0;
                end
            endcase
        end
    end

endmodule


// =============================================================================
// Board LED sticky latch (extends 1-cycle status pulses for human visibility)
// plus Device-ID match indicators.
//
// LEDs are active-low (LOW = drive current = LED bright ON):
//   done_o/pass_o/error_o : sticky-latched traffic-generator status pulses.
//   dev_id0_o/dev_id1_o   : LOW when the captured HyperRAM Device ID matches
//                           the expected value (EXP_DEV_ID0/1) AND the readback
//                           is valid -> green LED bright.  Reset or a wrong ID
//                           holds them HIGH -> LED off.
// Defaults (EXP_DEV_ID0=0x0E76, EXP_DEV_ID1=0x0009) target the s80ks2564
// (HyperRAM 3.0).  Override via parameters for other devices.
// =============================================================================
module led_out #(
    parameter [15:0] EXP_DEV_ID0 = 16'h0E76,
    parameter [15:0] EXP_DEV_ID1 = 16'h0009
) (
    input  wire        clk_i,
    input  wire        rst_n_i,
    input  wire        start_i,
    input  wire        done_i,
    input  wire        pass_i,
    input  wire        error_i,
    input  wire [15:0] dev_id0_i,
    input  wire [15:0] dev_id1_i,
    input  wire        dev_id_valid_i,
    output reg         done_o,
    output reg         pass_o,
    output reg         error_o,
    output reg         dev_id0_o,
    output reg         dev_id1_o
);
    always @(posedge clk_i or negedge rst_n_i) begin
        if (!rst_n_i) begin
            done_o    <= 1'b1;
            pass_o    <= 1'b1;
            error_o   <= 1'b1;
            dev_id0_o <= 1'b1;   // reset -> LED off
            dev_id1_o <= 1'b1;
        end else begin
            if (start_i) begin
                done_o  <= 1'b1;
                pass_o  <= 1'b1;
                error_o <= 1'b1;
            end else begin
                if (done_i)  done_o  <= 1'b0;
                if (pass_i)  pass_o  <= 1'b0;
                if (error_i) error_o <= 1'b0;
            end
            // Device-ID match: LOW (LED bright) only on a valid, matching ID.
            dev_id0_o <= (dev_id_valid_i && (dev_id0_i == EXP_DEV_ID0)) ? 1'b0 : 1'b1;
            dev_id1_o <= (dev_id_valid_i && (dev_id1_i == EXP_DEV_ID1)) ? 1'b0 : 1'b1;
        end
    end
endmodule


// =============================================================================
// pll_core_wrapper -- the one clock source, simulation and hardware alike
// =============================================================================
// Two cores, because the two architectures have no PLL primitive in common:
// Nexus has PLL (and PLLA, the same cell plus a reference-clock monitor) and
// Avant has only PLLC. Their parameter schemes differ as well, so this is a
// choice between whole generated cores, not a remapping of one.
//
// Both are generated for the same contract, which is what lets one wrapper
// stand in front of either:
//   - Input: 125 MHz on clki_i (the board oscillator)
//   - CLKOP:  125 MHz system clock           -> clk_sys_o   -> IP clk_i
//   - CLKOS:  200 MHz HyperBus clock, 0 deg  -> clk_200_o   -> IP hyperbus_clk_i
//   - CLKOS2: 200 MHz HyperBus clock, 270 deg-> clk_200_270_o -> IP hyperbus_clk270_i
//
// Both HyperBus phases must come from the SAME PLL: the IP has none of its own,
// and correlated jitter between the two is what bounds the CK-to-DQ
// relationship the memory sees. Two PLLs would not give that.
module pll_core_wrapper #(
    parameter         FAMILY  = "LFMXO5",
    parameter integer REF_MHZ = 125,
    parameter integer SYS_MHZ = 125,
    parameter integer HB_MHZ  = 200
) (
    input  wire ref_clk_i,
    input  wire rst_n_i,
    output wire clk_sys_o,
    output wire clk_200_o,
    output wire clk_200_270_o,
    output wire lock_o
);
    // hb_pll picks the primitive from FAMILY and works the divider and phase
    // settings out from the frequencies, so a different HyperBus clock is a
    // parameter change here rather than a regenerated core. It refuses, at
    // elaboration, any frequency the PLL cannot actually make.
    hb_pll #(
        .FAMILY  (FAMILY),
        .REF_MHZ (REF_MHZ),
        .SYS_MHZ (SYS_MHZ),
        .HB_MHZ  (HB_MHZ)
    ) u_hb_pll (
        .ref_clk_i   (ref_clk_i),
        .rst_n_i     (rst_n_i),
        .clk_sys_o   (clk_sys_o),
        .clk_hb_o    (clk_200_o),
        .clk_hb270_o (clk_200_270_o),
        .lock_o      (lock_o)
    );

endmodule

// =============================================================================
// hearbeat_led -- 1 Hz LED heartbeat generator
// =============================================================================
// Free-running counter clocked by clk_i (the board ref_clk_i).  heartbeat_o
// toggles every CLK_HZ/2 cycles, giving 0.5 s HIGH / 0.5 s LOW (1 Hz blink).
// Reset is the active-low rst_n_i push-button (asynchronous assert).  CLK_HZ
// defaults to the 125 MHz J10NX oscillator; override for a different ref clock.
// =============================================================================
module hearbeat_led #(
    parameter CLK_HZ = 125_000_000
) (
    input  wire clk_i,
    input  wire rst_n_i,
    output reg  heartbeat_o
);
    localparam [31:0] HALF_PERIOD = CLK_HZ / 2;   // clk_i cycles per 0.5 s

    reg [31:0] cnt;

    always @(posedge clk_i or negedge rst_n_i) begin
        if (!rst_n_i) begin
            cnt         <= 32'd0;
            heartbeat_o <= 1'b0;
        end else if (cnt >= (HALF_PERIOD - 1)) begin
            cnt         <= 32'd0;
            heartbeat_o <= ~heartbeat_o;
        end else begin
            cnt         <= cnt + 32'd1;
        end
    end
endmodule

// =============================================================================
// AXI-Lite 2:1 arbiter -- traffic generator and tap trainer
// =============================================================================
// Only the AXI-LITE port is shared. The trainer never touches the AXI4 data
// path: it gets its pass/fail verdict by running the traffic generator, which
// already owns AXI4 and already knows how to write a burst, read it back and
// compare it. Re-implementing that inside the trainer would mean a second,
// less-tested copy of the thing being measured.
//
// Ownership is not negotiated. `sel_trainer` is held for the whole training
// run, so there is no mid-transaction switch to get wrong.
//
// Master A cannot in fact stall: the traffic generator asserts AWVALID and
// ARVALID nowhere outside its reset branch, so it issues no AXI-Lite traffic at
// all and holding its readies low costs it nothing. The arbiter is here so that
// giving the generator a control path later cannot quietly collide with the
// trainer -- not because the two contend today.
// =============================================================================
module axil_mux (
    input  wire        sel_trainer,   // 1 = trainer drives, 0 = traffic generator

    // --- master A: traffic generator -----------------------------------------
    input  wire        a_awvalid, output wire        a_awready,
    input  wire [31:0] a_awaddr,  input  wire [2:0]  a_awprot,
    input  wire        a_wvalid,  output wire        a_wready,
    input  wire [31:0] a_wdata,   input  wire [3:0]  a_wstrb,
    output wire        a_bvalid,  input  wire        a_bready,
    output wire [1:0]  a_bresp,
    input  wire        a_arvalid, output wire        a_arready,
    input  wire [31:0] a_araddr,  input  wire [2:0]  a_arprot,
    output wire        a_rvalid,  input  wire        a_rready,
    output wire [31:0] a_rdata,   output wire [1:0]  a_rresp,

    // --- master B: tap trainer ------------------------------------------------
    input  wire        b_awvalid, output wire        b_awready,
    input  wire [31:0] b_awaddr,  input  wire [2:0]  b_awprot,
    input  wire        b_wvalid,  output wire        b_wready,
    input  wire [31:0] b_wdata,   input  wire [3:0]  b_wstrb,
    output wire        b_bvalid,  input  wire        b_bready,
    output wire [1:0]  b_bresp,
    input  wire        b_arvalid, output wire        b_arready,
    input  wire [31:0] b_araddr,  input  wire [2:0]  b_arprot,
    output wire        b_rvalid,  input  wire        b_rready,
    output wire [31:0] b_rdata,   output wire [1:0]  b_rresp,

    // --- to the IP -------------------------------------------------------------
    output wire        m_awvalid, input  wire        m_awready,
    output wire [31:0] m_awaddr,  output wire [2:0]  m_awprot,
    output wire        m_wvalid,  input  wire        m_wready,
    output wire [31:0] m_wdata,   output wire [3:0]  m_wstrb,
    input  wire        m_bvalid,  output wire        m_bready,
    input  wire [1:0]  m_bresp,
    output wire        m_arvalid, input  wire        m_arready,
    output wire [31:0] m_araddr,  output wire [2:0]  m_arprot,
    input  wire        m_rvalid,  output wire        m_rready,
    input  wire [31:0] m_rdata,   input  wire [1:0]  m_rresp
);
    assign m_awvalid = sel_trainer ? b_awvalid : a_awvalid;
    assign m_awaddr  = sel_trainer ? b_awaddr  : a_awaddr;
    assign m_awprot  = sel_trainer ? b_awprot  : a_awprot;
    assign m_wvalid  = sel_trainer ? b_wvalid  : a_wvalid;
    assign m_wdata   = sel_trainer ? b_wdata   : a_wdata;
    assign m_wstrb   = sel_trainer ? b_wstrb   : a_wstrb;
    assign m_bready  = sel_trainer ? b_bready  : a_bready;
    assign m_arvalid = sel_trainer ? b_arvalid : a_arvalid;
    assign m_araddr  = sel_trainer ? b_araddr  : a_araddr;
    assign m_arprot  = sel_trainer ? b_arprot  : a_arprot;
    assign m_rready  = sel_trainer ? b_rready  : a_rready;

    // Readies and responses are steered to the owner and held low for the other
    // master, so an unselected master simply stalls rather than seeing a
    // handshake that was not its own.
    assign a_awready = sel_trainer ? 1'b0 : m_awready;
    assign a_wready  = sel_trainer ? 1'b0 : m_wready;
    assign a_bvalid  = sel_trainer ? 1'b0 : m_bvalid;
    assign a_arready = sel_trainer ? 1'b0 : m_arready;
    assign a_rvalid  = sel_trainer ? 1'b0 : m_rvalid;
    assign a_bresp   = m_bresp;
    assign a_rdata   = m_rdata;
    assign a_rresp   = m_rresp;

    assign b_awready = sel_trainer ? m_awready : 1'b0;
    assign b_wready  = sel_trainer ? m_wready  : 1'b0;
    assign b_bvalid  = sel_trainer ? m_bvalid  : 1'b0;
    assign b_arready = sel_trainer ? m_arready : 1'b0;
    assign b_rvalid  = sel_trainer ? m_rvalid  : 1'b0;
    assign b_bresp   = m_bresp;
    assign b_rdata   = m_rdata;
    assign b_rresp   = m_rresp;
endmodule


// =============================================================================
// tap_trainer -- read-delay tap sweep, window map, centre
// =============================================================================
// WHAT IT DOES
//
// For one (lane, bit) selection it walks the delay tap across its range, runs
// the traffic generator's pattern test at each stop, and records pass/fail.
// It then picks the CENTRE of the widest passing run and leaves the tap there.
//
// WHY CENTRE RATHER THAN FIRST PASS
//
// Stopping at the first tap that passes leaves the sample point on the EDGE of
// the data eye, which is the worst place to sit: it is one temperature or
// voltage step away from failing, and that is exactly how an intermittent
// two-bit read error presents. The centre of the window is the only choice with
// margin on both sides, and the window WIDTH is itself the measurement worth
// having -- a design that passes over two taps is marginal even though it
// "passed".
//
// WHY EACH TAP IS TESTED MORE THAN ONCE
//
// Near the edge of the eye a single read is close to a coin flip. RETRIES runs
// must ALL pass before a tap is called good, so one lucky read cannot widen the
// window. This is why the sweep is slow, and it is not worth optimising away.
//
// HOW PASS/FAIL IS OBTAINED
//
// By running the existing traffic generator, not by re-implementing a burst
// test. The trainer pulses tg_start_o, waits for tg_done_i, and reads
// tg_pass_i. It therefore measures exactly what the application measures.
//
// WHAT IT DOES NOT DO
//
// It trains ONE (lane, bit) selection per run. Sweeping every lane and bit is a
// loop around this block, left to software or to a wrapper, because the useful
// grouping depends on what you are chasing -- a suspected pair of lanes is a
// different sweep from a full bus characterisation.
// =============================================================================
module tap_trainer #(
    parameter [9:0]  TAP_LO     = 10'd0,    // first tap tried
    parameter [9:0]  TAP_HI     = 10'd124,  // last tap tried
    parameter [9:0]  TAP_STEP   = 10'd4,    // stride; 32 points over 0..124
    // Derived, so TAP_HI actually bounds the sweep. Left as a free parameter it
    // was dead: the sweep ran N_POINTS steps of TAP_STEP from TAP_LO and never
    // looked at TAP_HI, so raising TAP_HI changed nothing and the two could
    // disagree silently.
    parameter integer N_POINTS  = ((TAP_HI - TAP_LO) / TAP_STEP) + 1,
    parameter integer RETRIES   = 2,        // consecutive passes required per tap
    parameter integer MIN_WIDTH = 3         // narrower than this is reported a fail
) (
    input  wire        clk_i,
    input  wire        rst_n_i,

    // Control
    input  wire        start_i,       // one pulse begins a sweep
    input  wire [5:0]  lane_sel_i,    // TTAP[30:25]; 0 = all lanes
    input  wire [8:0]  bit_sel_i,     // TTAP[24:16]; DQ0..7, RWDS = 8

    // AXI4-Lite master -- TTAP / TSTAT only
    output reg         m_axil_awvalid, input  wire m_axil_awready,
    output reg  [31:0] m_axil_awaddr,  output wire [2:0] m_axil_awprot,
    output reg         m_axil_wvalid,  input  wire m_axil_wready,
    output reg  [31:0] m_axil_wdata,   output wire [3:0] m_axil_wstrb,
    input  wire        m_axil_bvalid,  output wire m_axil_bready,
    input  wire [1:0]  m_axil_bresp,
    output reg         m_axil_arvalid, input  wire m_axil_arready,
    output reg  [31:0] m_axil_araddr,  output wire [2:0] m_axil_arprot,
    input  wire        m_axil_rvalid,  output wire m_axil_rready,
    input  wire [31:0] m_axil_rdata,   input  wire [1:0] m_axil_rresp,

    // Traffic generator, used as the pass/fail oracle
    output reg         tg_start_o,
    input  wire        tg_done_i,
    input  wire        tg_pass_i,

    // Results
    output reg         busy_o,
    output reg         done_o,
    output reg         pass_o,        // a window at least MIN_WIDTH wide was found
    output reg  [9:0]  best_tap_o,    // centre of that window
    output reg  [9:0]  win_lo_o,      // its first tap
    output reg  [9:0]  win_hi_o,      // its last tap
    output reg  [N_POINTS-1:0] win_map_o,  // 1 = that tap passed
    output reg         bus_err_o      // an AXI-Lite access returned non-OKAY
);
    // Byte addresses. TTAP is word index 9 (4'b1001), TSTAT the next word.
    localparam [31:0] ADDR_TTAP  = 32'h0000_0024;
    localparam [31:0] ADDR_TSTAT = 32'h0000_0028;

    // TSTAT layout, from axil_if.v's read mux:
    //   {16'b0, cflag, 2'b0, tap_current[9:0], at_limit, done, busy}
    localparam integer TSTAT_BUSY = 0;
    localparam integer TSTAT_DONE = 1;

    // The final move to the centre reuses the sweep's own write and poll path:
    // `applying` already decides what follows the poll, so a second copy of the
    // write states bought nothing but a second copy of their bugs.
    localparam [3:0] S_IDLE     = 4'd0,
                     S_TAP_REQ  = 4'd1,   // raise the TTAP write request
                     S_TAP_AW   = 4'd2,   // hold it until both channels take it
                     S_TAP_B    = 4'd3,   // take its response
                     S_POLL_AR  = 4'd4,   // read TSTAT
                     S_POLL_R   = 4'd5,   // ... and test DONE & !BUSY
                     S_TG_GO    = 4'd6,   // pulse the traffic generator
                     S_TG_CLR   = 4'd7,   // wait for it to drop done
                     S_TG_WAIT  = 4'd8,   // wait for it to raise done
                     S_NEXT     = 4'd9,   // record, advance or finish
                     S_SCAN     = 4'd10,  // walk the map for the widest run
                     S_DONE     = 4'd11;

    reg [3:0]  state;
    reg [9:0]  tap;                      // tap under test
    reg [15:0] pt;                       // index into win_map_o
    reg [7:0]  tries;                    // retries remaining at this tap
    reg        tap_ok;                   // every retry so far has passed
    reg        applying;                 // the final move, not a sweep step

    // Window scan state
    reg [15:0] scan_i, run_start, run_len, best_start, best_len;

    assign m_axil_awprot = 3'b000;
    assign m_axil_arprot = 3'b000;
    assign m_axil_wstrb  = 4'hF;
    assign m_axil_bready = 1'b1;
    assign m_axil_rready = 1'b1;

    // TTAP command word: GO | lane | bit | target
    function [31:0] ttap_word;
        input [9:0] target;
        input [5:0] lane;
        input [8:0] bits;
        begin
            ttap_word = {1'b1, lane, bits, 6'b0, target};
        end
    endfunction

    always @(posedge clk_i or negedge rst_n_i) begin
        if (!rst_n_i) begin
            state          <= S_IDLE;
            m_axil_awvalid <= 1'b0;  m_axil_wvalid <= 1'b0;
            m_axil_arvalid <= 1'b0;
            m_axil_awaddr  <= 32'h0; m_axil_wdata  <= 32'h0;
            m_axil_araddr  <= 32'h0;
            tg_start_o     <= 1'b0;
            busy_o         <= 1'b0;  done_o   <= 1'b0;  pass_o <= 1'b0;
            best_tap_o     <= TAP_LO; win_lo_o <= 10'd0; win_hi_o <= 10'd0;
            win_map_o      <= {N_POINTS{1'b0}};
            bus_err_o      <= 1'b0;
            tap <= TAP_LO; pt <= 16'd0; tries <= 8'd0; tap_ok <= 1'b0;
            applying <= 1'b0;
            scan_i <= 16'd0; run_start <= 16'd0; run_len <= 16'd0;
            best_start <= 16'd0; best_len <= 16'd0;
        end else begin
            tg_start_o <= 1'b0;                     // one-cycle pulse by default

            case (state)
            // -----------------------------------------------------------------
            S_IDLE: begin
                if (start_i) begin
                    busy_o <= 1'b1; done_o <= 1'b0; pass_o <= 1'b0;
                    bus_err_o <= 1'b0;
                    win_map_o <= {N_POINTS{1'b0}};
                    tap <= TAP_LO; pt <= 16'd0;
                    tries <= RETRIES[7:0]; tap_ok <= 1'b1;
                    applying <= 1'b0;
                    state <= S_TAP_REQ;
                end
            end

            // ---- move the delay cell to `tap` --------------------------------
            // Raising the request and waiting for it are SEPARATE states on
            // purpose. Done in one state, the exit test reads the valids as
            // they were before this cycle's non-blocking updates: on the entry
            // cycle both are still low, the test passes immediately, and the
            // state is left on the very cycle the valids go high. Nothing
            // downstream drives them low again, so they stay asserted through
            // the response and the whole TSTAT poll -- and the slave re-pulses
            // AWREADY/WREADY whenever both are high, so a single intended
            // command becomes a stream of TTAP writes. Each one that lands
            // after the engine goes idle starts another move, which clears
            // DONE again, so the poll can also fail to terminate.
            S_TAP_REQ: begin
                m_axil_awaddr  <= ADDR_TTAP;
                m_axil_wdata   <= ttap_word(tap, lane_sel_i, bit_sel_i);
                m_axil_awvalid <= 1'b1;
                m_axil_wvalid  <= 1'b1;
                state          <= S_TAP_AW;
            end
            // Each valid drops on its own handshake; the exit test asks what is
            // still outstanding AFTER this cycle, so it cannot fire early.
            S_TAP_AW: begin
                if (m_axil_awvalid && m_axil_awready) m_axil_awvalid <= 1'b0;
                if (m_axil_wvalid  && m_axil_wready ) m_axil_wvalid  <= 1'b0;
                if ((!m_axil_awvalid || m_axil_awready) &&
                    (!m_axil_wvalid  || m_axil_wready )) state <= S_TAP_B;
            end
            S_TAP_B: if (m_axil_bvalid) begin
                // A refused TTAP (GO while the engine is busy) answers SLVERR.
                // Recording it is the difference between "this tap failed" and
                // "the move never happened".
                if (m_axil_bresp != 2'b00) bus_err_o <= 1'b1;
                state <= S_POLL_AR;
            end

            // ---- wait for the move to complete -------------------------------
            S_POLL_AR: begin
                m_axil_araddr  <= ADDR_TSTAT;
                m_axil_arvalid <= 1'b1;
                if (m_axil_arvalid && m_axil_arready) begin
                    m_axil_arvalid <= 1'b0;
                    state <= S_POLL_R;
                end
            end
            S_POLL_R: if (m_axil_rvalid) begin
                if (m_axil_rresp != 2'b00) bus_err_o <= 1'b1;
                if (m_axil_rdata[TSTAT_DONE] && !m_axil_rdata[TSTAT_BUSY])
                    state <= applying ? S_DONE : S_TG_GO;
                else
                    state <= S_POLL_AR;          // still moving -- poll again
            end

            // ---- run the pattern test at this tap ----------------------------
            S_TG_GO:  begin tg_start_o <= 1'b1; state <= S_TG_CLR; end
            S_TG_CLR: if (!tg_done_i) state <= S_TG_WAIT;   // run has begun
            S_TG_WAIT: if (tg_done_i) begin
                if (!tg_pass_i) tap_ok <= 1'b0;
                state <= S_NEXT;
            end

            // ---- record and advance ------------------------------------------
            S_NEXT: begin
                if (tries > 8'd1 && tap_ok) begin
                    tries <= tries - 8'd1;       // same tap, run it again
                    state <= S_TG_GO;
                end else begin
                    win_map_o[pt] <= tap_ok;
                    tries  <= RETRIES[7:0];
                    tap_ok <= 1'b1;
                    if (pt == N_POINTS-1) begin
                        scan_i <= 16'd0; run_len <= 16'd0; run_start <= 16'd0;
                        best_len <= 16'd0; best_start <= 16'd0;
                        state <= S_SCAN;
                    end else begin
                        pt  <= pt + 16'd1;
                        tap <= tap + TAP_STEP;
                        state <= S_TAP_REQ;
                    end
                end
            end

            // ---- find the widest passing run ---------------------------------
            // One point per cycle: cheap, and the sweep itself dwarfs it.
            S_SCAN: begin
                if (scan_i == N_POINTS) begin
                    if (best_len >= MIN_WIDTH[15:0]) begin
                        pass_o     <= 1'b1;
                        win_lo_o   <= TAP_LO + (best_start[9:0]                  * TAP_STEP);
                        win_hi_o   <= TAP_LO + ((best_start[9:0]+best_len[9:0]-1)* TAP_STEP);
                        // (len-1)/2, not len/2: the centre of a run of len
                        // points spans indices 0..len-1, so len/2 sits half a
                        // step above centre on every even-length window and
                        // lands outside a 2-wide one. Odd lengths are exact.
                        best_tap_o <= TAP_LO +
                                      ((best_start[9:0] + ((best_len[9:0]-10'd1) >> 1)) * TAP_STEP);
                        applying   <= 1'b1;
                        tap        <= TAP_LO +
                                      ((best_start[9:0] + ((best_len[9:0]-10'd1) >> 1)) * TAP_STEP);
                        state      <= S_TAP_REQ;
                    end else begin
                        // No usable window. Leave the cell where the sweep left
                        // it rather than pretending a centre exists.
                        pass_o <= 1'b0;
                        state  <= S_DONE;
                    end
                end else begin
                    if (win_map_o[scan_i]) begin
                        if (run_len == 16'd0) run_start <= scan_i;
                        run_len <= run_len + 16'd1;
                        if (run_len + 16'd1 > best_len) begin
                            best_len   <= run_len + 16'd1;
                            best_start <= (run_len == 16'd0) ? scan_i : run_start;
                        end
                    end else begin
                        run_len <= 16'd0;
                    end
                    scan_i <= scan_i + 16'd1;
                end
            end

            S_DONE: begin
                busy_o <= 1'b0;
                done_o <= 1'b1;
                state  <= S_IDLE;
            end
            default: state <= S_IDLE;
            endcase
        end
    end
endmodule
