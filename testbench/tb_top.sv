// -----------------------------------------------------------------------------
//   Copyright (c) 2025 by Lattice Semiconductor Corporation
//   ALL RIGHTS RESERVED
//   Subject to Lattice's Software License Agreement
// -----------------------------------------------------------------------------
// Testbench for the HyperRAM Memory Controller Eval Design
// =============================================================================

`timescale 1ps/1ps
// The geometry comes from the generated dut_params.v: one x8 device, two x8
// devices, or one x16 device. The memory is the s27ks0641 (x8, 64 Mbit) in
// every case; x16 is built from two of them, one per byte lane (see the
// HyperRAM Model Instantiation below).
`define SIMULATION
`define RTL_SIM

// Test 8 can cross-check the latency code against the value the DEVICE latched,
// by reading the latency field of the memory model's configuration register 0
// (Config_reg_0[7:4]). Not BurstDelay: that is the model's countdown, reloaded
// from CR0 at every command and run down to 0 by the latency, so once the bus
// is idle it reads 0 whatever the code. That is a hierarchical reference into a
// third-party model, so it is opt-in:
//
//   +define+HB_MEM_HAS_CR0
//
// Leave it undefined and the check reports as skipped; the rest of Test 8 still
// runs from the controller-side probe. It must be a `define rather than a
// run-time if, because a hierarchical name is resolved at ELABORATION -- an
// unreachable `if` around it still fails the build with
//   (vopt-7063) Failed to find 'Config_reg_0' in hierarchical name ...
//
// The model shipped in this directory is a 125-line PLACEHOLDER with no
// internals (the real one is removed for licensing), so with it this define
// MUST stay off. The full Spansion model, which does declare Config_reg_0, is in
// misc/s27ks0641.v -- compile that instead to enable the check.
//`define HB_MEM_HAS_CR0

