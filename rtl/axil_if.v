// -----------------------------------------------------------------------------
//   Copyright (c) 2025 by Lattice Semiconductor Corporation
//   ALL RIGHTS RESERVED
//   Subject to Lattice's Software License Agreement
// -----------------------------------------------------------------------------

// =============================================================================
// FILE DETAILS
// Project : <Hyperram>
// File : axil_if.v
// Title :
// Dependencies : 1.
//              : 2.
// Description : AXI4-Lite configuration slave and the IP's register file.
//
// Holds every software-visible register and bridges them to the rest of the
// controller as flat wires. All of it runs on S_AXI_ACLK (the system clock);
// signals that belong to the HyperBus clock domain are synchronised inside
// hyperbus_controller, not here.
//
// Register groups:
//   CSR          status flags, read-only
//   MBAR0/1      memory base address per device
//   MCR0/1       per-device mode: burst length, CRT, device type
//   MTR/MTR_EXT  HyperRAM timing parameters (latency, tCSH, tRWR, tCSM, ...)
//   CCR          controller configuration
//   DPCR         data path control
//   IPCFG        how the IP was built: clocks, geometry, family, training
//   TTAP/TSTAT   read-delay tap training: target, lane select, bit select,
//                go / status
//   TLINE        one read-delay line's position, by line number
//   TWIN         the passing window software recorded for that line
//   TOBS         RWDS observation: captured pattern, error count, drift
//
// Writes are byte-enabled through apply_wstrb so a partial write preserves
// the untouched bytes. Reads are single-cycle out of a case on the word
// address. The AXI handshake is the standard two-cycle Lite pattern: one
// write accepted at a time, reads accepted whenever RVALID is clear -- except
// that with read training nothing is accepted until the line entries behind
// TLINE and TWIN are initialised, 9 clocks per lane after reset.
//
// An access that is not to a register answers SLVERR and has no effect:
// offsets with nothing behind them (0x3C, and everything above it in the
// 4 KB window), writes to the read-only CSR, IPCFG and TSTAT, an MTR write
// whose latency code the device cannot run at HYPERBUS_CLOCK_MHZ, a TLINE
// write naming a line the IP does not have, a TTAP write with GO while a move
// is pending (until its TSTAT.DONE) or the tap engine is busy, and, without
// read training (RD_TRAINING_EN = 0), any access to TTAP, TSTAT, TLINE, TWIN
// or TOBS.
// Such a write changes no bit of any register; such a read returns 0.
// =============================================================================
// REVISION HISTORY
// Version : 1.0
// Author(s) : Yibin
// Mod. Date : 09/17/2022
// Changes Made : Initial version of RTL
// -----------------------------------------------------------------------------
// Version : 1.1
// Author(s) :
// Mod. Date :
// Changes Made :
// =============================================================================
module axil_if #(
    parameter C_AXI_ADDR_WIDTH     = 32,
    parameter C_AXI_DATA_WIDTH     = 32,
    parameter SYSBUS_CLOCK_MHZ     = 150,
    // Bounds the latency codes MTR[3:0] accepts; see legal_latency.
    parameter HYPERBUS_CLOCK_MHZ   = 200,
    parameter TVCS_10US            = 15,
    // Reset value for MTR[3:0]. The controller programs CR0 from this during
    // init, so the register must come up reading what the hardware actually
    // uses -- see the MTR reset below.
    parameter integer INITIAL_LATENCY = 2,
    // Reported in IPCFG. The geometry also sets how many lines TLINE has.
    parameter HYPERRAM_NUM         = 2,
    parameter DQ_IO_NUM            = 8,
    parameter ARCH                 = "LIFCL",
    parameter RD_TRAINING_EN       = 1
  ) (
      input  wire                          S_AXI_ACLK,
      input  wire                          S_AXI_ARESETN,
            //
      input  wire                          S_AXI_AWVALID,
      output wire                          S_AXI_AWREADY,
      input  wire [C_AXI_ADDR_WIDTH-1:0]   S_AXI_AWADDR,
      input  wire [2:0]                    S_AXI_AWPROT,
            //
      input  wire                          S_AXI_WVALID,
      output wire                          S_AXI_WREADY,
      input  wire [C_AXI_DATA_WIDTH-1:0]   S_AXI_WDATA,
      input  wire [C_AXI_DATA_WIDTH/8-1:0] S_AXI_WSTRB,
            //
      output wire                          S_AXI_BVALID,
      input  wire                          S_AXI_BREADY,
      output wire [1:0]                    S_AXI_BRESP,
            //
      input  wire                          S_AXI_ARVALID,
      output wire                          S_AXI_ARREADY,
      input  wire [C_AXI_ADDR_WIDTH-1:0]   S_AXI_ARADDR,
      input  wire [2:0]                    S_AXI_ARPROT,
            //
      output wire                          S_AXI_RVALID,
      input  wire                          S_AXI_RREADY,
      output wire [C_AXI_DATA_WIDTH-1:0]   S_AXI_RDATA,
      output wire [1:0]                    S_AXI_RRESP,

      //design inputs
      input  wire        csr_wrstoerr,        // CSR[26] RSTO Error in Write Transaction
      input  wire        csr_wtrserr,         // CSR[25] Transaction Error (AXI protocol) in Write Transaction
      input  wire        csr_wdecerr,         // CSR[24] Transaction Error (access address) in Write Transaction
      input  wire        csr_wact,            // CSR[16] Write Transaction Active
      input  wire        csr_rdsstall,        // CSR[11] RDS Stall Error in Read Transaction
      input  wire        csr_rrstoerr,        // CSR[10] RSTO Error in Read Transaction
      input  wire        csr_rtrserr,         // CSR[9] Transaction Error (AXI protocol) in Read Transaction
      input  wire        csr_rdecerr,         // CSR[8] Transaction Error (access address) in Read Transaction
      input  wire        csr_rsamperr,        // CSR[7] Transaction Error (RWDS sampling) in Read Transaction
      input  wire        csr_ract,            // CSR[0] Read Transaction Active
      //For CS0
      output wire [7:0]  mbar0_offset,  //MBAR0[31:24] Offset address to differentiate CS0 and CS1
      output wire        mcr0_maxen,    //MCR0[31]    Maximum Length Enable
      output wire        mcr0_maxlen,   //MCR0[26:18] Maximum Length
      input  wire        mcr0_crt,      //MCR0[5] Memory/Register space, equal to CA [46] bit in command/address cycle
      output wire        mcr0_devtype,  //MCR0[4] device type

      //For CS1
      output wire [7:0]  mbar1_offset,  //MBAR1[31:24] Offset address to differentiate CS0 and CS1
      output wire        mcr1_maxen,    //MCR1[31]    Maximum Length Enable
      output wire        mcr1_maxlen,   //MCR1[26:18] Maximum Length
      input  wire        mcr1_crt,      //MCR1[5] Memory/Register space, equal to CA [46] bit in command/address cycle
      output wire        mcr1_devtype,  //MCR1[4] device type

      //shared timing parameters
      output wire [3:0]  mtr_rcshi,    //MTR[31:28] Read Chip Select High Between Operations
      output wire [3:0]  mtr_wcshi,    //MTR[27:24] Read Chip Select High Between Operations
      output wire [3:0]  mtr_rcss,     //MTR[23:20] Read Chip Select Setup to next CK Rising Edge
      output wire [3:0]  mtr_wcss,     //MTR[19:16] Write Chip Select Setup to next CK Rising Edge
      output wire [3:0]  mtr_rcsh,     //MTR[15:12] Read Chip Select Setup to next CK Falling Edge
      output wire [3:0]  mtr_wcsh,     //MTR[11:8] Write Chip Select Setup to next CK Falling Edge
      output wire [3:0]  mtr_latency,  //MTR[3:0] Latency Cycle for HyperRAM
      output wire [15:0] mtr_ext_tvcs, //mtr_ext[31:16] power up initialization
      output wire [1:0]  mtr_ext_tdsv, //mtr_ext[15:14] Data Strobe Valid
      output wire [1:0]  mtr_ext_tdsz, //mtr_ext[13:12] Chip Select Inactive to RWDS HI-Z
      output wire [1:0]  mtr_ext_toz,  //mtr_ext[11:10] Chip Select Inactive to DQ HI-Z
      output wire [1:0]  mtr_ext_tcsm, //mtr_ext[9:8] HyperRAM Chip Select Maximum LOW Time
      output wire [1:0]  mtr_ext_trwr, //mtr_ext[7:6] HyperRAM Read-Write Recovery Time

      output wire [1:0]  ccr_ram_size,           //CCR[31:30] hyperram size
      output wire [1:0]  ccr_mode,               //CCR[29:28] mode
      output wire        ccr_dynamic_latency_en, //CCR[27] dynamic latency enable
      // CCR[26] RE-INIT. Write 1 to re-run the CR0/CR1 programming so a new
      // MTR[3:0] takes effect. Self-clearing: the controller pulses
      // ccr_reinit_ack when it accepts, and the bit reads 1 until then, so
      // software can poll it. Both sides are on S_AXI_ACLK, so no CDC.
      output wire        ccr_reinit_req,         //CCR[26] re-initialise request
      input  wire        ccr_reinit_ack,         //controller accepted it

      output wire [7:0]  dpcr_dq_bit_sel,        //DPCR[31:24] enable the corresponding data bit for data path delay adjustment
      output wire        dpcr_dir,               //DPCR[23] direcion
      output wire        dpcr_loadn,             //DPCR[22] load
      output wire [1:0]  dpcr_coarse,            //DPCR[21:20] coarse delay control

      // 0x24 TTAP, 0x28 TSTAT, 0x30 TOBS, 0x34 TLINE, 0x38 TWIN.
      // TSTAT[2] is the controller cap (target clamped to the family maximum).
      // TSTAT[15] is the delay cell CFLAG, a level, masked to the selected slices.
      // TSTAT[16] is RESERVED and reads 0. It was PHY_READY, which reported
      // that the internal PLL had locked and the PHY had come out of reset.
      // With clock generation outside the IP there is no such transition to
      // report -- rst_n is only released once the clocks are stable, so the bit
      // could never be observed low. It reads 0 rather than 1 so firmware that
      // still polls it for 1 hangs visibly instead of passing by accident.
      // The word index is awskd_addr[3:0]; 0x20 is DPCR (4'b1000), so these
      // are the next free words.
      //
      // TTAP[30:25] LANE_SEL -- which lanes a move applies to, one bit per
      // lane, bit n = lane n. ZERO MEANS ALL LANES, so software written before
      // this field existed, which left these bits clear, still broadcasts and
      // behaves exactly as it did. TTAP[24:16] BIT_SEL continues to select the
      // bit position WITHIN a lane (DQ0..DQ7, and RWDS as line 8), so a move is
      // addressed as (lane, bit): LANE_SEL picks the lanes, BIT_SEL the lines
      // inside them.
      //
      // The field is six bits because a lane mask is only useful up to the
      // lanes that exist; hyperram_mc masks it down to LANE_N and a bit above
      // that is ignored. TSTAT's TAP_CURRENT reports the LOWEST selected lane,
      // so a per-lane read-back is a LANE_SEL write followed by a TSTAT read.
      output wire [9:0]  ttap_target,
      output wire [8:0]  ttap_bit_sel,
      output wire [5:0]  ttap_lane_sel,
      output wire        ttap_go,
      input  wire        tstat_busy,
      input  wire        tstat_done,
      input  wire        tstat_at_limit,
      input  wire        tstat_cflag,
      input  wire [9:0]  tstat_tap_current,
      // A move is pending or the tap engine is busy: a TTAP GO is refused.
      input  wire        tap_go_block_i,
      input  wire [3:0]  tobs_pattern,
      input  wire [7:0]  tobs_err_cnt,
      input  wire        tobs_drift,
      // [14:13] the word grouping lane 1 / lane 0 used on the last read:
      // 1 = first beat in the rising-edge sample ("early"), 0 = "late".
      input  wire [1:0]  tobs_grp,
      output wire        tobs_drift_clr,
      // TLINE.LINE, and the position the controller keeps for that line.
      // While the controller initialises its line entries after reset
      // (tline_init_i, entry tline_init_addr_i) this module clears the same
      // entry of TWIN and takes no access.
      output wire [4:0]  tline_line_o,
      input  wire [9:0]  tline_pos_i,
      input  wire        tline_init_i,
      input  wire [4:0]  tline_init_addr_i
);

      ////////////////////////////////////////////////////////////////////////
      //
      // Register/wire signal declarations
      // {{{
      ////////////////////////////////////////////////////////////////////////
      //
      localparam ADDRLSB = $clog2(C_AXI_DATA_WIDTH)-3;

      wire i_reset = !S_AXI_ARESETN;

      wire                                axil_write_ready;
      wire [C_AXI_ADDR_WIDTH-ADDRLSB-1:0] awskd_addr;
      //
      wire [C_AXI_DATA_WIDTH-1:0]         wskd_data;
      wire [C_AXI_DATA_WIDTH/8-1:0]       wskd_strb;
      reg                                 axil_bvalid;
      //
      wire                                axil_read_ready;
      wire [C_AXI_ADDR_WIDTH-ADDRLSB-1:0] arskd_addr;
      reg  [C_AXI_DATA_WIDTH-1:0]         axil_read_data;
      reg                                 axil_read_valid;

      //user registers
      `define CSR_OFFSET     4'b0000
      `define MBAR0_OFFSET   4'b0001
      `define MBAR1_OFFSET   4'b0010
      `define MCR0_OFFSET    4'b0011
      `define MCR1_OFFSET    4'b0100
      `define MTR_OFFSET     4'b0101
      `define MTR_EXT_OFFSET 4'b0110
      `define CCR_OFFSET     4'b0111
      `define DPCR_OFFSET    4'b1000
      `define TTAP_OFFSET    4'b1001
      `define TSTAT_OFFSET   4'b1010
      `define IPCFG_OFFSET   4'b1011
      `define TOBS_OFFSET    4'b1100
      `define TLINE_OFFSET   4'b1101
      `define TWIN_OFFSET    4'b1110
      wire [31:0] csr;      //0x00 CSR     - Controller Status Register
      reg [31:0]  mbar0;    //0x04 MBAR0   - CS0 Memory Base Address Register
      reg [31:0]  mbar1;    //0x08 MBAR1   - CS1 Memory Base Address Register
      reg [31:0]  mcr0;     //0x0C MCR0    - CS0 Memory Configuration Register
      reg [31:0]  mcr1;     //0x10 MCR1    - CS1 Memory Configuration Register
      reg [31:0]  mtr;      //0x14 MTR     - Memory Timing
      reg [31:0]  mtr_ext;  //0x18 MTR_EXD - Memory Timing Extend
      reg [31:0]  ccr;      //0x1C CCR     - Controller Configuration Register
      reg [31:0]  dpcr;     //0x20 DPCR    - Data Path Calibration Register
      reg [31:0]  ttap;     //0x24 TTAP    - tap command
      reg         ttap_go_r;
      reg         tobs_drift_clr_r;
      reg [4:0]   tline;    //0x34 TLINE   - line select, for TLINE.POS and TWIN
      wire [19:0] twin_rd;  //0x38 TWIN    - {MAX, MIN} of the selected line

      // IPCFG (0x2C), constant: [7:0] HyperBus clock MHz, [15:8] system
      // clock MHz, [17:16] geometry (0 one x8 device, 1 two x8 devices,
      // 2 one x16 device), [18] Avant, [19] read training built.
      localparam [1:0]  GEOMETRY = (DQ_IO_NUM == 16) ? 2'd2 : (HYPERRAM_NUM == 2) ? 2'd1 : 2'd0;
      localparam [7:0]  SYS_MHZ  = SYSBUS_CLOCK_MHZ;
      localparam [7:0]  HB_MHZ   = HYPERBUS_CLOCK_MHZ;
      localparam [31:0] IPCFG    = {12'd0, (RD_TRAINING_EN != 0), (ARCH == "LAV-AT"), GEOMETRY,
                                    SYS_MHZ, HB_MHZ};
      // Lines TLINE can name: nine per lane, lane*9 + line, RWDS as line 8.
      localparam [7:0] LINES = ((HYPERRAM_NUM == 2) || (DQ_IO_NUM == 16)) ? 8'd18 : 8'd9;

      wire [31:0] wskd_csr;
      wire [31:0] wskd_mbar0;
      wire [31:0] wskd_mbar1;
      wire [31:0] wskd_mcr0;
      wire [31:0] wskd_mcr1;
      wire [31:0] wskd_mtr;
      wire [31:0] wskd_mtr_ext;
      wire [31:0] wskd_ccr;
      wire [31:0] wskd_dpcr;
      wire [31:0] wskd_ttap;
      wire [31:0] wskd_tobs;
      wire [31:0] wskd_tline;
      wire [31:0] wskd_twin;
      ////////////////////////////////////////////////////////////////////////
      //
      // AXI-lite signaling
      //
      ////////////////////////////////////////////////////////////////////////
      // Write signaling
      // Write address/data handshake. AW and W are accepted together in a
      // single cycle, and only when any previous response has been taken --
      // so at most one write is ever in flight.
      reg axil_awready;
      initial axil_awready = 1'b0;

      always @(posedge S_AXI_ACLK)
        if (!S_AXI_ARESETN)
          axil_awready <= 1'b0;
        else
          axil_awready <= !axil_awready
                            && (S_AXI_AWVALID && S_AXI_WVALID)
                            && (!S_AXI_BVALID || S_AXI_BREADY)
                            && !tline_init_i;

      assign S_AXI_AWREADY = axil_awready;
      assign S_AXI_WREADY  = axil_awready;

      assign awskd_addr = S_AXI_AWADDR[C_AXI_ADDR_WIDTH-1:ADDRLSB];
      assign wskd_data  = S_AXI_WDATA;
      assign wskd_strb  = S_AXI_WSTRB;

      assign axil_write_ready = axil_awready;

      // Access checks. The register decode looks only at the word offset,
      // bits 5:2, so the in-window check on bits 11:6 is what stops the
      // sixteen registers repeating every 64 bytes through the 4 KB window.
      wire aw_in_map = (awskd_addr[9:4] == 6'd0);
      wire ar_in_map = (arskd_addr[9:4] == 6'd0);
      wire wr_err = !aw_in_map || !reg_writable(awskd_addr[3:0])
                  || ((awskd_addr[3:0] == `MTR_OFFSET) && !legal_latency(wskd_mtr[3:0]))
                  || ((awskd_addr[3:0] == `TLINE_OFFSET) && (wskd_tline[7:0] >= LINES))
                  || ((awskd_addr[3:0] == `TTAP_OFFSET) && wskd_ttap[31] && tap_go_block_i);
      wire rd_err = !ar_in_map || !reg_readable(arskd_addr[3:0]);

      // Write response, OKAY or SLVERR, settled when the write is taken.
      initial axil_bvalid = 0;
      reg axil_bresp_err;
      initial axil_bresp_err = 0;

      always @(posedge S_AXI_ACLK)
        if (i_reset) begin
          axil_bvalid    <= 0;
          axil_bresp_err <= 0;
        end else if (axil_write_ready) begin
          axil_bvalid    <= 1;
          axil_bresp_err <= wr_err;
        end else if (S_AXI_BREADY)
          axil_bvalid <= 0;

      assign S_AXI_BVALID = axil_bvalid;
      assign S_AXI_BRESP  = {axil_bresp_err, 1'b0};   // 2'b10 SLVERR, 2'b00 OKAY

      // Read signaling
      reg axil_arready;
      always @(*)
        axil_arready = !S_AXI_RVALID && !tline_init_i;

      assign arskd_addr = S_AXI_ARADDR[C_AXI_ADDR_WIDTH-1:ADDRLSB];
      assign S_AXI_ARREADY = axil_arready;
      assign axil_read_ready = (S_AXI_ARVALID && S_AXI_ARREADY);

      initial axil_read_valid = 1'b0;
      always @(posedge S_AXI_ACLK)
        if (i_reset)
          axil_read_valid <= 1'b0;
        else if (axil_read_ready)
          axil_read_valid <= 1'b1;
        else if (S_AXI_RREADY)
          axil_read_valid <= 1'b0;

      // Read response, registered with the read data below.
      reg axil_rresp_err;
      initial axil_rresp_err = 0;

      assign S_AXI_RVALID = axil_read_valid;
      assign S_AXI_RDATA  = axil_read_data;
      assign S_AXI_RRESP  = {axil_rresp_err, 1'b0};   // 2'b10 SLVERR, 2'b00 OKAY

      ////////////////////////////////////////////////////////////////////////
      //
      // Timing Data
      //
      ////////////////////////////////////////////////////////////////////////
      localparam  real    SYSBUS_CLOCK_PERIOD_NS = 1000.0 / SYSBUS_CLOCK_MHZ;
      //power-up reset time
      localparam  integer MEM_TVCS = SYSBUS_CLOCK_MHZ * TVCS_10US * 10;

      ////////////////////////////////////////////////////////////////////////
      //
      // AXI-lite register logic
      //
      ////////////////////////////////////////////////////////////////////////
      // Byte-enable merge for every writable register: bytes whose strobe is
      // clear keep their old value. Doing it once here keeps the write case
      // statement below to a plain assignment per register.
      // apply_wstrb(old_data, new_data, write_strobes)

      assign wskd_mbar0    = apply_wstrb(mbar0,    wskd_data, wskd_strb);
      assign wskd_mbar1    = apply_wstrb(mbar1,    wskd_data, wskd_strb);
      assign wskd_mcr0     = apply_wstrb(mcr0,     wskd_data, wskd_strb);
      assign wskd_mcr1     = apply_wstrb(mcr1,     wskd_data, wskd_strb);
      assign wskd_mtr      = apply_wstrb(mtr,      wskd_data, wskd_strb);
      assign wskd_mtr_ext  = apply_wstrb(mtr_ext,  wskd_data, wskd_strb);
      assign wskd_ccr      = apply_wstrb(ccr,      wskd_data, wskd_strb);
      assign wskd_dpcr     = apply_wstrb(dpcr,     wskd_data, wskd_strb);
      assign wskd_ttap     = apply_wstrb(ttap,     wskd_data, wskd_strb);
      assign wskd_tobs     = apply_wstrb(32'd0,    wskd_data, wskd_strb);
      assign wskd_tline    = apply_wstrb({27'd0, tline}, wskd_data, wskd_strb);
      assign wskd_twin     = apply_wstrb({6'd0, twin_rd[19:10], 6'd0, twin_rd[9:0]},
                                         wskd_data, wskd_strb);

      // Register write port. One case on the word address; each register
      // takes its strobe-merged value. Reset values are the IP defaults.
      always @(posedge S_AXI_ACLK) begin
        if (i_reset) begin
            mbar0   <= 0;
            mbar1   <= 0;
            mcr0    <= 0;
            mcr1    <= 0;
            // MTR[3:0] resets to INITIAL_LATENCY so the field reads back the
            // value the controller actually programs into CR0, rather than a
            // flat 0 that is a lie whenever INITIAL_LATENCY is non-zero.
            // A write to this field does NOT take effect immediately: CR0 is
            // written once during init, and the controller latches the value
            // into a shadow at that point. See CCR re-init.
            // All other MTR fields reset to 0, as before; INITIAL_LATENCY is
            // 0..15 so this lands entirely in [3:0].
            mtr     <= INITIAL_LATENCY;
            // tVCS power-up wait.  NOTE: the s80ks2564 / s27ks0641 vendor
            // simulation models hold PoweredUp=0 until tdevice_VCS (150 us) of
            // absolute time and IGNORE all bus activity -- including the one-shot
            // CR0/CR1 register writes issued during init -- until then.  A
            // shortened RTL_SIM tVCS (formerly 160 cycles) made the controller
            // run the CR writes at ~3 us, well before PoweredUp, so the model
            // silently dropped them and Config_reg* stayed at POR defaults.
            // Use the real MEM_TVCS in sim too so init completes after the model
            // powers up (this matches hardware behaviour).
            mtr_ext[31:16] <= MEM_TVCS;
            mtr_ext[15:0] <= 0;
            ccr     <= 0;
            dpcr    <= 0;
            ttap    <= 0;
            ttap_go_r <= 1'b0;
            tobs_drift_clr_r <= 1'b0;
            tline   <= 0;
        end else if (axil_write_ready && !wr_err) begin
            case(awskd_addr[3:0])
              `MBAR0_OFFSET   : mbar0    <= wskd_mbar0;
              `MBAR1_OFFSET   : mbar1    <= wskd_mbar1;
              `MCR0_OFFSET    : mcr0     <= {wskd_mcr0[31:6], mcr0_crt, wskd_mcr0[4:0]};
              `MCR1_OFFSET    : mcr1     <= {wskd_mcr1[31:6], mcr1_crt, wskd_mcr1[4:0]};
              `MTR_OFFSET     : mtr      <= wskd_mtr;
              `MTR_EXT_OFFSET : mtr_ext  <= wskd_mtr_ext;
              `CCR_OFFSET     : ccr      <= wskd_ccr;
              `DPCR_OFFSET    : dpcr     <= wskd_dpcr;
              `TTAP_OFFSET    : ttap     <= {1'b0, wskd_ttap[30:0]};
              `TLINE_OFFSET   : tline    <= wskd_tline[4:0];
            endcase
            ttap_go_r        <= (awskd_addr[3:0] == `TTAP_OFFSET)  && wskd_ttap[31];
            tobs_drift_clr_r <= (awskd_addr[3:0] == `TOBS_OFFSET)  && wskd_tobs[12];
        end
       else begin
            mcr0[5] <= mcr0_crt;
            mcr1[5] <= mcr1_crt;
            ttap_go_r <= 1'b0;
            tobs_drift_clr_r <= 1'b0;
       end

        // CCR[26] self-clear. Placed after the write case so the acknowledge
        // wins if a write and an ack land on the same cycle -- the controller
        // has already taken the request at that point, and leaving the bit set
        // would queue a second, unwanted re-init.
        if (ccr_reinit_ack)
          ccr[26] <= 1'b0;
      end

      // Register read port. Combinational select registered once, so read
      // data is available the cycle after the address is accepted.
      always @(posedge S_AXI_ACLK)
        if (!S_AXI_ARESETN)
          axil_rresp_err <= 1'b0;
        else if (!S_AXI_RVALID || S_AXI_RREADY)
          axil_rresp_err <= rd_err;

      always @(posedge S_AXI_ACLK)
        if (!S_AXI_RVALID || S_AXI_RREADY) begin
          case(arskd_addr[3:0])
            `CSR_OFFSET     : axil_read_data <= csr;
            `MBAR0_OFFSET   : axil_read_data <= {mbar0[31:24], 24'b0};
            `MBAR1_OFFSET   : axil_read_data <= {mbar1[31:24], 24'b0};
            `MCR0_OFFSET    : axil_read_data <= {mcr0[31], 4'b0, mcr0[26:18], 12'b0, mcr0[5], mcr0[4], 4'b0};
            `MCR1_OFFSET    : axil_read_data <= {mcr1[31], 4'b0, mcr1[26:18], 12'b0, mcr1[5], mcr1[4], 4'b0};
            `MTR_OFFSET     : axil_read_data <= {mtr[31:28], mtr[27:24], mtr[23:20], mtr[19:16], mtr[15:12], mtr[11:8], 4'b0, mtr[3:0]};
            `MTR_EXT_OFFSET : axil_read_data <= {mtr_ext[31:16], mtr_ext[15:14], mtr_ext[13:12], mtr_ext[11:10], mtr_ext[9:8], mtr_ext[7:6], 6'b0};
            `CCR_OFFSET     : axil_read_data <= {ccr[31:30], ccr[29:28], ccr[27], ccr[26], 26'b0};
            `DPCR_OFFSET    : axil_read_data <= {dpcr[31:24], dpcr[23], dpcr[22], dpcr[21:20], 20'b0};
            `TTAP_OFFSET    : axil_read_data <= {1'b0, ttap[30:25], ttap[24:16], 6'b0, ttap[9:0]};
            // [16] is the RESERVED former PHY_READY and is part of the 16'b0.
            `TSTAT_OFFSET   : axil_read_data <= {16'b0, tstat_cflag, 2'b0, tstat_tap_current, tstat_at_limit, tstat_done, tstat_busy};
            `TOBS_OFFSET    : axil_read_data <= {17'b0, tobs_grp, tobs_drift, tobs_err_cnt, tobs_pattern};
            `IPCFG_OFFSET   : axil_read_data <= IPCFG;
            `TLINE_OFFSET   : axil_read_data <= {6'b0, tline_pos_i, 11'b0, tline};
            `TWIN_OFFSET    : axil_read_data <= {6'b0, twin_rd[19:10], 6'b0, twin_rd[9:0]};
            // 0x3C has no register behind it.
            default         : axil_read_data <= 32'h0;
          endcase
          if (rd_err)
            axil_read_data <= 0;
        end

      // TWIN storage: MIN and MAX for every line, at TLINE.LINE. Software's
      // record, written and read only through TWIN. One block RAM, which
      // reset cannot clear: it is cleared entry by entry as the controller
      // initialises its own, while no access is taken. The read is
      // registered, so twin_rd follows TLINE.LINE one clock later -- never
      // late for an access, as two writes are at least two clocks apart and
      // a read issued after a write's response is later still.
      generate
        if (RD_TRAINING_EN != 0) begin : g_twin
          reg [19:0] twin_mem [0:31] /* synthesis syn_ramstyle = "block_ram" */;
          reg [19:0] twin_q;
          wire       twin_we = tline_init_i ||
                               (axil_write_ready && !wr_err && (awskd_addr[3:0] == `TWIN_OFFSET));

          always @(posedge S_AXI_ACLK) begin
            if (twin_we)
              twin_mem[tline_init_i ? tline_init_addr_i : tline] <=
                tline_init_i ? 20'd0 : {wskd_twin[25:16], wskd_twin[9:0]};
            twin_q <= twin_mem[tline];
          end
          assign twin_rd = twin_q;
        end else begin : g_no_twin
          assign twin_rd = 20'd0;
        end
      endgenerate

      // MTR[3:0] takes a latency code only if the device defines it and it
      // covers the device's access time at HYPERBUS_CLOCK_MHZ, per the
      // HyperRAM speed-grade table: 3 clocks up to 85 MHz, 4 up to 104 MHz,
      // 5 up to 133 MHz, 6 up to 166 MHz, 7 at any supported clock. Neither a
      // reserved code nor a short one is caught by the device -- it takes
      // whatever CR0 is given -- so this is the one place to refuse them.
      function legal_latency;
        input [3:0] code;
        case (code)
          4'b1110: legal_latency = (HYPERBUS_CLOCK_MHZ <= 85);
          4'b1111: legal_latency = (HYPERBUS_CLOCK_MHZ <= 104);
          4'b0000: legal_latency = (HYPERBUS_CLOCK_MHZ <= 133);
          4'b0001: legal_latency = (HYPERBUS_CLOCK_MHZ <= 166);
          4'b0010: legal_latency = 1'b1;
          default: legal_latency = 1'b0;
        endcase
      endfunction

      // Registers software may write, and those it may only read. CSR, IPCFG
      // and TSTAT are status; every other offset in the decode is unmapped.
      // The training registers exist only with read training.
      function reg_writable;
        input [3:0] off;
        case (off)
          `MBAR0_OFFSET, `MBAR1_OFFSET, `MCR0_OFFSET, `MCR1_OFFSET, `MTR_OFFSET,
          `MTR_EXT_OFFSET, `CCR_OFFSET, `DPCR_OFFSET:
                   reg_writable = 1'b1;
          `TTAP_OFFSET, `TOBS_OFFSET, `TLINE_OFFSET, `TWIN_OFFSET:
                   reg_writable = (RD_TRAINING_EN != 0);
          default: reg_writable = 1'b0;
        endcase
      endfunction

      function reg_readable;
        input [3:0] off;
        reg_readable = reg_writable(off) || (off == `CSR_OFFSET) || (off == `IPCFG_OFFSET)
                    || ((off == `TSTAT_OFFSET) && (RD_TRAINING_EN != 0));
      endfunction

      // Returns new_data for each byte whose strobe is set, old_data for the
      // rest.
      function [C_AXI_DATA_WIDTH-1:0] apply_wstrb;
        input [C_AXI_DATA_WIDTH-1:0]   prior_data;
        input [C_AXI_DATA_WIDTH-1:0]   new_data;
        input [C_AXI_DATA_WIDTH/8-1:0] wstrb;

        integer k;
        for(k=0; k<C_AXI_DATA_WIDTH/8; k=k+1)
          begin
            apply_wstrb[k*8 +: 8]
              = wstrb[k] ? new_data[k*8 +: 8] : prior_data[k*8 +: 8];
          end
      endfunction

      // CSR is assembled from individual status bits rather than stored as a
      // word, because its bits come from the controller.
      assign csr[31:27]    = 5'b0;
      assign csr[26]       = csr_wrstoerr;
      assign csr[25]       = csr_wtrserr;
      assign csr[24]       = csr_wdecerr;
      assign csr[23:17]    = 7'b0;
      assign csr[16]       = csr_wact;
      assign csr[15:12]    = 4'b0;
      assign csr[11]       = csr_rdsstall;
      assign csr[10]       = csr_rrstoerr;
      assign csr[9]        = csr_rtrserr;
      assign csr[8]        = csr_rdecerr;
      assign csr[7]        = csr_rsamperr;
      assign csr[6:1]      = 6'b0;
      assign csr[0]        = csr_ract;

      assign mbar0_offset  = mbar0[31:24];
      assign mcr0_maxen    = mcr0[31]    ;
      assign mcr0_maxlen   = mcr0[26:18] ;
      assign mcr0_devtype  = mcr0[4]     ;
      assign mbar1_offset  = mbar1[31:24];
      assign mcr1_maxen    = mcr1[31]    ;
      assign mcr1_maxlen   = mcr1[26:18] ;
      assign mcr1_devtype  = mcr1[4]     ;

      assign mtr_rcshi    = mtr[31:28] ;
      assign mtr_wcshi    = mtr[27:24] ;
      assign mtr_rcss     = mtr[23:20] ;
      assign mtr_wcss     = mtr[19:16] ;
      assign mtr_rcsh     = mtr[15:12] ;
      assign mtr_wcsh     = mtr[11:8]  ;
      assign mtr_latency  = mtr[3:0]   ;
      assign mtr_ext_tvcs = mtr_ext[31:16];
      assign mtr_ext_tdsv = mtr_ext[15:14];
      assign mtr_ext_tdsz = mtr_ext[13:12];
      assign mtr_ext_toz  = mtr_ext[11:10];
      assign mtr_ext_tcsm = mtr_ext[9:8];
      assign mtr_ext_trwr = mtr_ext[7:6];

      assign ccr_ram_size           = ccr[31:30];
      assign ccr_mode               = ccr[29:28];
      // CCR[27] -- RESERVED, NOT IMPLEMENTED. Reads back what was written but
      // has no effect on the hardware. It was intended to drive CR0[3], which
      // selects variable (0) instead of fixed (1) latency, but the controller
      // hardcodes CR0[3] = 1 for two reasons:
      //   - the read-capture window (rd_win_start in hyperbus_controller)
      //     depends on a deterministic arrival beat, which only fixed 2x
      //     latency provides; under variable latency the device can return
      //     beat 0 a whole latency period early and the window collapses;
      //   - with two HyperRAMs one access can need single and the other double
      //     latency, desynchronising the lanes.
      // Honouring this bit would require redesigning read capture. Left
      // connected so the port list is stable; do not rely on it.
      assign ccr_reinit_req         = ccr[26]   ;
      assign ccr_dynamic_latency_en = ccr[27]   ;

      assign dpcr_dq_bit_sel        = dpcr[31:24];
      assign dpcr_dir               = dpcr[23];
      assign dpcr_loadn             = dpcr[22];
      assign dpcr_coarse            = dpcr[21:20];

      assign ttap_target    = ttap[9:0];
      assign ttap_bit_sel   = ttap[24:16];
      // [30:25] was already preserved through write and read-back, so exposing
      // it costs no change to the register's storage or its read mux.
      assign ttap_lane_sel  = ttap[30:25];
      assign ttap_go        = ttap_go_r;
      assign tobs_drift_clr = tobs_drift_clr_r;
      assign tline_line_o   = tline;

endmodule