// Include external models (before module declaration). sim.do compiles the
// model on its own instead, so that it can take +delay_mode_zero (see the
// memory model timing notes there), and says so with TB_TOP_MODEL_COMPILED.
`ifndef TB_TOP_MODEL_COMPILED
`include "s27ks0641.v"
`endif

// =============================================================================
// Controller probe -- white-box diagnostics with no hierarchical path
// =============================================================================
// Nothing in this testbench may name an instance inside the IP. Radiant IPGEN
// renames every module in the generated netlist to <ip_instance>_ipgen_<module>
// and derives the wrapper instance name from the IP name too, so both halves of
// a path like u_dut.u_mem.hyperram_mc_inst.controller change whenever the IP
// instance is renamed.
//
// The diagnostics below therefore attach with `bind`, which matches on the
// module type alone, and publish through this package, so the testbench reads
// them without spelling out a path. Opt in by naming the controller module:
//
//   +define+HB_CTRL_TYPE=hyperbus_controller            RTL compiled directly
//   +define+HB_CTRL_TYPE=mem_ipgen_hyperbus_controller  IP instance named "mem"
//
// Left undefined, no bind is emitted and the suite still runs: the pass/fail
// checks are all observable outside the IP, and the internal ones report as
// skipped rather than failing against a module name that does not exist.
package hb_probe_pkg;
    bit       present;        // the probe is bound and running
    bit [3:0] latency;
    bit [7:0] rd_win_start;
    bit       ms_seen_6;
    bit       ms_seen_4;
    bit       ms_seen_3;
endpackage

// Which delay LINES a tap command actually moved. hb_tap_ctl drives one move
// bit per line (DQ0..7 and RWDS), so this is the only place the per-DQ
// addressing is visible -- the IP tracks one tap per LANE, not per line, so
// tap_current cannot show it.
//
// EVERY LANE'S ENGINE ORs INTO THE SAME FIELD, so read what follows before
// trusting it. The per-lane passes command one lane at a time, where the OR has
// a single contributor and means exactly what it says. The shipped-selects pass
// uses LANE_SEL = 0 and runs both lanes together, where it does not: lane 0
// moving lines 0..3 while lane 1 moved 4..7 would OR to the same value as both
// moving all eight. That is sound there only because one TTAP write fans out to
// identical engines carrying the same BIT_SEL, so the lanes cannot diverge.
// A future test that gives two lanes DIFFERENT line sets would need this field
// split per lane, which means giving the probe a lane index.
package hb_tap_pkg;
    bit       present;
    bit [8:0] move_seen;   // sticky; the test clears it before each sweep
endpackage

// The same arrangement for hyperram_mc itself. Test 9 needs the per-lane read
// delay taps, which live in the IP's top module and nowhere on its pins: a
// hierarchical path would name an IP instance and break the rule above.
package hb_mc_pkg;
    bit        present;           // the probe is bound and running
    bit [19:0] tap_current_lane;  // lane n at [n*10 +: 10]; LANE_N is 1 or 2
endpackage


module tb_top;

    // =========================================================================
    // DUT Parameters (from IP generation - dynamic per configuration)
    // =========================================================================
    `include "dut_params.v"

    // =========================================================================
    // Testbench Parameters
    // =========================================================================
    parameter real CLK_PERIOD_PS = 1_000_000.0 / SYSBUS_CLOCK_MHZ;

    // Test configuration
    parameter TEST_BASE_ADDR   = 32'h0000_0000;
    parameter TEST_BURST_LEN   = 16'd16;  // Number of bursts to test

    // -------------------------------------------------------------------------
    // Device ID read test (Test 7) - BFM timing / expected values
    // -------------------------------------------------------------------------
    // 20 ns CK period for the register-read BFM: comfortably slower than the
    // model's ~5 ns output delays, so read data/RWDS are stable when sampled.
    localparam integer TCK_ID   = 20000;   // ps
    localparam integer THALF_ID = TCK_ID/2;

    localparam [15:0] EXP_ID0 = 16'h1FF1;  // s27ks0641 ID_Register_0
    localparam [15:0] EXP_ID1 = 16'h0000;  // s27ks0641 ID_Register_1

    // Memory models: one per x8 device, or one per byte lane of the x16
    // device. MEM_DENSITY is the memory they make up per device, in Mbit.
    localparam integer MEM_NUM     = (DQ_IO_NUM == 16) ? 2 : HYPERRAM_NUM;
    localparam integer MEM_DENSITY = (DQ_IO_NUM == 16) ? 128 : 64;

    // =========================================================================
    // Signals
    // =========================================================================

    // Clock and Reset
    reg         ref_clk_i;
    reg         rst_n_i;

    // HyperRAM Interface, as eval_top and the IP name and size it
    wire [HYPERRAM_NUM-1:0]           hyperbus_clk_o;
    wire [HYPERRAM_NUM-1:0]           hyperbus_clkn_o;
    wire [HYPERRAM_NUM-1:0]           hyperbus_csn_o;
    wire [HYPERRAM_NUM-1:0]           hyperbus_resetn_o;
    wire [RWDS_IO_NUM-1:0]            hyperbus_rwds_io;
    wire [HYPERRAM_NUM*DQ_IO_NUM-1:0] hyperbus_dq_io;

    // Traffic Generator Control
    reg         tg_start_i;
    reg  [1:0]  tg_mode_i;
    reg  [31:0] tg_base_addr_i;
    reg  [15:0] tg_burst_len_i;

    // Status and Debug
    wire        tg_done_o;
    wire        tg_pass_o;
    wire        tg_error_o;
    wire        led_rst_n;
    wire        tg_dev_id0_o;
    wire        tg_dev_id1_o;
    wire        tg_hearbeat_o;

    // Tap training (Test 9). train_start_i is a push button, active low like
    // the others; the two outputs are active-low LEDs.
    reg         train_start_i;
    wire        train_done_o;
    wire        train_pass_o;

    // Debug signals
    wire        dbg_axi_awvalid;
    wire        dbg_axi_awready;
    wire        dbg_axi_wvalid;
    wire        dbg_axi_wready;
    wire        dbg_axi_bvalid;
    wire        dbg_axi_arvalid;
    wire        dbg_axi_arready;
    wire        dbg_axi_rvalid;
    wire        dbg_axi_rready;

    // Test control
    integer test_count;
    integer pass_count;
    integer fail_count;
    reg [31:0] sim_timeout;

    // Device ID BFM host-drive registers (Test 7).  These are FORCEd onto the
    // shared HyperBus nets only while the controller is idle (after Test 6).
    reg        id_ck;
    reg        id_ckn;
    reg        id_csn;
    reg [15:0] id_dq;

    // Fail at time zero on a geometry the IP does not offer, rather than run a
    // plausible-looking simulation with a lane left unconnected.
    initial begin
        if (!((DQ_IO_NUM == 8 && (HYPERRAM_NUM == 1 || HYPERRAM_NUM == 2)) ||
              (DQ_IO_NUM == 16 && HYPERRAM_NUM == 1)))
            $fatal(1, "tb_top: HYPERRAM_NUM=%0d with DQ_IO_NUM=%0d is not a geometry the IP offers",
                   HYPERRAM_NUM, DQ_IO_NUM);
        if (RWDS_IO_NUM != MEM_NUM)
            $fatal(1, "tb_top: RWDS_IO_NUM=%0d, but this geometry has %0d RWDS pins",
                   RWDS_IO_NUM, MEM_NUM);
        if (HYPERRAM_DENSITY != MEM_DENSITY)
            $display("tb_top: NOTE the IP is set for %0d Mbit per device and the models make %0d; the tests stay within the first 64 KB, which both cover.",
                     HYPERRAM_DENSITY, MEM_DENSITY);
    end

    // =========================================================================
    // Clock Generation
    // =========================================================================
    initial begin
        ref_clk_i = 1'b0;
        forever #(CLK_PERIOD_PS/2) ref_clk_i = ~ref_clk_i;
    end

    ///////////////////// GSR /////////////////////
    reg gsr_clk;
    initial begin
        gsr_clk = 0;
        forever gsr_clk = #2500 ~gsr_clk; // 200MHz
    end

    GSR GSR_INST (.GSR_N(1'b1), .CLK(gsr_clk));
    ///////////////////// END OF GSR ////////////

    // =========================================================================
    // DUT Instantiation
    // Note: eval_top uses localparams from dut_params.v (dynamic per IP config)
    // =========================================================================
    // SIM = 1 bypasses the push-button debounce and takes the traffic
    // generator's arguments from the ports below. It is a parameter rather than
    // a `define so that it reaches eval_top in every flow, including Radiant's
    // Simulation Wizard, which compiles eval_top.sv before this file and so
    // never sees a `define made here.
    eval_top #(
        .SIM (1)
    ) u_dut (
        // System Clock and Reset
        .ref_clk_i              (ref_clk_i),
        .rst_n_i                (rst_n_i),

        // HyperRAM Interface
        .hyperbus_clk_o         (hyperbus_clk_o),
        .hyperbus_clkn_o        (hyperbus_clkn_o),
        .hyperbus_csn_o         (hyperbus_csn_o),
        .hyperbus_resetn_o      (hyperbus_resetn_o),
        .hyperbus_rwds_io       (hyperbus_rwds_io),
        .hyperbus_dq_io         (hyperbus_dq_io),

        // Traffic Generator Control
        .tg_start_i             (tg_start_i),
        .tg_mode_i              (tg_mode_i),
        .tg_base_addr_i         (tg_base_addr_i),
        .tg_burst_len_i         (tg_burst_len_i),

        // Status and Debug
        .tg_done_o              (tg_done_o),
        .tg_pass_o              (tg_pass_o),
        .tg_error_o             (tg_error_o),

        .dbg_axi_awvalid        (dbg_axi_awvalid),
        .dbg_axi_awready        (dbg_axi_awready),
        .dbg_axi_wvalid         (dbg_axi_wvalid),
        .dbg_axi_wready         (dbg_axi_wready),
        .dbg_axi_bvalid         (dbg_axi_bvalid),
        .dbg_axi_arvalid        (dbg_axi_arvalid),
        .dbg_axi_arready        (dbg_axi_arready),
        .dbg_axi_rvalid         (dbg_axi_rvalid),
        .dbg_axi_rready         (dbg_axi_rready),

        .led_rst_n              (led_rst_n),
        .tg_dev_id0_o           (tg_dev_id0_o),
        .tg_dev_id1_o           (tg_dev_id1_o),
        .tg_hearbeat_o          (tg_hearbeat_o),

        .train_start_i          (train_start_i),
        .train_done_o           (train_done_o),
        .train_pass_o           (train_pass_o)
    );

    // =========================================================================
    // HyperRAM Model Instantiation
    // =========================================================================
    // One s27ks0641 per x8 device, each with its own CS#, CK and RESET#. x16
    // is one HyperRAM 3.0 device, built from two x8 models on DQ[7:0]/RWDS0
    // and DQ[15:8]/RWDS1 that share device 0's CS#, CK and RESET#. That stands
    // in for a real x16 part because the device decodes command/address and
    // register data on DQ[7:0] only and addresses 32-bit words, while the
    // controller drives the same CA and register bytes on both halves -- which
    // the upper model then decodes identically. sim/tests/tb_tests.sv builds
    // its memories the same way.
    genvar gm;
    generate
        for (gm = 0; gm < MEM_NUM; gm = gm + 1) begin : g_mem
            localparam integer DEV = (DQ_IO_NUM == 16) ? 0 : gm;
            s27ks0641 u_mem (
                .DQ7(hyperbus_dq_io[gm*8+7]), .DQ6(hyperbus_dq_io[gm*8+6]),
                .DQ5(hyperbus_dq_io[gm*8+5]), .DQ4(hyperbus_dq_io[gm*8+4]),
                .DQ3(hyperbus_dq_io[gm*8+3]), .DQ2(hyperbus_dq_io[gm*8+2]),
                .DQ1(hyperbus_dq_io[gm*8+1]), .DQ0(hyperbus_dq_io[gm*8+0]),
                .RWDS(hyperbus_rwds_io[gm]),
                .CSNeg(hyperbus_csn_o[DEV]), .CK(hyperbus_clk_o[DEV]),
                .CKNeg(hyperbus_clkn_o[DEV]), .RESETNeg(hyperbus_resetn_o[DEV])
            );
        end
    endgenerate

`ifdef HB_MEM_HAS_CR0
    // Each model's configuration register 0, for Test 8's device-side check.
    wire [15:0] mem_cr0 [MEM_NUM];
    generate
        for (gm = 0; gm < MEM_NUM; gm = gm + 1) begin : g_cr0
            assign mem_cr0[gm] = g_mem[gm].u_mem.Config_reg_0;
        end
    endgenerate
`endif

    // =========================================================================

    // =========================================================================
    // Latency-code coverage
    //
    // CR0[7:4] is a lookup table, not a scale (see the header of
    // hyperbus_controller.v). The suite previously only ever ran code 0000, so
    // four of the five legal settings were untested and a wrong decode could
    // only be found by reading the RTL. These tasks close that gap.
    //
    // Reaching the register file: eval_top's s_axil_* are wires driven by
    // traffic_generator, which never issues an AXI-Lite transaction -- it only
    // resets those signals. So the testbench can force them for the duration of
    // a transfer and release afterwards. Test 7 already uses force on the
    // HyperBus pins, so this is the established idiom here and it needs no
    // eval_top change.
    // =========================================================================

    localparam [31:0] ADDR_MTR   = 32'h0000_0014;  // MTR_OFFSET  4'b0101 << 2
    localparam [31:0] ADDR_CCR   = 32'h0000_001C;  // CCR_OFFSET  4'b0111 << 2
    localparam        CCR_REINIT = 26;             // self-clearing re-init bit

    // The HyperBus clock this bench runs at. It comes from the IP instance's
    // own configuration rather than being fixed here: eval_top's hb_pll works
    // the PLL dividers out from this same parameter, so the two cannot drift
    // apart. The IP takes only latency codes the HyperRAM speed-grade table
    // allows at its clock -- 5 clocks up to 133 MHz, 6 up to 166 MHz, 7
    // always -- and refuses the rest with SLVERR, which is what the latency
    // sweep below keys off.
    localparam integer HB_MHZ = HYPERBUS_CLOCK_MHZ;

    // Timeout scale. The traffic generator runs a FIXED number of HyperBus
    // transactions, so the time it needs grows as 1/HB_MHZ -- halve the clock
    // and the same work takes twice as long. Both guards in this file are
    // absolute, though: one counts the 125 MHz reference and the other is a
    // wall-clock watchdog, and neither notices the HyperBus clock at all.
    //
    // Left unscaled they are budgets sized for 200 MHz being applied to a
    // 50 MHz run, and a perfectly healthy low-frequency sweep would report
    // spurious timeouts. Scaling by 200/HB_MHZ keeps the budget proportional
    // to the work. Clocks ABOVE 200 MHz finish sooner and need no shrinking,
    // so the scale floors at 1.
    localparam integer TMO_SCALE = (HB_MHZ >= 200) ? 1 : ((200 + HB_MHZ - 1) / HB_MHZ);

    integer     lat_errors = 0;
    reg [1:0]   axil_last_bresp;   // BRESP of the last axil_write

    // ---- AXI-Lite write, by force/release -----------------------------------
    task axil_write;
        input [31:0] addr;
        input [31:0] data;
        integer guard;
    begin
        @(posedge ref_clk_i);
        force u_dut.s_axil_awvalid = 1'b1;
        force u_dut.s_axil_awaddr  = addr;
        force u_dut.s_axil_wvalid  = 1'b1;
        force u_dut.s_axil_wdata   = data;
        force u_dut.s_axil_wstrb   = 4'hF;
        force u_dut.s_axil_bready  = 1'b1;

        guard = 0;
        while (!(u_dut.s_axil_awready && u_dut.s_axil_wready) && guard < 1000) begin
            @(posedge ref_clk_i);
            guard = guard + 1;
        end
        if (guard >= 1000)
            $display("[%0t] ERROR: AXI-Lite write to 0x%08h never accepted", $time, addr);
        @(posedge ref_clk_i);
        while (!u_dut.s_axil_bvalid && guard < 1000) begin
            @(posedge ref_clk_i);
            guard = guard + 1;
        end
        axil_last_bresp = u_dut.s_axil_bresp;

        release u_dut.s_axil_awvalid;
        release u_dut.s_axil_awaddr;
        release u_dut.s_axil_wvalid;
        release u_dut.s_axil_wdata;
        release u_dut.s_axil_wstrb;
        release u_dut.s_axil_bready;
        @(posedge ref_clk_i);
    end
    endtask

    // ---- Bus observation ----------------------------------------------------
    // CS# is a top-level pin, so "the controller started a transfer" and "the
    // controller has finished" are both visible without reaching into the IP.
    // Device 0's CS# alone is enough: two devices are one rank, so their CS#
    // move together.
    task wait_bus_active;
        input integer timeout_cycles;
        integer elapsed;
    begin
        elapsed = 0;
        while ((hyperbus_csn_o[0] !== 1'b0) && (elapsed < timeout_cycles)) begin
            @(posedge ref_clk_i);
            elapsed = elapsed + 1;
        end
        if (elapsed >= timeout_cycles)
            $display("[%0t] ERROR: no HyperBus activity within %0d cycles", $time, timeout_cycles);
    end
    endtask

    // Idle means CS# high for idle_cycles in a row, long enough that the gap
    // between the CR0 and CR1 writes of a re-init is not mistaken for the end.
    task wait_bus_idle;
        input integer idle_cycles;
        input integer timeout_cycles;
        integer run, elapsed;
    begin
        run     = 0;
        elapsed = 0;
        while ((run < idle_cycles) && (elapsed < timeout_cycles)) begin
            @(posedge ref_clk_i);
            elapsed = elapsed + 1;
            if (hyperbus_csn_o[0] === 1'b1) run = run + 1;
            else                            run = 0;
        end
        if (elapsed >= timeout_cycles)
            $display("[%0t] ERROR: HyperBus never went idle within %0d cycles", $time, timeout_cycles);
    end
    endtask

    // ---- One latency code, end to end ---------------------------------------
    //
    // Pass or fail rests only on what is observable outside the IP, so the test
    // survives any Radiant IP instance name:
    //   1. the decode -- the latency the device actually latched, read from the
    //                    memory model, which is a testbench instance. This is
    //                    the decode checked where it counts: a controller that
    //                    decodes correctly but writes CR0 wrong fails here too.
    //   2. data       -- a full PRBS burst, never a constant pattern: a constant
    //                    is blind to beat misalignment. A burst that reads back
    //                    clean is also the proof that the read window suits this
    //                    latency, which is what rd_win_start exists to arrange.
    //
    // Two further checks look inside the controller and only run when the probe
    // is bound (see HB_CTRL_TYPE at the top of this file):
    //   3. window placement -- rd_win_start inside [floor, arrival-1], with the
    //                          margin on each side, so a zero-margin pass is
    //                          still visible
    //   4. the milestones   -- ST_DATA_4_LATENCY fires on latency_count 6/4/3;
    //                          at the 3-clock code the count starts at exactly 6
    //                          so the first one lands on the entry cycle
    // CR0[7:4] latency code -> initial latency in clocks, as the HyperRAM
    // datasheets define it; 0 for a reserved code.
    function integer cr0_latency_clocks;
        input [3:0] code;
        case (code)
            4'b1110: cr0_latency_clocks = 3;
            4'b1111: cr0_latency_clocks = 4;
            4'b0000: cr0_latency_clocks = 5;
            4'b0001: cr0_latency_clocks = 6;
            4'b0010: cr0_latency_clocks = 7;
            default: cr0_latency_clocks = 0;
        endcase
    endfunction

    task run_latency_test;
        input [3:0]  code;
        input [3:0]  exp_clocks;
        input [7:0]  exp_rd_win;
        reg   [3:0]  got_code;
        integer      got_clocks;
        integer      got_rd_win;
        integer      arrival, floor_margin, ceil_margin;
        integer      m;
    begin
        $display("");
        $display("---- latency code %04b : expect %0d clocks ----", code, exp_clocks);

        // Program the field, then re-initialise so it takes effect. CR0 is
        // written once at init, so without the re-init the write is inert.
        axil_write(ADDR_MTR, {28'd0, code});
        axil_write(ADDR_CCR, 32'd1 << CCR_REINIT);

        // Re-init is visible at the pins: CS# goes active for the CR0/CR1
        // writes and the bus then settles. Re-init re-enters SET_CR0 rather
        // than POWERUP, so this costs a couple of register writes, not tVCS.
        wait_bus_active(20000);
        wait_bus_idle(256, 20000);

        // 1. decode, as the device actually latched it. Opt-in: the reference
        //    below only resolves against the full vendor model, not against the
        //    placeholder shipped here. See HB_MEM_HAS_CR0 at the top.
`ifdef HB_MEM_HAS_CR0
        for (m = 0; m < MEM_NUM; m = m + 1) begin
            got_code   = mem_cr0[m][7:4];
            got_clocks = cr0_latency_clocks(got_code);
            if (got_clocks !== exp_clocks) begin
                $display("  FAIL decode : memory %0d CR0[7:4] = %04b (%0d clocks), expected %0d",
                         m, got_code, got_clocks, exp_clocks);
                lat_errors = lat_errors + 1;
            end else
                $display("  decode ok   : memory %0d latched %0d clocks", m, got_clocks);
        end
`else
        $display("  decode skip : device-side CR0 not read. Compile the");
        $display("                full model (misc/s27ks0641.v) and add");
        $display("                +define+HB_MEM_HAS_CR0 to enable it.");
`endif

        // 2/3. controller internals, only when the probe is bound
        if (hb_probe_pkg::present) begin
            if (hb_probe_pkg::latency !== exp_clocks) begin
                $display("  FAIL decode : controller latency = %0d, expected %0d",
                         hb_probe_pkg::latency, exp_clocks);
                lat_errors = lat_errors + 1;
            end

            got_rd_win   = hb_probe_pkg::rd_win_start;
            arrival      = 6 + 2*exp_clocks;      // RD_WIN_FIXED + 2*latency
            floor_margin = got_rd_win - 7;        // RD_WIN_FLOOR
            ceil_margin  = (arrival - 1) - got_rd_win;
            if (got_rd_win !== exp_rd_win) begin
                $display("  FAIL window : rd_win_start = %0d, expected %0d",
                         got_rd_win, exp_rd_win);
                lat_errors = lat_errors + 1;
            end else
                $display("  window ok   : rd_win_start %0d, arrival %0d, margin floor %0d / ceiling %0d",
                         got_rd_win, arrival, floor_margin, ceil_margin);
            if (floor_margin == 0)
                $display("  NOTE        : sitting ON the floor -- no slack. RD_WIN_ADJUST=+2 recentres.");
            if (floor_margin < 0 || ceil_margin < 0) begin
                $display("  FAIL window : outside the usable range");
                lat_errors = lat_errors + 1;
            end
        end

        // 4. milestones, and the data that has to move at this latency
        hb_probe_pkg::ms_seen_6 = 1'b0;
        hb_probe_pkg::ms_seen_4 = 1'b0;
        hb_probe_pkg::ms_seen_3 = 1'b0;
        run_test(2'b10, TEST_BASE_ADDR + 32'h2000, TEST_BURST_LEN,
                 "PRBS burst at this latency");
        if (!hb_probe_pkg::present)
            $display("  NOTE        : controller internals not checked. Rebuild with +define+HB_CTRL_TYPE=<controller module> to enable.");
        else if (!(hb_probe_pkg::ms_seen_6 && hb_probe_pkg::ms_seen_4 &&
                   hb_probe_pkg::ms_seen_3)) begin
            $display("  FAIL milestones: latency_count 6/4/3 seen = %b/%b/%b",
                     hb_probe_pkg::ms_seen_6, hb_probe_pkg::ms_seen_4,
                     hb_probe_pkg::ms_seen_3);
            lat_errors = lat_errors + 1;
        end else
            $display("  milestones ok: latency_count 6, 4 and 3 all reached");
    end
    endtask

    // ---- A latency code too short for the HyperBus clock --------------------
    // The IP must refuse it with SLVERR. No re-init follows: a refused write
    // leaves MTR as it was, so there is nothing new to program.
    task run_latency_refused;
        input [3:0] code;
    begin
        $display("");
        $display("---- latency code %04b : too short at %0d MHz, expect SLVERR ----", code, HB_MHZ);
        axil_write(ADDR_MTR, {28'd0, code});
        if (axil_last_bresp !== 2'b10) begin
            $display("  FAIL: BRESP %b, expected SLVERR", axil_last_bresp);
            lat_errors = lat_errors + 1;
        end else
            $display("  refused with SLVERR");
    end
    endtask

    // =========================================================================
    // Test Tasks
    // =========================================================================

    // Initialize all signals
    task init_signals;
    begin
        rst_n_i         = 1'b0;
        tg_start_i      = 1'b1;
        train_start_i   = 1'b1;   // released; Test 9 presses it
        tg_mode_i       = 2'b00;
        tg_base_addr_i  = 32'h0;
        tg_burst_len_i  = 16'h0;
        test_count        = 0;
        pass_count        = 0;
        fail_count        = 0;
        sim_timeout   = 32'd0;
    end
    endtask

    // Apply reset
    task apply_reset;
    begin
        $display("[%0t] Applying reset...", $time);
        rst_n_i = 1'b0;
        repeat(100) @(posedge ref_clk_i);
        rst_n_i = 1'b1;
        $display("[%0t] Reset released.", $time);
        // The memory models ignore traffic for the real 150 us power-up time.
        // Wait 200 us so the controller's CR0/CR1 initialization has also
        // completed before the first AXI request.
        repeat(SYSBUS_CLOCK_MHZ * 200) @(posedge ref_clk_i);
        $display("[%0t] Post-reset wait complete.", $time);
    end
    endtask

    // Run single test
    task run_test;
        input [1:0]  mode;
        input [31:0] base_addr;
        input [15:0] burst_len;
        input [255:0] test_name;
    begin
        test_count = test_count + 1;
        $display("");
        $display("========================================");
        $display("[%0t] TEST %0d: %s", $time, test_count, test_name);
        $display("  Mode: %0d, Base Addr: 0x%08h, Burst Len: %0d",
                 mode, base_addr, burst_len);
        $display("========================================");

        // Configure traffic generator
        tg_mode_i      = mode;
        tg_base_addr_i = base_addr;
        tg_burst_len_i = burst_len;

        // Start test
        @(posedge ref_clk_i);
        tg_start_i = 1'b0;
        @(posedge ref_clk_i);
        tg_start_i = 1'b1;

        // Wait for traffic_generator done pulse (not inverted LED sticky outputs).
        // The budget counts ref_clk_i, which is fixed, so TMO_SCALE is what
        // makes it track the HyperBus clock the work actually runs at.
        sim_timeout = 32'd0;
        while (!u_dut.tg_done_w && sim_timeout < (32'd100_000 * TMO_SCALE)) begin
            @(posedge ref_clk_i);
            sim_timeout = sim_timeout + 1;
        end

        // Check results from traffic_generator (before LED inversion)
        if (sim_timeout >= (32'd100_000 * TMO_SCALE)) begin
            $display("[%0t] ERROR: Test timed out!", $time);
            fail_count = fail_count + 1;
        end else if (u_dut.tg_pass_w) begin
            $display("[%0t] PASSED", $time);
            pass_count = pass_count + 1;
        end else begin
            $display("[%0t] FAILED!", $time);
            $display("  Error Address:  0x%08h", u_dut.u_traffic_gen.error_addr_o);
            if (u_dut.u_traffic_gen.error_is_resp) begin
                $display("  Expected Resp:  %b", u_dut.u_traffic_gen.error_expected_o[1:0]);
                $display("  Actual Resp:    %b", u_dut.u_traffic_gen.error_actual_o[1:0]);
            end else begin
                $display("  Expected Data:  0x%08h", u_dut.u_traffic_gen.error_expected_o);
                $display("  Actual Data:    0x%08h", u_dut.u_traffic_gen.error_actual_o);
            end
            fail_count = fail_count + 1;
        end

        // Wait between tests
        repeat(50) @(posedge ref_clk_i);
    end
    endtask

    // Print test summary
    task print_summary;
    begin
        $display("");
        $display("========================================");
        $display("           TEST SUMMARY");
        $display("========================================");
        $display("  Total Tests:  %0d", test_count);
        $display("  Passed:       %0d", pass_count);
        $display("  Failed:       %0d", fail_count);
        $display("========================================");
        if (fail_count == 0) begin
            $display("  ALL TESTS PASSED!");
        end else begin
            $display("  SOME TESTS FAILED!");
        end
        $display("========================================");
        $display("");
    end
    endtask

    // =========================================================================
    // Device Identification (ID) register read - HyperBus host BFM
    // =========================================================================
    // Reference: the Device Identification registers in the HyperRAM register
    // space (s27ks0641: ID Register 0 and ID Register 1).
    //
    // The hyperram_mc controller only issues memory-space transactions
    // (CA[46]=0), so it cannot read the register space where the ID registers
    // live.  This task therefore behaves as a small HyperBus host: after the
    // traffic tests complete the controller is idle (CS# high, DQ tri-stated),
    // so we FORCE the shared bus nets to drive a register-space read directly
    // into the memory models, then RELEASE them back to the controller. All
    // the models are read at once: every device's CS# and CK move together,
    // the CA bytes go out on each model's DQ[7:0], and each model's ID is
    // taken on model 0's RWDS -- the models answer in lock-step.
    //
    // A register-space read is issued by the 48-bit Command/Address word:
    //   CA[47]=1 (read), CA[46]=1 (register space), CA[45]=1 (linear),
    //   CA[44:1]=0 (ID register bank), CA[0]=0 -> ID0 / 1 -> ID1
    // giving CA = 0xE000_0000_0000 (ID0) / 0xE000_0000_0001 (ID1).
    task read_device_id;
        input         sel1;      // 0 -> ID0, 1 -> ID1
        output [15:0] id_m0;
        output [15:0] id_m1;     // valid only with two models; else returned as X
        reg    [47:0] ca;
        reg    [15:0] cap [0:1];
        integer       e, m;
        reg           seen_low;
    begin
        cap[0] = 16'hxxxx;
        cap[1] = 16'hxxxx;
        ca     = 48'hE000_0000_0000;
        ca[0]  = sel1;

        // ---- Take over the (idle) HyperBus pins from the controller ----
        id_csn = 1'b1; id_ck = 1'b0; id_ckn = 1'b1; id_dq = 16'h0000;
        force hyperbus_csn_o  = {HYPERRAM_NUM{id_csn}};
        force hyperbus_clk_o  = {HYPERRAM_NUM{id_ck}};
        force hyperbus_clkn_o = {HYPERRAM_NUM{id_ckn}};
        #(TCK_ID);
        id_csn = 1'b0;                // CS# low while CK idle low
        #(THALF_ID);

        // ---- Command/Address phase: 6 bytes over 3 CK cycles (DDR) ----
        // DQ is driven THALF before each capturing edge (setup) and held THALF
        // after it (hold) so the model never samples DQ in the same delta as it
        // changes -- CA is center-aligned with the clock.
        for (e = 0; e < 6; e = e + 1) begin
            id_dq = {8'h00, ca[47-8*e -: 8]};   // CA byte on each model's DQ[7:0]
            force hyperbus_dq_io = {MEM_NUM{id_dq[7:0]}};
            #(THALF_ID);
            id_ck = ~id_ck; id_ckn = ~id_ckn;
            #(THALF_ID);
        end
        // Release DQ so the memory can drive read data after the latency.
        release hyperbus_dq_io;

        // ---- Latency + read-data phase ----
        // Keep clocking; once RWDS has dropped after CA, capture the high byte
        // on the first RWDS rising edge and the low byte on the next falling
        // edge.  Data/RWDS are sampled THALF after each CK toggle, past the
        // model's output delay.  Waiting on the RWDS strobe (rather than a
        // fixed cycle count) makes the capture latency-agnostic.
        seen_low = 1'b0;
        for (e = 0; e < 120; e = e + 1) begin
            id_ck = ~id_ck; id_ckn = ~id_ckn;
            #(THALF_ID);
            if (hyperbus_rwds_io[0] !== 1'b1)
                seen_low = 1'b1;
            if (seen_low && (id_ck === 1'b1) && (hyperbus_rwds_io[0] === 1'b1)) begin
                for (m = 0; m < MEM_NUM; m = m + 1)
                    cap[m][15:8] = hyperbus_dq_io[8*m +: 8];
                #(THALF_ID);
                id_ck = ~id_ck; id_ckn = ~id_ckn;
                #(THALF_ID);
                for (m = 0; m < MEM_NUM; m = m + 1)
                    cap[m][7:0] = hyperbus_dq_io[8*m +: 8];
                e = 120;          // done
            end else begin
                #(THALF_ID);
            end
        end

        // ---- Release the bus back to the controller ----
        id_csn = 1'b1; id_ck = 1'b0; id_ckn = 1'b1;
        #(THALF_ID);
        release hyperbus_csn_o;
        release hyperbus_clk_o;
        release hyperbus_clkn_o;
        #(TCK_ID*2);
        id_m0 = cap[0];
        id_m1 = cap[1];
    end
    endtask

    // Test 7: read and check the ID registers of every memory model.
    task run_device_id_test;
        reg [15:0] id0_m0, id1_m0;
        reg [15:0] id0_m1, id1_m1;
        reg [15:0] dmy_m0, dmy_m1;
        integer    id_fail;
    begin
        test_count = test_count + 1;
        id_fail    = 0;
        $display("");
        $display("========================================");
        $display("[%0t] TEST %0d: Device ID Read", $time, test_count);
        $display("========================================");

        // Return the models to POR default config (default CR0/CR1) before
        // reading.  During init the controller reprograms CR0/CR1 (latency),
        // which changes the register-read RWDS strobing; a RESET# pulse (CS#
        // high) restores the defaults so the ID read matches the proven
        // stand-alone conditions on every configuration.
        id_csn = 1'b1; id_ck = 1'b0; id_ckn = 1'b1;
        force hyperbus_csn_o    = {HYPERRAM_NUM{id_csn}};
        force hyperbus_clk_o    = {HYPERRAM_NUM{id_ck}};
        force hyperbus_clkn_o   = {HYPERRAM_NUM{id_ckn}};
        force hyperbus_resetn_o = {HYPERRAM_NUM{1'b0}};
        #(250000);   // RESET# low >= tpw_RESETNeg (200 ns) with margin
        force hyperbus_resetn_o = {HYPERRAM_NUM{1'b1}};
        // Warm-reset recovery (s27ks0641 tdevice_RPH = 400 ns): the device
        // ignores accesses until this elapses.  Wait well past it.
        #(600000);
        // Release framing/reset forces; read_device_id re-takes the bus.
        release hyperbus_csn_o;
        release hyperbus_clk_o;
        release hyperbus_clkn_o;
        release hyperbus_resetn_o;

        // Warm-up read (discarded): the first register access after warm reset
        // can be dropped by the model on some channels; issue one throw-away
        // read so the checked reads below are always settled transactions.
        read_device_id(1'b0, dmy_m0, dmy_m1);

        read_device_id(1'b0, id0_m0, id0_m1);   // ID Register 0
        read_device_id(1'b1, id1_m0, id1_m1);   // ID Register 1

        $display("  Memory 0: ID0=0x%04h (exp 0x%04h)  ID1=0x%04h (exp 0x%04h)",
                 id0_m0, EXP_ID0, id1_m0, EXP_ID1);
        if (id0_m0 !== EXP_ID0) id_fail = id_fail + 1;
        if (id1_m0 !== EXP_ID1) id_fail = id_fail + 1;
        if (MEM_NUM == 2) begin
            $display("  Memory 1: ID0=0x%04h (exp 0x%04h)  ID1=0x%04h (exp 0x%04h)",
                     id0_m1, EXP_ID0, id1_m1, EXP_ID1);
            if (id0_m1 !== EXP_ID0) id_fail = id_fail + 1;
            if (id1_m1 !== EXP_ID1) id_fail = id_fail + 1;
        end

        if (id_fail == 0) begin
            $display("[%0t] PASSED", $time);
            pass_count = pass_count + 1;
        end else begin
            $display("[%0t] FAILED!  (%0d ID mismatch)", $time, id_fail);
            fail_count = fail_count + 1;
        end

        repeat(50) @(posedge ref_clk_i);
    end
    endtask

    // =========================================================================
    // Main Test Sequence
    // =========================================================================
    initial begin
        // Initialize
        init_signals();

        // Waveform dump. TB_TOP_NO_VCD leaves it out (sim.py's tb_top sweep).
`ifndef TB_TOP_NO_VCD
        $dumpfile("tb_top.vcd");
        $dumpvars(0, tb_top);
`endif

        $display("");
        $display("========================================");
        $display("  HyperRAM Eval Design Testbench");
        if (DQ_IO_NUM == 16)
            $display("  Config: one x16 device, %0d Mbit (two s27ks0641, one per byte lane)", HYPERRAM_DENSITY);
        else if (HYPERRAM_NUM == 1)
            $display("  Config: one x8 device, %0d Mbit (one s27ks0641)", HYPERRAM_DENSITY);
        else
            $display("  Config: two x8 devices, %0d Mbit each (two s27ks0641)", HYPERRAM_DENSITY);
        $display("========================================");
        $display("");

        // Apply reset
        apply_reset();

        // =====================================================================
        // Test 1: Linear Burst Mode
        // =====================================================================
        run_test(
            2'b00,                      // MODE_LINEAR
            TEST_BASE_ADDR,             // Base address
            TEST_BURST_LEN,             // Burst length
            "Linear Burst Mode"
        );

        // =====================================================================
        // Test 2: Wrap Burst Mode
        // The IP carries out INCR bursts only and refuses WRAP with SLVERR,
        // leaving memory alone. The traffic generator expects SLVERR on B and
        // on every R beat in this mode.
        // =====================================================================
        run_test(
            2'b01,                      // MODE_WRAP
            TEST_BASE_ADDR + 32'h1000,  // Different base address
            TEST_BURST_LEN,
            "Wrap Burst (refused, SLVERR)"
        );

        // =====================================================================
        // Test 3: Random Access Mode
        // =====================================================================
        run_test(
            2'b10,                      // MODE_RANDOM
            TEST_BASE_ADDR + 32'h2000,
            TEST_BURST_LEN,
            "Random Access Mode (PRBS data)"
        );

        // =====================================================================
        // Test 4: Data Mask Mode
        // =====================================================================
        run_test(
            2'b11,                      // MODE_DATA_MASK
            TEST_BASE_ADDR + 32'h3000,
            TEST_BURST_LEN,
            "Data Mask Mode"
        );

        // =====================================================================
        // Test 5: Extended Linear Burst (longer test)
        // =====================================================================
        run_test(
            2'b00,
            TEST_BASE_ADDR + 32'h4000,
            TEST_BURST_LEN * 4,         // 4x longer test
            "Extended Linear Burst"
        );

        // =====================================================================
        // Test 6: Distinct upper/lower halves (PRBS data)
        // Random mode produces full 32-bit values whose upper and lower 16-bit
        // halves differ, so it directly catches a swapped or dropped half in the
        // single-x8 (HALFWORD) datapath gearboxes.
        // =====================================================================
        run_test(
            2'b10,                      // MODE_RANDOM
            TEST_BASE_ADDR + 32'h8000,
            TEST_BURST_LEN,
            "Distinct Half-Word (PRBS)"
        );

        // =====================================================================
        // Test 7: Device Identification register read
        // Behaves as a HyperBus host BFM (force/release on the idle bus) to
        // read ID0/ID1 from the register space, which the controller cannot
        // access.  Verifies every model returns the datasheet ID values.
        // =====================================================================
        run_device_id_test();

        // =====================================================================
        // Test 8: latency-code sweep.
        //
        // The three codes the IP's INITIAL_LATENCY setting offers. A code the
        // speed-grade table allows at HB_MHZ is run end to end; one too short
        // for it must be refused with SLVERR, which leaves MTR as it was.
        // Codes 1110/1111 (3 and 4 clocks) are allowed only up to 85/104 MHz;
        // at a clock that low, add them here:
        //     run_latency_test(4'b1111, 4'd4, 8'd9);
        //     run_latency_test(4'b1110, 4'd3, 8'd7);   // sits on the floor
        // =====================================================================
        $display("");
        $display("========================================");
        $display("[%0t] TEST %0d: Latency code sweep", $time, test_count + 1);
        $display("========================================");
        if (HB_MHZ <= 133) run_latency_test(4'b0000, 4'd5, 8'd11);
        else               run_latency_refused(4'b0000);
        if (HB_MHZ <= 166) run_latency_test(4'b0001, 4'd6, 8'd13);
        else               run_latency_refused(4'b0001);
        run_latency_test(4'b0010, 4'd7, 8'd15);
        // The bursts above counted themselves; the sweep's own checks (decode,
        // window, refusals) count as one more test.
        test_count = test_count + 1;
        if (lat_errors == 0) begin
            $display("[%0t] Latency sweep PASSED at %0d MHz", $time, HB_MHZ);
            pass_count = pass_count + 1;
        end else begin
            $display("[%0t] Latency sweep FAILED -- %0d error(s)", $time, lat_errors);
            fail_count = fail_count + 1;
        end

        // Restore the configured latency.
        axil_write(ADDR_MTR, INITIAL_LATENCY);
        axil_write(ADDR_CCR, 32'd1 << CCR_REINIT);

        // =====================================================================
        // Test 9: the tap trainer configures the IP correctly
        // =====================================================================
        run_tap_training_test();

        // Print summary and stop (not $finish) so Radiant/Questa GUI stays open
        // for waveform inspection after the run. Batch do-files still resume after
        // `run -all` returns and can `quit` themselves.
        //
        // TB_NO_STOP suppresses it. tb_all.sv runs this testbench alongside
        // tb_tests, each with its own DUT; whichever finished first would
        // otherwise halt the other mid-run. The combined top owns termination.
        print_summary();
`ifndef TB_NO_STOP
        $stop;
`else
        $display("[%0t] tb_top: suite complete (TB_NO_STOP -- not stopping)", $time);
`endif
    end

    // =========================================================================
    // Test 9 -- tap trainer: does it configure the IP correctly for training?
    // =========================================================================
    // WHAT THIS CAN AND CANNOT PROVE
    //
    // It checks the trainer's COMMANDS, not its judgement. In simulation the
    // delay cell is behavioural: moving the tap does not change whether data
    // reads back correctly, so there is no data eye and EVERY tap passes. The
    // window therefore comes back full and the centre is arithmetically
    // predictable. That makes this a strong test of the configuration path --
    // field encoding, lane addressing, sweep order, the final apply -- and no
    // test at all of whether the chosen tap is the right one. Validating the
    // window-finding algorithm needs a unit bench with a fake pass/fail oracle;
    // validating that a tap fixes a real lane needs hardware.
    //
    // WHAT IT WATCHES
    //
    // Every AXI-Lite write to TTAP (0x24), decoded into the fields the IP will
    // see. The trainer is the only master on that bus while it is busy, so each
    // captured write is one of its commands.
    localparam [31:0] ADDR_TTAP_T9 = 32'h0000_0024;

    // Mirror of tap_trainer's parameters. If they change there, change them
    // here -- the test asserts the exact sweep sequence, so a silent mismatch
    // should fail loudly rather than adapt.
    localparam integer T9_TAP_LO   = 0;
    localparam integer T9_TAP_STEP = 4;
    localparam integer T9_N_POINTS = 32;
    // The test walks every lane, and within a lane commands every line at once
    // -- DQ0..7 and RWDS. With all nine defaults equal, which is the usual
    // build, hb_tap_ctl groups them into one move, so a single sweep exercises
    // every delay line in that lane. eval_top hardwires its own selects to the
    // pair that failed on the board; the task forces them per iteration.
    localparam integer T9_LANE_N    = (DQ_IO_NUM == 16) ? 2 : HYPERRAM_NUM;
    localparam [8:0]   T9_ALL_LINES = 9'b111111111;
    reg [5:0] T9_LANE_SEL;
    reg [8:0] T9_BIT_SEL;

    integer t9_n;                       // TTAP writes seen
    integer t9_bad_fields;              // wrong lane/bit/GO
    integer t9_bad_order;               // sweep target out of sequence
    reg [9:0]  t9_target  [0:63];
    reg        t9_capture;

    // Watch BOTH lanes for the whole sweep, not just before and after. A
    // broadcast TTAP -- the defect LANE_SEL exists to fix -- moves lane 0
    // through the same sweep and leaves it back at its default by the end, so
    // comparing before against after cannot see it. The span does.
    reg [9:0] t9_l0_min, t9_l0_max, t9_l1_min, t9_l1_max;
    always @(posedge ref_clk_i) begin
        if (t9_capture && hb_mc_pkg::present) begin
            if (hb_mc_pkg::tap_current_lane[9:0]   < t9_l0_min) t9_l0_min <= hb_mc_pkg::tap_current_lane[9:0];
            if (hb_mc_pkg::tap_current_lane[9:0]   > t9_l0_max) t9_l0_max <= hb_mc_pkg::tap_current_lane[9:0];
            if (hb_mc_pkg::tap_current_lane[19:10] < t9_l1_min) t9_l1_min <= hb_mc_pkg::tap_current_lane[19:10];
            if (hb_mc_pkg::tap_current_lane[19:10] > t9_l1_max) t9_l1_max <= hb_mc_pkg::tap_current_lane[19:10];
        end
    end

    always @(posedge ref_clk_i) begin
        if (t9_capture &&
            u_dut.s_axil_awvalid && u_dut.s_axil_awready &&
            u_dut.s_axil_wvalid  && u_dut.s_axil_wready  &&
            (u_dut.s_axil_awaddr == ADDR_TTAP_T9)) begin
            if (t9_n < 64) t9_target[t9_n] = u_dut.s_axil_wdata[9:0];
            // GO must be set on every command: a TTAP write without it stores
            // the fields but never starts a move, which would look like a
            // working sweep that never moved anything.
            if (u_dut.s_axil_wdata[31]     !== 1'b1)        t9_bad_fields = t9_bad_fields + 1;
            if (u_dut.s_axil_wdata[30:25]  !== T9_LANE_SEL) t9_bad_fields = t9_bad_fields + 1;
            if (u_dut.s_axil_wdata[24:16]  !== T9_BIT_SEL)  t9_bad_fields = t9_bad_fields + 1;
            t9_n = t9_n + 1;
        end
    end

    task run_one_lane_training;
        input integer lane;
        integer i, expect_tap, errs;
        reg [9:0] lane0_before, lane1_before, lane0_after, lane1_after;
        begin
            errs = 0;
            T9_LANE_SEL = 6'b1 << lane;
            T9_BIT_SEL  = T9_ALL_LINES;
            // eval_top's wires, not the IP's, so forcing them names no
            // IPGEN-renamed path and the file's rule still holds.
            force u_dut.train_lane_sel = T9_LANE_SEL;
            force u_dut.train_bit_sel  = T9_BIT_SEL;
            hb_tap_pkg::move_seen = 9'b0;
            $display("");
            $display("========================================");
            $display("[%0t] TEST %0d: Tap training, lane %0d (all 9 lines)", $time, test_count + 1, lane);
            $display("========================================");

            lane0_before = hb_mc_pkg::tap_current_lane[9:0];
            lane1_before = hb_mc_pkg::tap_current_lane[19:10];
            $display("  taps before: lane0=%0d lane1=%0d", lane0_before, lane1_before);

            t9_n = 0; t9_bad_fields = 0; t9_bad_order = 0;
            t9_l0_min = 10'h3FF; t9_l0_max = 10'h0;
            t9_l1_min = 10'h3FF; t9_l1_max = 10'h0;
            t9_capture = 1'b1;

            // Press and release the training button. train_start_i is active
            // low and eval_top takes the press EDGE, so a level would relaunch
            // the sweep as soon as it ended.
            train_start_i = 1'b1;
            repeat (10) @(posedge ref_clk_i);
            train_start_i = 1'b0;
            repeat (10) @(posedge ref_clk_i);
            train_start_i = 1'b1;

            // The sweep runs the traffic generator twice per tap, so it is long.
            // Bound the wait rather than hang the suite if the FSM locks up --
            // a deadlock is a result, not a reason to stall.
            fork : t9_wait
                begin
                    wait (train_done_o == 1'b0);   // active low: done
                    disable t9_wait;
                end
                begin
                    repeat (20_000_000) @(posedge ref_clk_i);
                    $display("  FAIL: trainer never asserted done -- FSM may be stuck");
                    errs = errs + 1;
                    disable t9_wait;
                end
            join
            t9_capture = 1'b0;

            lane0_after = hb_mc_pkg::tap_current_lane[9:0];
            lane1_after = hb_mc_pkg::tap_current_lane[19:10];

            // --- 9.1 command count: one per sweep point, plus the final apply
            if (t9_n !== T9_N_POINTS + 1) begin
                $display("  FAIL count  : %0d TTAP writes, expected %0d (%0d sweep + 1 apply)",
                         t9_n, T9_N_POINTS + 1, T9_N_POINTS);
                errs = errs + 1;
            end else
                $display("  count ok    : %0d TTAP writes (%0d sweep + 1 apply)",
                         t9_n, T9_N_POINTS);

            // --- 9.2 field encoding: GO, LANE_SEL, BIT_SEL on every command
            if (t9_bad_fields !== 0) begin
                $display("  FAIL fields : %0d field mismatches (GO / LANE_SEL / BIT_SEL)",
                         t9_bad_fields);
                errs = errs + 1;
            end else
                $display("  fields ok   : every write has GO, LANE_SEL=%b, BIT_SEL=%b",
                         T9_LANE_SEL, T9_BIT_SEL);

            // --- 9.3 sweep order: TAP_LO, +STEP, ... in sequence
            expect_tap = T9_TAP_LO;
            for (i = 0; i < T9_N_POINTS && i < t9_n; i = i + 1) begin
                if (t9_target[i] !== expect_tap[9:0]) begin
                    if (t9_bad_order < 4)
                        $display("  FAIL order  : write %0d target=%0d, expected %0d",
                                 i, t9_target[i], expect_tap);
                    t9_bad_order = t9_bad_order + 1;
                end
                expect_tap = expect_tap + T9_TAP_STEP;
            end
            if (t9_bad_order !== 0) errs = errs + 1;
            else $display("  order ok    : swept %0d..%0d step %0d",
                          T9_TAP_LO, T9_TAP_LO + (T9_N_POINTS-1)*T9_TAP_STEP, T9_TAP_STEP);

            // --- 9.4 per-lane addressing: ONLY the selected lane moved.
            // This is the per-lane CSR field under test. Before it existed a
            // TTAP broadcast to every lane, so lane 0 moving too would mean the
            // LANE_SEL mask is not reaching the PHY fan-out.
            $display("  lane span   : lane0 %0d..%0d, lane1 %0d..%0d (over the whole sweep)",
                     t9_l0_min, t9_l0_max, t9_l1_min, t9_l1_max);
            if (!hb_mc_pkg::present) begin
                $display("  NOTE lane   : per-lane taps not checked. Rebuild with +define+HB_MC_TYPE=<hyperram_mc module> to enable.");
            end else if ((lane == 0) ? (t9_l0_min === t9_l0_max)
                                     : (t9_l1_min === t9_l1_max)) begin
                $display("  FAIL lane   : lane %0d never moved -- no command reached it", lane);
                errs = errs + 1;
            end else if (T9_LANE_N > 1 &&
                         ((lane == 0) ? (t9_l1_min !== t9_l1_max)
                                      : (t9_l0_min !== t9_l0_max))) begin
                $display("  FAIL lane   : the OTHER lane moved too -- LANE_SEL is broadcasting");
                errs = errs + 1;
            end else
                $display("  lane ok     : only lane %0d moved", lane);

            // --- every DQ line and RWDS in that lane actually took a move.
            // This is the per-DQ check: the IP keeps one tap per LANE, so
            // tap_current can never show it. hb_tap_ctl's move vector can.
            if (!hb_tap_pkg::present)
                $display("  NOTE lines  : per-line moves not checked. Rebuild with +define+HB_TAP_TYPE=<hb_tap_ctl module> to enable.");
            else if (hb_tap_pkg::move_seen !== T9_ALL_LINES) begin
                $display("  FAIL lines  : moved=%b, expected all 9 (DQ0..7 + RWDS). Missing=%b",
                         hb_tap_pkg::move_seen, T9_ALL_LINES & ~hb_tap_pkg::move_seen);
                errs = errs + 1;
            end else
                $display("  lines ok    : all 9 lines moved (DQ0..7 + RWDS)");

            // --- 9.5 the applied tap is the one the trainer reported, and it
            // is where the delay cell actually ended up.
            if (t9_n > T9_N_POINTS) begin
                if (t9_target[T9_N_POINTS] !== u_dut.u_tap_trainer.best_tap_o) begin
                    $display("  FAIL apply  : applied %0d but best_tap_o=%0d",
                             t9_target[T9_N_POINTS], u_dut.u_tap_trainer.best_tap_o);
                    errs = errs + 1;
                end else if (hb_mc_pkg::present &&
                             ((lane == 0) ? lane0_after : lane1_after)
                               !== u_dut.u_tap_trainer.best_tap_o) begin
                    $display("  FAIL apply  : lane %0d at %0d, best_tap_o=%0d", lane,
                             (lane == 0) ? lane0_after : lane1_after,
                             u_dut.u_tap_trainer.best_tap_o);
                    errs = errs + 1;
                end else
                    $display("  apply ok    : centred on tap %0d (window %0d..%0d)",
                             u_dut.u_tap_trainer.best_tap_o,
                             u_dut.u_tap_trainer.win_lo_o,
                             u_dut.u_tap_trainer.win_hi_o);
            end

            // --- 9.6 the verdict. Every tap passes in simulation, so the window
            // must be the full sweep. A SHORT window here means the generator
            // failed at some tap, which in simulation is a real defect somewhere
            // else -- not a marginal eye.
            // A USABLE window, not a full one. Taps near TAP_HI delay the
            // sample by a large fraction of the bit period and genuinely break
            // capture -- an earlier revision demanded every tap pass, which
            // asserts the delay line has no effect and fails on a working
            // design. What matters is that the sweep found a window the trainer
            // was willing to centre in.
            if (train_pass_o !== 1'b0) begin
                $display("  FAIL verdict: train_pass_o not asserted (map=%b)",
                         u_dut.u_tap_trainer.win_map_o);
                errs = errs + 1;
            end else if (u_dut.u_tap_trainer.win_map_o === {T9_N_POINTS{1'b0}}) begin
                $display("  FAIL window : no tap passed at all");
                errs = errs + 1;
            end else
                $display("  verdict ok  : window %0d..%0d, map=%b",
                         u_dut.u_tap_trainer.win_lo_o, u_dut.u_tap_trainer.win_hi_o,
                         u_dut.u_tap_trainer.win_map_o);

            if (u_dut.u_tap_trainer.bus_err_o !== 1'b0) begin
                $display("  FAIL bus    : bus_err_o set -- a TTAP/TSTAT access was refused");
                errs = errs + 1;
            end

            release u_dut.train_lane_sel;
            release u_dut.train_bit_sel;

            test_count = test_count + 1;
            if (errs == 0) begin
                $display("[%0t] Tap training lane %0d PASSED", $time, lane);
                pass_count = pass_count + 1;
            end else begin
                $display("[%0t] Tap training lane %0d FAILED -- %0d error(s)", $time, lane, errs);
                fail_count = fail_count + 1;
            end
        end
    endtask

    // =========================================================================
    // The configuration eval_top actually ships
    // =========================================================================
    // The per-lane sweeps above FORCE LANE_SEL and BIT_SEL, so they prove the
    // trainer can address any (lane, line) set and say nothing about the values
    // the board runs. Those are hardwired in eval_top, and the two have already
    // drifted apart once: eval_top trained lane 1 bits 1 and 3 while the board
    // was also failing on DQ15 and on lane 0's DQ7, so the sweep could not have
    // fixed them however well it ran. A green per-lane test did not catch that,
    // because it never looked at the shipped selects.
    //
    // This runs them UNFORCED. It also covers LANE_SEL = 0, the broadcast
    // encoding the board now uses and the one thing the loop above cannot
    // reach, since 6'b1 << lane is never zero.
    task run_default_training;
        integer i, expect_tap, errs, ln, lane_errs;
        reg [5:0] eff_mask;
        reg [9:0] l0_after, l1_after;
        reg       span0, span1;
        begin
            errs = 0;

            // Read, do not drive: the point is to test what eval_top chose.
            // The monitor compares every TTAP write against these, so a trainer
            // that dropped or altered the fields on the way to the IP fails 9.2.
            T9_LANE_SEL = u_dut.train_lane_sel;
            T9_BIT_SEL  = u_dut.train_bit_sel;

            // 0 means every lane. Anything else is already the mask.
            eff_mask = (T9_LANE_SEL == 6'b0) ? ((6'd1 << T9_LANE_N) - 6'd1)
                                             : T9_LANE_SEL;

            $display("");
            $display("========================================");
            $display("[%0t] TEST %0d: Tap training, eval_top's shipped selects",
                     $time, test_count + 1);
            $display("  LANE_SEL=%b (covers lanes %b), BIT_SEL=%b",
                     T9_LANE_SEL, eff_mask, T9_BIT_SEL);
            $display("========================================");

            t9_n = 0; t9_bad_fields = 0; t9_bad_order = 0;
            t9_l0_min = 10'h3FF; t9_l0_max = 10'h0;
            t9_l1_min = 10'h3FF; t9_l1_max = 10'h0;
            hb_tap_pkg::move_seen = 9'b0;
            t9_capture = 1'b1;

            train_start_i = 1'b1;
            repeat (10) @(posedge ref_clk_i);
            train_start_i = 1'b0;
            repeat (10) @(posedge ref_clk_i);
            train_start_i = 1'b1;

            fork : t9d_wait
                begin
                    wait (train_done_o == 1'b0);
                    disable t9d_wait;
                end
                begin
                    repeat (20_000_000) @(posedge ref_clk_i);
                    $display("  FAIL: trainer never asserted done -- FSM may be stuck");
                    errs = errs + 1;
                    disable t9d_wait;
                end
            join
            t9_capture = 1'b0;

            l0_after = hb_mc_pkg::tap_current_lane[9:0];
            l1_after = hb_mc_pkg::tap_current_lane[19:10];
            span0    = (t9_l0_min !== t9_l0_max);
            span1    = (t9_l1_min !== t9_l1_max);

            // --- count
            if (t9_n !== T9_N_POINTS + 1) begin
                $display("  FAIL count  : %0d TTAP writes, expected %0d",
                         t9_n, T9_N_POINTS + 1);
                errs = errs + 1;
            end else
                $display("  count ok    : %0d TTAP writes (%0d sweep + 1 apply)",
                         t9_n, T9_N_POINTS);

            // --- the shipped fields reached the IP unaltered
            if (t9_bad_fields !== 0) begin
                $display("  FAIL fields : %0d mismatches -- the trainer did not pass eval_top's selects through",
                         t9_bad_fields);
                errs = errs + 1;
            end else
                $display("  fields ok   : every write carried GO, LANE_SEL=%b, BIT_SEL=%b",
                         T9_LANE_SEL, T9_BIT_SEL);

            // --- sweep order
            expect_tap = T9_TAP_LO;
            for (i = 0; i < T9_N_POINTS && i < t9_n; i = i + 1) begin
                if (t9_target[i] !== expect_tap[9:0]) t9_bad_order = t9_bad_order + 1;
                expect_tap = expect_tap + T9_TAP_STEP;
            end
            if (t9_bad_order !== 0) begin
                $display("  FAIL order  : %0d targets out of sequence", t9_bad_order);
                errs = errs + 1;
            end else
                $display("  order ok    : swept %0d..%0d step %0d",
                         T9_TAP_LO, T9_TAP_LO + (T9_N_POINTS-1)*T9_TAP_STEP, T9_TAP_STEP);

            // --- EVERY lane the selection covers moved, and no other one did.
            // With LANE_SEL = 0 that means both lanes, which is the whole point
            // of this pass: the broadcast branch of lane_mask in hyperram_mc is
            // new code and the forced per-lane sweeps never take it.
            $display("  lane span   : lane0 %0d..%0d, lane1 %0d..%0d",
                     t9_l0_min, t9_l0_max, t9_l1_min, t9_l1_max);
            if (!hb_mc_pkg::present) begin
                $display("  NOTE lane   : per-lane taps not checked. Rebuild with +define+HB_MC_TYPE=<hyperram_mc module> to enable.");
            end else begin
                lane_errs = 0;
                for (ln = 0; ln < T9_LANE_N; ln = ln + 1) begin
                    if (eff_mask[ln] && !((ln == 0) ? span0 : span1)) begin
                        $display("  FAIL lane   : lane %0d is selected but never moved", ln);
                        lane_errs = lane_errs + 1;
                    end
                    if (!eff_mask[ln] && ((ln == 0) ? span0 : span1)) begin
                        $display("  FAIL lane   : lane %0d moved but is NOT selected", ln);
                        lane_errs = lane_errs + 1;
                    end
                end
                errs = errs + lane_errs;
                if (lane_errs == 0)
                    $display("  lane ok     : every selected lane moved, no unselected lane did");
            end

            // --- every line the selection names took a move. RWDS is line 8;
            // eval_top leaves it out, so this also catches a BIT_SEL that
            // quietly trains the strobe along with the data.
            if (!hb_tap_pkg::present)
                $display("  NOTE lines  : per-line moves not checked. Rebuild with +define+HB_TAP_TYPE=<hb_tap_ctl module> to enable.");
            else if (hb_tap_pkg::move_seen !== T9_BIT_SEL) begin
                $display("  FAIL lines  : moved=%b, selected=%b. Missing=%b, unexpected=%b",
                         hb_tap_pkg::move_seen, T9_BIT_SEL,
                         T9_BIT_SEL & ~hb_tap_pkg::move_seen,
                         hb_tap_pkg::move_seen & ~T9_BIT_SEL);
                errs = errs + 1;
            end else
                $display("  lines ok    : exactly the selected lines moved (%b)", T9_BIT_SEL);

            // --- every selected lane ended on the tap the trainer reported
            if (t9_n > T9_N_POINTS) begin
                if (t9_target[T9_N_POINTS] !== u_dut.u_tap_trainer.best_tap_o) begin
                    $display("  FAIL apply  : applied %0d but best_tap_o=%0d",
                             t9_target[T9_N_POINTS], u_dut.u_tap_trainer.best_tap_o);
                    errs = errs + 1;
                end else if (hb_mc_pkg::present &&
                             ((eff_mask[0] && l0_after !== u_dut.u_tap_trainer.best_tap_o) ||
                              (T9_LANE_N > 1 && eff_mask[1] &&
                               l1_after !== u_dut.u_tap_trainer.best_tap_o))) begin
                    $display("  FAIL apply  : lane0=%0d lane1=%0d, best_tap_o=%0d",
                             l0_after, l1_after, u_dut.u_tap_trainer.best_tap_o);
                    errs = errs + 1;
                end else
                    $display("  apply ok    : every selected lane centred on tap %0d (window %0d..%0d)",
                             u_dut.u_tap_trainer.best_tap_o,
                             u_dut.u_tap_trainer.win_lo_o,
                             u_dut.u_tap_trainer.win_hi_o);
            end

            // --- verdict. Training every line at once makes the window the
            // INTERSECTION of all of them, so it is legitimately narrower than
            // a single lane's. It still has to exist.
            if (train_pass_o !== 1'b0) begin
                $display("  FAIL verdict: train_pass_o not asserted (map=%b)",
                         u_dut.u_tap_trainer.win_map_o);
                errs = errs + 1;
            end else if (u_dut.u_tap_trainer.win_map_o === {T9_N_POINTS{1'b0}}) begin
                $display("  FAIL window : no tap passed at all");
                errs = errs + 1;
            end else
                $display("  verdict ok  : window %0d..%0d, map=%b",
                         u_dut.u_tap_trainer.win_lo_o, u_dut.u_tap_trainer.win_hi_o,
                         u_dut.u_tap_trainer.win_map_o);

            if (u_dut.u_tap_trainer.bus_err_o !== 1'b0) begin
                $display("  FAIL bus    : bus_err_o set -- a TTAP/TSTAT access was refused");
                errs = errs + 1;
            end

            test_count = test_count + 1;
            if (errs == 0) begin
                $display("[%0t] Tap training, shipped selects PASSED", $time);
                pass_count = pass_count + 1;
            end else begin
                $display("[%0t] Tap training, shipped selects FAILED -- %0d error(s)",
                         $time, errs);
                fail_count = fail_count + 1;
            end
        end
    endtask

    // Every lane the geometry has, forced one at a time with all nine lines --
    // the mechanism. Then eval_top's own selects, unforced -- the policy the
    // board runs. The first proves the trainer CAN address any line; only the
    // second proves the board asks it to address the right ones.
    task run_tap_training_test;
        integer ln;
        begin
            for (ln = 0; ln < T9_LANE_N; ln = ln + 1)
                run_one_lane_training(ln);
            run_default_training();
        end
    endtask

    // =========================================================================
    // Transaction Logging
    // =========================================================================
    always @(posedge ref_clk_i) begin
        if (rst_n_i) begin
            // Log AXI write transactions
            if (dbg_axi_awvalid && dbg_axi_awready) begin
                $display("[%0t] AXI: Write Address Phase", $time);
            end
            if (dbg_axi_wvalid && dbg_axi_wready) begin
                $display("[%0t] AXI: Write Data Phase", $time);
            end
            if (dbg_axi_bvalid) begin
                $display("[%0t] AXI: Write Response", $time);
            end

            // Log AXI read transactions
            if (dbg_axi_arvalid && dbg_axi_arready) begin
                $display("[%0t] AXI: Read Address Phase", $time);
            end
            if (dbg_axi_rvalid && dbg_axi_rready) begin
                $display("[%0t] AXI: Read Data Phase", $time);
            end
        end
    end

    // =========================================================================
    // Watchdog Timer
    // =========================================================================
    // TB_NO_STOP also disarms the watchdog: under tb_all this testbench's 1 ms
    // budget is shorter than the internal suite's, so firing here would kill a
    // run that is progressing perfectly well next door.
    initial begin
        // 1 ms at 200 MHz, scaled up as the HyperBus clock comes down so the
        // watchdog stays behind the per-test budget above rather than firing
        // first and killing a run that was still progressing.
        #(64'd1_000_000_000_000 * TMO_SCALE);
        $display("");
`ifndef TB_NO_STOP
        $display("ERROR: Simulation timeout! Stopping (GUI held)...");
        $display("");
        $stop;
`else
        $display("NOTE: tb_top watchdog expired (TB_NO_STOP -- not stopping)");
        $display("");
`endif
    end

endmodule


// =============================================================================
// hb_ctrl_probe -- bound into the controller, publishes to hb_probe_pkg
// =============================================================================
// Every port here resolves in the target module's own scope, so this file names
// no instance. latency_count and start_latency are both registered on clk_i,
// not on the HyperBus clock, which is why the milestones sample there.
//
// ST_DATA_4_LATENCY gates its data-path sync flags on hardcoded latency_count
// values. They sit a fixed 3/1/0 cycles before the end of the latency period,
// so they are correct for every setting -- but at the 3-clock code the countdown
// starts at exactly 6 and the first one lands on the entry cycle with zero
// slack. Anything below 3 clocks would never reach 6 at all. No legal code goes
// there, so this exists to prove it rather than to catch a known bug.
//
// THE MODULE IS INSIDE THE `ifdef, NOT JUST THE bind. It is only ever brought
// into the design by that bind, so without the guard it is an UNINSTANTIATED
// module -- which makes it a valid top-level design unit. Simulators that pick
// a top automatically then have two candidates, hb_ctrl_probe and tb_top, and
// hb_ctrl_probe sorts first; elaborating it gives a design containing the probe
// and nothing else, with no testbench and no DUT. Keep the two together.
`ifdef HB_CTRL_TYPE
module hb_ctrl_probe (
    input wire       clk_i,
    input wire [3:0] latency,
    input wire [3:0] latency_count,
    input wire       start_latency,
    input wire [7:0] rd_win_start
);
    initial hb_probe_pkg::present = 1'b1;

    always @(posedge clk_i) begin
        hb_probe_pkg::latency      <= latency;
        hb_probe_pkg::rd_win_start <= rd_win_start;
        if (start_latency) begin
            if (latency_count == 4'd6) hb_probe_pkg::ms_seen_6 <= 1'b1;
            if (latency_count == 4'd4) hb_probe_pkg::ms_seen_4 <= 1'b1;
            if (latency_count == 4'd3) hb_probe_pkg::ms_seen_3 <= 1'b1;
        end
    end
endmodule

bind `HB_CTRL_TYPE hb_ctrl_probe u_hb_ctrl_probe (
    .clk_i         (clk_i),
    .latency       (latency),
    .latency_count (latency_count),
    .start_latency (start_latency),
    .rd_win_start  (rd_win_start)
);
`endif


// =============================================================================
// hb_mc_probe -- bound into hyperram_mc, publishes the per-lane taps
// =============================================================================
// tap_current_lane is an internal wire of the IP's top module, so Test 9 can
// only see it through a bind. LANE_N comes from the bound scope, which is why
// the copy is a loop over lanes rather than one assignment: the signal is
// LANE_N*10 bits and the package field is a fixed 20, and a zero-width pad
// would be illegal when LANE_N is 2.
//
// Same `ifdef discipline as hb_ctrl_probe above: the module is inside the
// guard, not just the bind, so it never becomes an uninstantiated -- and
// therefore top-level-eligible -- design unit.
`ifdef HB_MC_TYPE
module hb_mc_probe #(
    parameter integer LANE_N = 1
) (
    input wire [LANE_N*10-1:0] tap_current_lane
);
    integer li;
    initial hb_mc_pkg::present = 1'b1;
    always @(*) begin
        hb_mc_pkg::tap_current_lane = 20'b0;
        for (li = 0; li < LANE_N && li < 2; li = li + 1)
            hb_mc_pkg::tap_current_lane[li*10 +: 10] = tap_current_lane[li*10 +: 10];
    end
endmodule

bind `HB_MC_TYPE hb_mc_probe #(.LANE_N(LANE_N)) u_hb_mc_probe (
    .tap_current_lane (tap_current_lane)
);
`endif


// =============================================================================
// hb_tap_probe -- bound into every hb_tap_ctl, records which lines moved
// =============================================================================
// move is `grp & {9{move_cmd}}` in hb_tap_ctl, so a set bit means that line's
// delay cell was actually pulsed. Sticky, because a move is a short pulse and
// the test samples long after it.
`ifdef HB_TAP_TYPE
module hb_tap_probe (
    input wire       clk,
    input wire [8:0] move
);
    initial hb_tap_pkg::present = 1'b1;
    always @(posedge clk) hb_tap_pkg::move_seen <= hb_tap_pkg::move_seen | move;
endmodule

bind `HB_TAP_TYPE hb_tap_probe u_hb_tap_probe (.clk(clk), .move(move));
`endif

