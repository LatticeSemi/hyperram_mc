# HyperRAM Memory Controller (`hyperram_mc`)

A Lattice FPGA IP that puts HyperRAM behind an AXI4 memory slave, with an
AXI4-Lite slave for its registers. It drives two x8 HyperRAM devices, one x8
device, or one x16 HyperRAM 3.0 device, on the Nexus and Avant families. It
contains no PLL: the system clock and the two phases of the HyperBus clock
are inputs.

## Support at a glance

**Features** ([section 1](#1-features-and-capabilities) has the full list)

| Feature | Support |
|---|---|
| AXI4 data slave | 32-bit data; INCR bursts of 1-256 beats; single beats of 8, 16 or 32 bits, INCR or FIXED; byte strobes; ID width 1-32, returned on B and R; `SLVERR` on refused or failed accesses |
| AXI4-Lite control slave | 32-bit registers in a 4 KB window: configuration, status, read training, build configuration; `SLVERR` on an access that is not a register |
| AXI transaction model | One transaction at a time, completed in order; a read after a write sees the write |
| HyperRAM geometries | Two x8 devices, one x8 device, or one x16 HyperRAM 3.0 device |
| Memory | 32-512 Mbit per device, up to 64 MB in total |
| HyperBus clock | 50-200 MHz, DDR (one 32-bit word per clock on 16 DQ pins) |
| System clock | 20-200 MHz, any ratio to the HyperBus clock |
| Initial latency | 3-7 clocks, fixed 2x latency; illegal codes refused |
| Power-up | In hardware: RESET#, tVCS wait, CR0/CR1 programming, device ID read |
| Read capture | Per-pad run-time input delay lines, RWDS-timed capture window |
| Read training | Optional: tap moves per line, window records, RWDS drift interrupt |

**Devices**

| Item | Support |
|---|---|
| FPGA families | Nexus (`LIFCL`, `LFCPNX`, `LFD2NX`, `LFMNX`, `LFMXO5`, `LFMXO5D`, `UT24C`, `UT24CP`) and Avant (`LAV-AT`, `LATG1`, `LN2-CT`, `LN2-MH`); see [section 2](#2-devices-and-memories) |
| Verified on hardware | LFMXO5-65T-8BBG484C on the LFMXO5-65T-EVN board, one x16 HyperRAM 3.0 device (Infineon S80KS2564), 150 and 200 MHz |
| Simulated | `LIFCL`, `LFD2NX`, `LFCPNX`, `LFMXO5`, `LAV-AT`, `LATG1`, in every geometry |
| HyperRAM devices | HyperRAM 2.0 x8 and HyperRAM 3.0 x16 parts; HyperRAM 1.0 parts up to 166 MHz with latency codes 0 and 1 |

**Tools**

| Tool | Version | Notes |
|---|---|---|
| Lattice Radiant | 2026.1 | IP generation, synthesis, place and route |
| Lattice Propel | 2026.1 | SoC integration |
| Synthesis | Synplify Pro | The only synthesis tool the IP is verified with. LSE is not verified |
| Simulator | Questa (the Radiant bundle's `vsim -radiant_q`) | With the Infineon S27KS0641 model, obtained separately |

**Validation**

| Test | Status |
|---|---|
| RTL simulation | Passed: 18 configurations (six families, three geometries), 3500 checks; the eval design's testbench on the Radiant-generated IP in every family and geometry; code coverage measured |
| Configurator and packaging | Passed: 2600 generations over every parameter range and limit |
| Hardware | Passed on the LFMXO5-65T-EVN, in an SoC, at 150 and 200 MHz |
| Static timing | Met at 200 MHz in the SoC build |

[Section 15](#15-verification-status) has the detail behind each row.

## Contents

1. [Features and capabilities](#1-features-and-capabilities)
2. [Devices and memories](#2-devices-and-memories)
3. [Block diagram](#3-block-diagram)
4. [Internal blocks](#4-internal-blocks)
5. [PHY: Nexus and Avant](#5-phy-nexus-and-avant)
6. [Clocks and reset](#6-clocks-and-reset)
7. [Memory geometries and address mapping](#7-memory-geometries-and-address-mapping)
8. [Configuration](#8-configuration)
9. [Ports](#9-ports)
10. [Register map](#10-register-map)
11. [Data memory space (AXI4)](#11-data-memory-space-axi4)
12. [Read capture and read training](#12-read-capture-and-read-training)
13. [Eval design and testbench](#13-eval-design-and-testbench)
14. [Resource utilization](#14-resource-utilization)
15. [Verification status](#15-verification-status)
16. [Migrating from an earlier revision](#16-migrating-from-an-earlier-revision)
17. [Directory structure](#17-directory-structure)
18. [Documentation](#18-documentation)

## 1. Features and capabilities

| Area | Capability |
|---|---|
| AXI4 data slave | 32-bit data. INCR bursts of 1-256 beats; single beats of 8, 16 or 32 bits, INCR or FIXED; byte strobes. ID width 1-32, IDs returned on B and R. One transaction at a time |
| AXI4 address | As wide as the memory (22-26 bits): the interconnect decodes the window, no address bit above the memory reaches the IP |
| AXI4-Lite register slave | 32-bit: configuration, status, read-delay training, build configuration. An access that is not to a register, or that a register refuses, answers `SLVERR` |
| AXI transaction model | One transaction at a time, AW and AR arbitrated one per cycle so neither direction starves; responses in the order accepted; a read after a write sees the write |
| HyperRAM geometries | Two x8 devices, one x8 device, or one x16 HyperRAM 3.0 device |
| Memory size | 32-512 Mbit per device, at most 64 MB in total |
| HyperBus clock | 50-200 MHz on Nexus and on Avant |
| System clock | 20-200 MHz, at any ratio to the HyperBus clock |
| Power-up | In hardware: RESET# pulse, the tVCS wait, CR0 and CR1 programmed (fixed 2x latency), the device ID read out to debug ports |
| Initial latency | 3-7 clocks; a code too short for the HyperBus clock is refused by the configurator and at run time |
| tCSM | A burst that would hold CS# low longer than 1 us or 4 us (selected at run time) is split into segments with CS# high between them |
| Read capture | A coarse window, the first RWDS edge in it, and one run-time input delay line per DQ and RWDS pad |
| Read training | Optional (`RD_TRAINING_EN`): tap moves per line, each line's position and window record readable, RWDS drift detection with an interrupt, a default tap per line |
| Eval design and testbench | `eval/eval_top.sv`, built and run on the board, and its self-checking testbench `testbench/tb_top.sv`; both work on the IP exactly as Radiant generates it, in every family and geometry (section 13) |

**Not supported**

| Area | Not supported | What happens |
|---|---|---|
| AXI4 bursts | WRAP bursts and the reserved burst type | Refused with `SLVERR`; memory not touched |
| AXI4 bursts | FIXED or narrow (AxSIZE below 32 bits) bursts of more than one beat; AxSIZE above 32 bits | Refused with `SLVERR`; memory not touched |
| AXI4 bursts | Bursts crossing a 4 KB boundary | Not checked; the master must not issue them |
| AXI4 data width | Widths other than 32 bits | None; a single beat may be 8 or 16 bits wide |
| AXI4 concurrency | Outstanding transactions, read/write interleaving, out-of-order or interleaved responses | One transaction at a time; the next AW or AR waits |
| AXI4 exclusive access | AxLOCK | Carried out as a normal access and answered `OKAY`, never `EXOKAY` |
| AXI4 sideband | AxCACHE, AxPROT, AxQOS, AxREGION | Ignored; there is no AxREGION port |
| AXI4 user signals | AxUSER, WUSER | Ignored; `s_axi_buser` and `s_axi_ruser` read 0 |
| AXI4-Lite | AxPROT | Ignored |
| HyperBus | Wrapped bursts | Linear bursts only |
| HyperBus | Variable (dynamic) latency | Fixed 2x latency is always programmed; `CCR.DYNAMIC_LATENCY_EN` is stored and has no effect |
| HyperBus | HyperFlash | HyperRAM only; `MCR.DEVTYPE` is stored and has no effect |
| HyperBus | Run-time CK phase adjustment | The CK phase is the 270-degree clock the PLL supplies |
| Geometry | More than two devices, two x16 devices, more than 64 MB | Not offered by the configurator; a simulation stops at time zero |
| Clocks | HyperBus clock above 200 MHz; a PLL inside the IP | None; the two HyperBus phases are inputs |
| Write path | Write-side delay lines or write training | None; the write timing is centred by the 270-degree CK launch |
| Memory generations | HyperRAM 1.0 devices above 166 MHz or at the 7-clock latency code | The IP cannot tell generations apart; keep such a device at 166 MHz or below with latency code 0 or 1 |

## 2. Devices and memories

### FPGA families

`FAMILY` is Radiant's family string. The IP maps it to one of two primitive
sets:

| Primitive set | `FAMILY` values | HyperBus clock | Simulated |
|---|---|---|---|
| Nexus | `LIFCL`, `LFCPNX`, `LFD2NX`, `LFMNX`, `LFMXO5`, `LFMXO5D`, `UT24C`, `UT24CP` | 50-200 MHz | `LIFCL`, `LFD2NX`, `LFCPNX`, `LFMXO5` |
| Avant | `LAV-AT`, `LATG1`, `LN2-CT`, `LN2-MH` | 50-200 MHz | `LAV-AT`, `LATG1` |

Any other value stops a simulation at time zero with an error. The values not
simulated use the same primitives as those that are.

### HyperRAM

| Geometry | Devices | DQ pins | Per HyperBus clock | Density per device | Memory |
|---|---|---|---|---|---|
| Two x8 (dual-x8) | 2 | 16 | one 32-bit word | 32-256 Mbit | 8-64 MB |
| One x8 (single-x8) | 1 | 8 | half a word | 32-512 Mbit | 4-64 MB |
| One x16 (HyperRAM 3.0) | 1 | 16 | one 32-bit word | 32-512 Mbit | 4-64 MB |

The simulation uses the Infineon S27KS0641 model (64 Mbit, x8) in every
geometry: one or two of them, or, for x16, two sharing CS#, CK and RESET#.
The x16 command and address decoding follows the Winbond W958D6NW datasheet.

**HyperRAM 1.0 devices** (such as the S27KS0641) define initial latencies of 3
to 6 clocks only, mark the 7-clock code reserved, and run up to 166 MHz. The
IP cannot tell device generations apart, so with such a device keep the
HyperBus clock at or below 166 MHz and the latency code at 0 or 1.

## 3. Block diagram

```
                   +-----------------------------------------------------------+
                   |                        hyperram_mc                        |
                   |                                                           |
  AXI4-Lite        |  +------------+          +---------------------------+    |
  s_axil_*  <----->|  |  axil_if   |<-------->|                           |    |
  (registers)      |  | register   |  config, |                           |    |
                   |  | file       |  status  |                           |    |
                   |  +------------+          |    hyperbus_controller    |    |
                   |                          |                           |    |
  AXI4             |  +------------+          |  control FSM, data FSM,   |    |
  s_axi_*   <----->|  | axi2local  |<-------->|  TX FIFO, RX FIFO,        |    |
  (memory)         |  | AXI4 slave |  command,|  read capture             |    |
                   |  |            |  data    |                           |    |
                   |  +------------+          +---------------------------+    |
                   |                                |               |          |
                   |                                v               v          |
                   |                          +------------+  +------------+   |
                   |                          | hyperbus_  |  | hyperbus_  |   |
  intr_o    <------|                          | phy lane 0 |  | phy lane 1 |   |
                   |                          +------------+  +------------+   |
                   |                                |               |          |
                   +--------------------------------+---------------+----------+
                                                    |               |
                                                    v               v
                                              HyperBus pins   HyperBus pins
                                              of lane 0       of lane 1
```

A lane is one x8 HyperBus port: DQ[7:0], RWDS, CK, CK#, CS# and RESET#. Two
x8 devices use two lanes, one each; one x8 device uses lane 0 only; an x16
device uses both lanes for its DQ[7:0]/RWDS0 and DQ[15:8]/RWDS1, with lane
0's CK, CK#, CS# and RESET# (lane 1's are not connected).

## 4. Internal blocks

| Module | File | Clock | Role |
|---|---|---|---|
| `hyperram_mc` | `rtl/hyperram_mc.v` | -- | Top level. Normalises `FAMILY`, checks the parameters at time zero, builds the lanes for the geometry |
| `axil_if` | `rtl/axil_if.v` | `clk_i` | AXI4-Lite slave and the register file |
| `axi2local` | `rtl/axi2local.v` | `clk_i` | AXI4 slave: accepts one command at a time, refuses the burst kinds it cannot carry out, paces W and R |
| `hyperbus_controller` | `rtl/hyperbus_controller.v` | `clk_i` and `hyperbus_clk_i` | HyperBus protocol: power-up, CA, latency, bursts, tCSM, read capture, the two clock-crossing FIFOs, the training registers' crossings |
| `hb_fifo` | `rtl/hb_fifo.v` | both | FIFO with first-word fall-through, dual-clock or single-clock (`CDC_EN`); the TX and RX FIFOs, both dual-clock |
| `hyperbus_phy` | `rtl/hyperbus_phy.v` | `hyperbus_clk_i`, `hyperbus_clk270_i` | One x8 lane: pads, DDR registers, delay lines, beat packing |
| `hb_tap_ctl` | `rtl/hb_tap_ctl.v` | `hyperbus_clk_i` | Tap engine: walks a lane's nine delay lines to a target (read training only) |
| `hb_rwds_obs` | `rtl/hb_rwds_obs.v` | `hyperbus_clk_i` | Finds beat 0 of a read; flags RWDS drift (read training only) |
| `hb_idelay` | `rtl/hb_idelay.v` | -- | Family wrapper: `DELAYA` (Nexus) or `DELAYD` (Avant) |
| `hb_oddr`, `hb_iddr` | `rtl/hb_prim.v` | -- | Family wrappers: `ODDRX1`/`IDDRX1` (Nexus) or `ODDRX1A`/`IDDRX1A` (Avant) |
| `sync_non_rst` | `rtl/sync_non_rst.v` | destination | Two-flop synchroniser for single-bit levels and resets |
| `hb_rst_sync` | `rtl/hb_rst_sync.v` | `clk_i` | Reset bridge for `clk_i`: asserts with `rst_n`, releases on the second `clk_i` edge after it |

### 4.1 `axil_if`: register file

An AXI4-Lite slave over a 4 KB window decoded on address bits [11:2]; bits
[31:12] are ignored. It takes the address and the data of a write in the same
cycle, so W may arrive after AW (it waits) but a master must not hold W back
until it sees AWREADY. One access is handled at a time: a second write or
read is held off until the first one's B or R has been taken. With read
training built, it takes no access for 9 `clk_i` cycles per lane after reset
while the line positions behind TLINE and the TWIN records are initialised;
an access in that time waits. [Section 10](#10-register-map) lists the
registers.

### 4.2 `axi2local`: AXI4 slave

- **One command at a time.** A new AW or AR is accepted only when the
  controller is idle and every response the previous command owes has been
  delivered. AW and AR are granted one per cycle; when both are offered the
  one not granted last goes first, so neither direction can starve the other.
- **Refusals.** WRAP, the reserved burst type, FIXED and narrow bursts of more
  than one beat, and sizes over 32 bits are answered with `SLVERR` and never
  reach the controller (see [section 11](#11-data-memory-space-axi4)).
- **Writes.** WREADY is the controller's: a beat is accepted only in a cycle in
  which the controller queues it. B is raised once the last beat is queued;
  the HyperBus side carries the burst after that, and the next command waits
  for it.
- **Reads.** Words come back through a 4-entry skid queue (at most 3 used) on a
  credit, so RVALID and RDATA hold until RREADY and there is no combinational
  path from RREADY into the controller. RLAST comes from a beat counter.
- **IDs** are held from the command for its B or R; the user signals are 0.

### 4.3 `hyperbus_controller`

```
   clk_i (system / AXI)                  :   hyperbus_clk_i (clk0)
                                         :
  +---------------------+                :
  | control FSM         |                :
  | RESET# pulse, tVCS, |                :
  | CR0, CR1, ID reads, |                :
  | re-init (CCR[26])   |                :
  +---------------------+                :
             |                           :
             v                           :
  +---------------------+   +-------------------------+   +--------------------+
  | data FSM            |-->| TX FIFO (hb_fifo)       |-->| TX drain           |--> PHY
  | one TX entry per    |   | 512 x 50                |   | RdEn, last-entry   |
  | HyperBus clock:     |   | written on clk_i,       |   | mark, single-x8    |
  | lead, CA, latency,  |   | read on clk0            |   | word split         |
  | data, cleanup;      |   +-------------------------+   +--------------------+
  | tCSM segments, tRWR |
  |                     |   +-------------------------+   +--------------------+
  | pops read words     |<--| RX FIFO (hb_fifo)       |<--| read capture       |<-- PHY
  | (local_rvalid)      |   | 256 x 36                |   | latency_gate,      |
  +---------------------+   | written on clk0,        |   | beat0_mark, tail   |
                            | read on clk_i           |   | flush, word count  |
                            +-------------------------+   +--------------------+
                                         :
  tap command, drift clear  -- toggles ->:-> tap engine and observer (PHY)
  TSTAT, TOBS, TLINE        <- sync -----:<- tap status, drift, positions
```

**Control FSM** (`clk_i`). After reset: a RESET# pulse of 50 `clk_i` cycles
(at least tRP), the power-up wait (MTR_EXT.TVCS cycles, `TVCS_10US` x 10 us),
CR0 and CR1 written, then the two Device ID registers read into
`hw_dbg_id0_o`/`hw_dbg_id1_o`, and it hands the bus to the data FSM. A
re-init (CCR[26]) repeats it from the CR0 write, taking MTR[3:0] as the new
latency. CR0 is written as {0xFF, MTR[3:0], 0xE}: fixed 2x latency (CR0[3] =
1) with the initial-latency code in CR0[7:4]. CR1 is written as 0xFFC2. AXI4
commands are not accepted before the sequence has finished.

**Data FSM** (`clk_i`). For each transaction it queues the TX FIFO one entry
per HyperBus clock -- CS# low with DQ released, the 48-bit command and address
as three entries, the latency (always 2x), then the write data or the read's
capture time, then two cleanup entries that raise CS# -- and hands the
transaction to clk0 as it queues the last entry, which carries the mark the
drain stops on. A burst that would
hold CS# low longer than the tCSM grade allows is cut into segments, each a
transaction with fresh CA (see MTR_EXT[8]). After a read, CS# stays high at
least tRWR (35 ns) before the next transaction.

**TX FIFO and drain.** 512 entries of 50 bits: data, RWDS mask, and the CS#,
clock gate, output-enable and RESET# controls of that HyperBus clock, plus a
data mark and a last-entry mark. On clk0 the drain reads one entry per clock
(a data entry twice in single-x8, once per half word) until it sees the last
mark, then acknowledges.

**Read capture** (clk0). [Section 12](#12-read-capture-and-read-training).
The captured words go into the RX FIFO, 256 x 36 (32 data bits and the RWDS
samples); in single-x8 two 16-bit captures make one word. A read whose data
never arrives in full is completed by the read-stall watchdog: the words still
owed go out as `SLVERR` beats.

**Crossings.** Between `clk_i` and clk0, besides the two FIFOs:

- **Toggles through two-flop synchronisers**, each with its data held stable
  until the toggle has been seen: the transaction request (with the read's
  word count) and its acknowledgement; the end of a read capture (with the
  number of words it fell short); the training commands (with the target
  and line selection) and their completion (with the line position and
  at_limit); and the drift report (with the RWDS pattern and mismatch
  count).
- **Two-flop-synchronised levels**: the transaction's direction, stable for
  the whole transaction; the tap engine's busy and CFLAG; drift.
- **Held without a synchroniser**: the latency the read-capture window is
  timed from. It changes only at power-up and at a re-init, which is taken
  only when no transaction is in flight.
- **Reset**: `clk_i`'s reset is `rst_n` through `hb_rst_sync`; clk0's is
  that, synchronised to clk0.

### 4.4 `hb_fifo`

A PMI FIFO -- `pmi_fifo_dc` with `CDC_EN` = 1, the single-clock `pmi_fifo`
with `CDC_EN` = 0 -- with the hard FIFO controller (`HARD_IP`), its own
first-word-fall-through off and no output register, and in front of it the
FWFT stage of the AXI4 interconnect IP's `axi_fifo` (`hb_fifo_fwft`), as
`axi_fifo` selects between them. The TX and RX FIFOs are dual-clock, with
`FWFT_EN` = 1, `FWFT_REG_EN` = 0, `REGMODE` = 1: a popped word appears on Q
the cycle after its pop, which is when the controller takes it.

PMI is Lattice's Parameterizable Module Instantiation library: generic
building blocks (FIFOs, RAMs, adders) that Radiant ships in its installer,
under `<Radiant>/ip/pmi`, and maps onto the chosen device's primitives at
synthesis. The IP instantiates `pmi_fifo` and `pmi_fifo_dc` by name and
carries no copy of them: synthesis resolves them from the installed Radiant,
and a simulation compiles them from the install's `pmi_work` library.
Nothing has to be generated or added to a project for them.

### 4.5 `hyperbus_phy`: one x8 lane

```
  +-------------------------------------------------------------------------+
  | hyperbus_phy: one x8 lane                                               |
  |                                                                         |
  |  +---------------------------------------------+   +----------------+   |
  |  | 9 slices: DQ0 .. DQ7, RWDS                  |   | hb_tap_ctl     |   |
  |  | ODDR, BB, hb_idelay, IDDR                   |<--| tap engine for |   |
  |  +---------------------------------------------+   | the nine lines |   |
  |          |                         |               +----------------+   |
  |          v                         v                                    |
  |  +----------------+       +----------------+                            |
  |  | word grouping  |<------| hb_rwds_obs    |                            |
  |  | per burst, from|first  | beat0_mark,    |                            |
  |  | the RWDS edge  |_q0    | first_q0, drift|                            |
  |  +----------------+       +----------------+                            |
  |                                                                         |
  |  +-------------------------------+   +-------------------------------+  |
  |  | CK, CK#, CS#: ODDR on clk270  |   | RESET#: ODDR on clk0 -> OB;   |  |
  |  | CK  D0 = 0, D1 = clock gate   |   | low while in reset. CS# is    |  |
  |  | CK# D0 = 1, D1 = ~clock gate  |   | high while in reset           |  |
  |  | CS# D0 = previous, D1 = new   |   |                               |  |
  |  +-------------------------------+   +-------------------------------+  |
  +-------------------------------------------------------------------------+
```

One slice (DQ0 to DQ7 are identical; RWDS is the ninth, a write mask out and a
read strobe in):

```
             +--------+    +------+
  d0, d1 --->| ODDR   |--->| BB   |<-------------------> pad: DQn or RWDS
             | clk0   |    |      |
             +--------+    |      |
  output enable ->[FF]---->| (T)  |   one tristate register per pad,
  (pipelined)              +------+   packed into the I/O cell
                              |
                              v
             +-----------------------+    +--------+
             | hb_idelay             |--->| IDDR   |---> q0, q1
             | DELAYA (Nexus) or     |    | clk0   |
             | DELAYD (Avant)        |    +--------+
             +-----------------------+
                         ^
                         |
            load, move, direction, coarse (Nexus) from hb_tap_ctl
```

- **One clock per pad.** Both DDR registers of a slice run on clk0: a
  bidirectional pad may have only one capture clock. The 270-degree clock is
  spent on CK and CK# alone.
- **CK rises at 90 degrees.** The CK ODDR runs on clk270 with D0 = 0 and D1 = the
  clock gate. An ODDR captures D0 and D1 on its rising edge and drives D0 for
  the first half period, D1 for the second, so CK is high from 90 to 270
  degrees of clk0: its edges fall in the middle of each DQ beat. The gate is
  computed on clk0 and sampled on clk270, a path with three quarters of a
  period to close; do not change this to a 90-degree clock with the natural
  D0/D1 order (a quarter period, and CK inverted). The device is configured
  for single-ended CK (CR1), so CK# is driven but not needed.
- **Output enables** are a pipeline of the controller's enable, reset to
  high-impedance; which stage feeds the pads depends on the family (section
  5). Every pad has its own final register (fanout one, `syn_preserve`), so
  Radiant packs it into the I/O cell next to the ODDR and the enable reaches
  the pad on the same path as the data. The controller turns the DQ drivers
  on one HyperBus cycle before the first CA beat and before the first
  write-data beat, so the enable has a period of margin over the data where
  the device's first sample would otherwise leave it a quarter of one.
- **Word grouping.** The device launches both beats of a word off CK, and
  the beats arrive a round trip later: tCKD, pads, traces and the clock tree,
  unknown at design time and different per board. Depending on where the
  first beat lands against the two IDDR sample instants, a word is either
  `{q1(N), q0(N+1)}` (the first beat in the falling-edge sample) or
  `{q0(N), q1(N)}` (in the rising-edge sample); each is right for half a
  period of round trip. The RWDS observer reports in which sample the first
  strobe edge landed (`first_q0`) and the PHY selects the grouping per
  burst from it; TOBS[14:13] show the choice per lane. The 1.0.0 PHY chose
  it at generation time (`DELAY_HALF_CYCLE`), which is why one board passed
  and another did not.
- **CS#** is launched from clk270 through its own ODDR, D0 the previous
  value and D1 the new one, so it moves a quarter period after the clk0 edge
  that set it, like CK. The last beat of a read is then held a half period
  past the last CK edge, as the 1.0.0 PHY had it. Do not hold CS# low with
  CK stopped: tried on hardware, and no read completed afterwards (the
  controller saw no RWDS edge inside its window; the cause was not isolated).
- **Without read training** there is no tap engine; each line loads its
  default tap once after reset (the Avant `DELAYD` model holds tap 0 until it
  is loaded) and stays there.

## 5. PHY: Nexus and Avant

| | Nexus | Avant |
|---|---|---|
| DDR output, input | `ODDRX1`, `IDDRX1` | `ODDRX1A`, `IDDRX1A` |
| Input delay cell | `DELAYA`: a fine line of 64 taps plus a dynamic coarse setting (`COARSE0/1`) | `DELAYD`: one line of 512 taps |
| Delay reload | `LOAD_N`, active low | `LOAD`, active high (`hb_idelay` inverts) |
| Tap range (TTAP.TARGET) | 0-191: coarse = target / 64 by pins, fine = target % 64 by MOVE pulses | 0-511, all by MOVE pulses |
| Default tap range | 0-63 (a fine-line position) | 0-511 |
| A move, per group of lines with the same default | LOAD (fine line to the default), coarse set, pulse to the fine remainder | LOAD, pulse to the target |
| Output-enable stage | third (the ODDR's own latency) | second: `ODDRX1A` puts D0/D1 on the pad one clk0 cycle sooner |
| HyperBus clock | 50-200 MHz | 50-200 MHz |
| Hard FIFO macro | `FIFO16K` | `FIFO32K` |
| Delay per tap, simulation model | 12.5 ps | 10.0 ps |

A MOVE pulse is 2 clk0 cycles high and 2 low: 10 ns at 200 MHz, against the
6 ns minimum of `DELAYD` (plan constraint C7).

The Avant tap range, hard FIFO and MOVE timing above leave headroom beyond
200 MHz, but no Avant board has been run above 200 MHz yet, so 200 MHz is the
supported HyperBus clock on both families until that is done.

## 6. Clocks and reset

### 6.1 Clock inputs

| Port | Domain | Clocks |
|---|---|---|
| `clk_i` | system / AXI | `axil_if`, `axi2local`, both controller FSMs, the system side of both FIFOs. Set `SYSBUS_CLOCK_MHZ` to it (20-200 MHz, rounded down) |
| `hyperbus_clk_i` | HyperBus, 0 degrees ("clk0") | DQ, RWDS, CS#, RESET#, read capture, the tap engines, the HyperBus side of both FIFOs. Set `HYPERBUS_CLOCK_MHZ` to it, rounded down |
| `hyperbus_clk270_i` | HyperBus, 270 degrees | The CK and CK# registers only. Same frequency as `hyperbus_clk_i` |

**The IP contains no PLL.** Three rules follow:

1. `hyperbus_clk_i` and `hyperbus_clk270_i` must be two outputs of the same
   PLL, so their jitter is correlated: the relationship the memory sees is
   CK against DQ.
2. `rst_n` must be held low until that PLL has locked. There is no lock input:
   the IP takes the release of `rst_n` to mean the clocks are running.
3. In the timing constraints the two HyperBus phases are one clock group;
   `clk_i` is asynchronous to them (section 6.5).

`clk_i` may have any ratio to the HyperBus clock: every crossing is a
dual-clock FIFO, a synchroniser, or a value held stable while the other side
reads it ([section 4.3](#43-hyperbus_controller)).

### 6.2 Generating the clocks

```
                  +---------------------------+
  reference ----->| PLL (in your design)      |
                  |                     CLKOP |------> clk_i              system
                  |                     CLKOS |------> hyperbus_clk_i     HyperBus, 0 deg
                  |                    CLKOS2 |------> hyperbus_clk270_i  HyperBus, 270 deg
                  |                      LOCK |----+
                  +---------------------------+    |
                                                   |    +-------+
                                                   +--->|       |
                                                        |  AND  |-------> rst_n
  system reset ---------------------------------------->|       |
                                                        +-------+
```

The eval design (`eval/pll_core_200m.v`, `eval/eval_top.sv`) does this on
LFMXO5-65T: a 125 MHz reference and a 1000 MHz VCO give a 125 MHz system clock
(CLKOP) and the HyperBus clock at 200 MHz on CLKOS (0 degrees) and CLKOS2 (270
degrees); `rst_n` is the debounced reset button ANDed with the PLL's lock.

### 6.3 CK against DQ

One HyperBus clock carries two DDR beats. DQ and RWDS change on clk0 edges;
CK rises at 90 degrees and falls at 270, in the middle of each beat, and CS#
moves at 90 degrees too (its ODDR is on clk270):

```
phase, degrees        0       90      180     270     360     450     540     630     720
                      |       |       |       |       |       |       |       |       |

                      ________________                 _______________
hyperbus_clk_i (clk0)                 |_______________|               |_______________|

                      ________                 _______________                 ________
hyperbus_clk270_i             |_______________|               |_______________|

                               _______________                 _______________
CK (hyperbus_clk_o)   ________|               |_______________|               |________

DQ, RWDS out (clk0)   X====beat 0=====X====beat 1=====X====beat 2=====X====beat 3=====X
```

On a read the device drives DQ and RWDS edge-aligned with CK, late by its
clock-to-data time (tCKD, 1 to 5 ns) and the board. [Section 12](#12-read-capture-and-read-training)
covers how the capture finds them.

### 6.4 Reset

`rst_n` is active low and resets everything, with or without clocks. Its
release may come at any time too: the IP retimes it into each clock domain,
into `clk_i` through `hb_rst_sync` (the `clk_i` logic leaves reset on the
second `clk_i` edge after `rst_n` rises) and into clk0 and clk270 through
two-flop synchronisers. HyperRAM RESET#
(`hyperbus_resetn_o`) is low from the moment `rst_n` falls until the end of
the controller's own RESET# pulse after `rst_n` rises (at least tRP), so the
device sees one continuous reset however short `rst_n` was. CS# stays high
throughout. After the pulse come the power-up wait, the CR0/CR1 writes and the
ID reads ([section 4.3](#43-hyperbus_controller)); only then are AXI4 commands
accepted.

### 6.5 Timing constraints

**The IP ships no constraints file.** A project that instantiates
`hyperram_mc` must supply its own timing exceptions, and the clocks themselves
are defined in the parent project in any case.

What needs excepting: the delay cells' CFLAG (status only), the hard FIFOs'
flag crossings and pointer resets, the reset and status synchronisers, and the
clock grouping -- the two HyperBus phases are one group, with `clk_i`
asynchronous to them.

`eval/constraints.pdc` carries a worked set for the eval design on
LFMXO5-65T, and is the place to copy from. Read its notes first: only the
reset-synchroniser exceptions match the netlist today. Synplify joins generate
scopes with a dot, so the netlist holds `_LIFCL.fifo16K.FIFO16K_MODE_inst` and
`g_train.u_sync_busy`, which `*/FIFO16K_MODE_inst/...` and `*/u_sync_busy/...`
patterns never reach; and the fabric-FIFO flag names do not exist under
`HARD_IP`. Unconstrained, the FIFOs' pointer-reset pins fail hold on 8
endpoints.

## 7. Memory geometries and address mapping

The AXI4 byte address A selects 32-bit word A / 4; A[1:0] and WSTRB pick the
bytes.

| Geometry | Where word W is stored | Pins |
|---|---|---|
| Two x8 | bits 15:0 in device 0, bits 31:16 in device 1, both at device word W; every access selects both devices | Lane 0: `hyperbus_dq_io[7:0]`, `hyperbus_rwds_io[0]`, bit 0 of `hyperbus_clk_o`, `hyperbus_clkn_o`, `hyperbus_csn_o`, `hyperbus_resetn_o`. Lane 1: `[15:8]` and bit 1 |
| One x8 | device words 2W (bits 15:0) and 2W+1 (bits 31:16) | `hyperbus_dq_io[7:0]`, `hyperbus_rwds_io[0]`, and the single bit of each control |
| One x16 | device word W: bits 15:0 on DQ[7:0], bits 31:16 on DQ[15:8] | `hyperbus_dq_io[15:0]`, `hyperbus_rwds_io[1:0]` (RWDS0 for DQ[7:0], RWDS1 for DQ[15:8]), one CK, CK#, CS#, RESET# |

```
  AXI4 word W     [31 .............. 16][15 ............... 0]
                            |                     |
  two x8:                   v                     v
                      device 1, word W      device 0, word W
  one x16:            DQ[15:8], word W      DQ[7:0], word W
  one x8:             device word 2W+1      device word 2W
```

`AXI_ADDR_WIDTH` = log2(`HYPERRAM_NUM` x `HYPERRAM_DENSITY` x 131072), the
memory's size in bytes:

| Memory | 4 MB | 8 MB | 16 MB | 32 MB | 64 MB |
|---|---|---|---|---|---|
| `AXI_ADDR_WIDTH` | 22 | 23 | 24 | 25 | 26 |

`AXI_ADDR_WIDTH` counts bytes. Inside the IP the address counts 32-bit
words and is 24 bits wide, which is 2^24 x 4 bytes = 64 MB, the same limit
as the table's 26-bit byte address: the two AXI address bits below the
word address select the byte within the word.

## 8. Configuration

### 8.1 IP configurator (Radiant / Propel)

| Group | Setting | Values | Default | Notes |
|---|---|---|---|---|
| Memory | Number of HyperRAM Devices (`HYPERRAM_NUM`) | 1, 2 | 2 | With x16, only 1; a DRC flags 2 x16 on either setting |
| Memory | DQ Width per Device (`DQ_IO_NUM`) | x8, x16 (HyperRAM 3.0) | x8 | |
| Memory | Density per Device (`HYPERRAM_DENSITY`) | 32, 64, 128, 256, 512 Mbit | 64 | Offered only up to 64 MB in total: 256 Mbit with two devices |
| Memory | AXI4 Address Width (`AXI_ADDR_WIDTH`) | derived | 24 | Shown, not editable |
| General | ID Width (`ID_W`) | 1-32 | 1 | |
| General, Timing Parameters | System Clock Frequency (`SYSBUS_CLOCK_MHZ`) | 20-200 | 100 | |
| General, Timing Parameters | HyperBus Clock Frequency (`HYPERBUS_CLOCK_MHZ`) | 50-200 | 200 | |
| General, Timing Parameters | power-up reset time (`TVCS_10US`) | 15 to 65535 / (10 x system clock MHz), in 10 us units | 15 | See the note below |
| General, Timing Parameters | Initial Latency (`INITIAL_LATENCY`) | codes legal at the HyperBus clock | 2 | 0 = 5 clocks, 1 = 6, 2 = 7 |
| General, Timing Parameters | Extend Read Capture Window (`RD_WINDOW_EXTEND`) | on, off | off | |
| Read Delay | Enable Read Training (`RD_TRAINING_EN`) | on, off | on | |
| Read Delay | Default Read Delay Tap (`DEFAULT_TAP`) | 0-63 (Nexus), 0-511 (Avant) | 48 | |
| Read Delay | Per-line Default Taps | per lane, DQ0-DQ7 and RWDS | off | Lane 1 is hidden with one x8 device |

The memory map's data window (`memory_map.xml`) is the memory's size; the
register window is 4 KB.

**`TVCS_10US`** reaches MTR_EXT.TVCS as `SYSBUS_CLOCK_MHZ` x `TVCS_10US` x 10
`clk_i` cycles, a 16-bit field. So the configurator takes 15 (150 us, the
HyperRAM tVCS) up to 65535 / (10 x `SYSBUS_CLOCK_MHZ`) -- 32 at 200 MHz, 65 at
100 MHz -- and a simulation of the RTL stops on any other value.

### 8.2 RTL parameters

| Parameter | Default | Description |
|---|---|---|
| `FAMILY` | "LIFCL" | Radiant family string ([section 2](#2-devices-and-memories)) |
| `HYPERRAM_NUM` | 2 | 1 or 2 devices |
| `DQ_IO_NUM` | 8 | 8, or 16 for one HyperRAM 3.0 x16 device (`HYPERRAM_NUM` = 1) |
| `RWDS_IO_NUM` | derived | RWDS pins: 2 for x16, else `HYPERRAM_NUM` |
| `HYPERRAM_DENSITY` | 64 | Mbit per device: 32, 64, 128, 256 or 512 |
| `AXI_ADDR_WIDTH` | derived | log2 of the memory size in bytes ([section 7](#7-memory-geometries-and-address-mapping)); at most 26 |
| `ID_W` | 1 | AXI4 ID width |
| `SYSBUS_CLOCK_MHZ` | 150 | `clk_i` in MHz, 20-200. Sizes the waits counted in `clk_i` (tRWR, the power-up wait) |
| `HYPERBUS_CLOCK_MHZ` | 200 | `hyperbus_clk_i` in MHz, rounded down, 50-200. Sets the shortest legal latency and the tCSM segment length |
| `INITIAL_LATENCY` | 2 | CR0[7:4] code, not a clock count: 0 = 5 clocks, 1 = 6, 2 = 7. At least the shortest the speed-grade table allows at `HYPERBUS_CLOCK_MHZ`: 5 clocks up to 133 MHz, 6 up to 166 MHz, 7 above |
| `TVCS_10US` | 15 | Power-up wait in 10 us units: 15 to 65535 / (10 x `SYSBUS_CLOCK_MHZ`) (see 8.1) |
| `RD_WINDOW_EXTEND` | 0 | 1 holds the read-capture window open one HyperBus clock longer, for a board whose read data arrives late |
| `RD_TRAINING_EN` | 1 | 0 leaves out the tap engines, the TTAP, TSTAT, TLINE, TWIN and TOBS registers and the drift report; the lines hold their default taps, those registers answer `SLVERR`, `intr_o` is 0 |
| `DEFAULT_TAP` | 48 | Tap every line loads after reset unless its own parameter says otherwise: 0-63 on Nexus, 0-511 on Avant |
| `DEFAULT_TAP_STR` | "48" | `DEFAULT_TAP` as decimal text, for the delay cells' string `DEL_VALUE`; must match |
| `DEFAULT_TAP_L`n`_D`k`_STR`, `DEFAULT_TAP_L`n`_RWDS_STR` | "" | One line's default tap as decimal text, for lane n (0 or 1) and DQk (0-7) or RWDS; "" takes `DEFAULT_TAP_STR`. 18 parameters |

A simulation of the RTL stops at time zero with an error for an unsupported
`FAMILY`, a HyperBus clock out of range, an illegal latency code, an
unsupported geometry or density, an `AXI_ADDR_WIDTH` that does not match the
memory, a default tap out of range, or a `TVCS_10US` out of its range.

## 9. Ports

### HyperBus

| Port | Width | Dir | Description |
|---|---|---|---|
| `hyperbus_clk_o` | `HYPERRAM_NUM` | out | CK, one per device |
| `hyperbus_clkn_o` | `HYPERRAM_NUM` | out | CK#. The device is set for single-ended CK |
| `hyperbus_csn_o` | `HYPERRAM_NUM` | out | CS#, active low |
| `hyperbus_resetn_o` | `HYPERRAM_NUM` | out | RESET#, active low |
| `hyperbus_rwds_io` | `RWDS_IO_NUM` | inout | RWDS: write mask out, read strobe in |
| `hyperbus_dq_io` | `HYPERRAM_NUM` x `DQ_IO_NUM` | inout | DQ |

### Clocks, reset, interrupt, debug

| Port | Width | Dir | Description |
|---|---|---|---|
| `clk_i` | 1 | in | System / AXI clock |
| `hyperbus_clk_i` | 1 | in | HyperBus clock, 0 degrees |
| `hyperbus_clk270_i` | 1 | in | HyperBus clock, 270 degrees, from the same PLL |
| `rst_n` | 1 | in | Reset, active low, asynchronous; hold low until the PLL has locked ([section 6.4](#64-reset)) |
| `intr_o` | 1 | out | TOBS.DRIFT, active high; 0 without read training |
| `hw_dbg_id0_o`, `hw_dbg_id1_o` | 16 each | out | Device ID registers 0 and 1, as read at power-up and re-init (lane 0's device) |
| `hw_dbg_id_valid_o` | 1 | out | Both IDs were read successfully |

### AXI4-Lite (registers)

`s_axil_awvalid`, `s_axil_awready`, `s_axil_awaddr[31:0]`, `s_axil_awprot[2:0]`,
`s_axil_wvalid`, `s_axil_wready`, `s_axil_wdata[31:0]`, `s_axil_wstrb[3:0]`,
`s_axil_bvalid`, `s_axil_bready`, `s_axil_bresp[1:0]`, `s_axil_arvalid`,
`s_axil_arready`, `s_axil_araddr[31:0]`, `s_axil_arprot[2:0]`, `s_axil_rvalid`,
`s_axil_rready`, `s_axil_rdata[31:0]`, `s_axil_rresp[1:0]`. PROT is not used.

### AXI4 (memory)

| Channel | Ports |
|---|---|
| AW | `s_axi_awvalid`, `s_axi_awready`, `s_axi_awid[ID_W-1:0]`, `s_axi_awaddr[AXI_ADDR_WIDTH-1:0]`, `s_axi_awlen[7:0]`, `s_axi_awsize[2:0]`, `s_axi_awburst[1:0]`, `s_axi_awlock`, `s_axi_awcache[3:0]`, `s_axi_awprot[2:0]`, `s_axi_awqos[3:0]`, `s_axi_awuser` |
| W | `s_axi_wvalid`, `s_axi_wready`, `s_axi_wdata[31:0]`, `s_axi_wstrb[3:0]`, `s_axi_wlast`, `s_axi_wuser` |
| B | `s_axi_bvalid`, `s_axi_bready`, `s_axi_bid[ID_W-1:0]`, `s_axi_bresp[1:0]`, `s_axi_buser` |
| AR | `s_axi_arvalid`, `s_axi_arready`, `s_axi_arid[ID_W-1:0]`, `s_axi_araddr[AXI_ADDR_WIDTH-1:0]`, `s_axi_arlen[7:0]`, `s_axi_arsize[2:0]`, `s_axi_arburst[1:0]`, `s_axi_arlock`, `s_axi_arcache[3:0]`, `s_axi_arprot[2:0]`, `s_axi_arqos[3:0]`, `s_axi_aruser` |
| R | `s_axi_rvalid`, `s_axi_rready`, `s_axi_rid[ID_W-1:0]`, `s_axi_rdata[31:0]`, `s_axi_rlast`, `s_axi_rresp[1:0]`, `s_axi_ruser` |

LOCK, CACHE, PROT, QOS and the user inputs are not used; `s_axi_buser` and
`s_axi_ruser` are 0.

## 10. Register map

Byte offsets in the 4 KB AXI4-Lite window. 32-bit registers.

| Offset | Register | Access | Description |
|---|---|---|---|
| 0x00 | CSR | R | Controller status. Reads 0x00000080 |
| 0x04 | MBAR0 | R/W | Stored; no effect |
| 0x08 | MBAR1 | R/W | Stored; no effect |
| 0x0C | MCR0 | R/W | Stored fields have no effect; CRT reads 0 |
| 0x10 | MCR1 | R/W | As MCR0 |
| 0x14 | MTR | R/W | LATENCY[3:0] is the initial-latency code; the other fields have no effect |
| 0x18 | MTR_EXT | R/W | TVCS and the tCSM grade (bit 8) |
| 0x1C | CCR | R/W | REINIT (bit 26); the other fields have no effect |
| 0x20 | DPCR | R/W | Stored; no effect |
| 0x24 | TTAP | R/W | Read-delay tap command (read training only) |
| 0x28 | TSTAT | R | Read-delay tap status (read training only) |
| 0x2C | IPCFG | R | How the IP was built |
| 0x30 | TOBS | R, W1C | RWDS observation and drift (read training only) |
| 0x34 | TLINE | R/W | Line select, and that line's tap (read training only) |
| 0x38 | TWIN | R/W | The selected line's window record (read training only) |

**Responses.** An access that is not to a register answers `SLVERR` and has
no effect: offset 0x3C, every offset from 0x40 to 0xFFF (the decode would
otherwise repeat the registers every 64 bytes), writes to the read-only CSR,
IPCFG and TSTAT, and -- in an IP built without read training -- every access
to TTAP, TSTAT, TLINE, TWIN and TOBS. Reads of these return 0. An MTR write
whose latency code MTR refuses, a TLINE write naming a line the IP does not
have, and a TTAP write with GO before the previous move's TSTAT.DONE also
answer `SLVERR`, and none of their bits are written. Everything else answers
`OKAY`.

**Fields with no effect.** Several registers keep the layout of an earlier
controller and store fields that nothing in this IP reads. They read back what
was written and change nothing: MBAR0/MBAR1, MCR MAXEN, MAXLEN and DEVTYPE, MTR
RCSHI to WCSH, MTR_EXT TDSV, TDSZ, TOZ, TCSM[9] and TRWR, CCR RAM_SIZE, MODE and
DYNAMIC_LATENCY_EN, and DPCR. The timings they name are fixed in the RTL
(section 4.3).

#### 0x00 CSR (read only)

| Bits | Name | Description |
|---|---|---|
| [31:8] | -- | Reads 0. The status flags of an earlier controller at [26:24], [16] and [11:8] are not implemented |
| [7] | RSAMPERR | Reads 1: set at reset, never cleared |
| [6:1] | -- | Reads 0 |
| [0] | -- | Reads 0 (RACT, not implemented) |

#### 0x04 MBAR0, 0x08 MBAR1

| Bits | Name | Description |
|---|---|---|
| [31:24] | OFFSET | Stored; no effect |
| [23:0] | -- | Reads 0 |

#### 0x0C MCR0, 0x10 MCR1

| Bits | Name | Description |
|---|---|---|
| [31] | MAXEN | Stored; no effect |
| [30:27] | -- | Reads 0 |
| [26:18] | MAXLEN | Stored; no effect |
| [17:6] | -- | Reads 0 |
| [5] | CRT | Reads 0 |
| [4] | DEVTYPE | Stored; no effect |
| [3:0] | -- | Reads 0 |

#### 0x14 MTR

| Bits | Name | Description |
|---|---|---|
| [31:8] | RCSHI, WCSHI, RCSS, WCSS, RCSH, WCSH | 4 bits each; stored, no effect |
| [7:4] | -- | Reads 0 |
| [3:0] | LATENCY | Initial-latency code, applied by a re-init (CCR[26]); resets to `INITIAL_LATENCY`. Taken only if the device defines it and the speed-grade table allows it at `HYPERBUS_CLOCK_MHZ`: 1110 (3 clocks) up to 85 MHz, 1111 (4) up to 104 MHz, 0000 (5) up to 133 MHz, 0001 (6) up to 166 MHz, 0010 (7) always. Any other write answers `SLVERR` and leaves all of MTR unchanged |

#### 0x18 MTR_EXT

| Bits | Name | Description |
|---|---|---|
| [31:16] | TVCS | Power-up wait in `clk_i` cycles; resets to `SYSBUS_CLOCK_MHZ` x `TVCS_10US` x 10. The wait runs only right after reset, so in practice this is the parameter's value |
| [15:14] | TDSV | Stored; no effect |
| [13:12] | TDSZ | Stored; no effect |
| [11:10] | TOZ | Stored; no effect |
| [9] | TCSM[1] | Stored; no effect |
| [8] | TCSM[0] | tCSM grade: 1 = 105 C (CS# low at most 1 us), 0 = 85 C (4 us) |
| [7:6] | TRWR | Stored; no effect (tRWR is fixed at 35 ns) |
| [5:0] | -- | Reads 0 |

A segment carries at most min((4 x f - 19) >> h, F) words at the 4 us grade
and min((f - 19) >> h, F) at the 1 us grade, where f is `HYPERBUS_CLOCK_MHZ`,
h is 1 in single-x8 and 0 otherwise (with 23 instead of 19 in single-x8), and
F is 492 words (244 in single-x8), what the TX FIFO holds.

At the default 200 MHz that works out as:

| MTR_EXT[8] | Temperature grade | tCSM limit | Max words per segment (dual x8, x16) | Max words per segment (single x8) |
|---|---|---|---|---|
| 0 (default) | Commercial / 85 C | 4 us | 492 (FIFO limit) | 244 (FIFO limit) |
| 1 | Industrial / 105 C | 1 us | 181 | 88 |

#### 0x1C CCR

| Bits | Name | Description |
|---|---|---|
| [31:30] | RAM_SIZE | Stored; no effect |
| [29:28] | MODE | Stored; no effect |
| [27] | DYNAMIC_LATENCY_EN | Stored; no effect: the controller always programs fixed 2x latency |
| [26] | REINIT | Write 1 to re-run the CR0/CR1 programming so a new MTR[3:0] takes effect. Reads 1 until the controller accepts the request, then clears itself |
| [25:0] | -- | Reads 0 |

#### 0x20 DPCR

| Bits | Name | Description |
|---|---|---|
| [31:24] | DQ_BIT_SEL | Stored; no effect |
| [23] | DIR | Stored; no effect |
| [22] | LOADN | Stored; no effect |
| [21:20] | COARSE | Stored; no effect |
| [19:0] | -- | Reads 0 |

#### 0x24 TTAP (read training only)

| Bits | Name | Description |
|---|---|---|
| [31] | GO | Write 1 to move the lines BIT_SEL selects to TARGET: the engine reloads each to its own default tap, then steps it. A write with GO while a move is pending (until its TSTAT.DONE) or TSTAT.BUSY is set answers `SLVERR` and changes no bit of TTAP. Reads 0 |
| [30:25] | -- | Stored and read back; no function |
| [24:16] | BIT_SEL | One bit per line: [7:0] DQ0-DQ7, [8] RWDS. Lines not selected stay where they are. One command goes to every lane |
| [15:10] | -- | Reads 0 |
| [9:0] | TARGET | Tap to move to. A value past the last tap (191 on Nexus, 511 on Avant) is clamped to it and sets TSTAT.AT_LIMIT |

A move takes the selected lines in groups of equal default, one group after
another, each reloaded to its default and stepped to TARGET; with nine
different defaults it takes up to nine times as long. Wait for TSTAT.DONE
before the next GO.

#### 0x28 TSTAT (read training only, read only)

| Bits | Name | Description |
|---|---|---|
| [31:16] | -- | Reads 0 (bit 16 was PHY_READY in an earlier revision) |
| [15] | CFLAG | The delay cells' own end-of-line flag, a level, for the selected lines of any lane |
| [14:13] | -- | Reads 0 |
| [12:3] | CURRENT | The tap the last move put its lines at (its TARGET, clamped); lane 0 DQ0's default from reset |
| [2] | AT_LIMIT | The last move's TARGET was clamped, in any lane |
| [1] | DONE | Every lane has finished the move and TLINE holds every moved line's new position; cleared by the next GO. 0 from reset |
| [0] | BUSY | A move, or the load after reset, is in progress in any lane |

#### 0x2C IPCFG (read only)

| Bits | Name | Description |
|---|---|---|
| [31:20] | -- | Reads 0 |
| [19] | TRAINING | 1 if built with read training |
| [18] | AVANT | 1 for an Avant family, 0 for Nexus |
| [17:16] | GEOMETRY | 0 one x8 device, 1 two x8 devices, 2 one x16 device |
| [15:8] | SYS_MHZ | `SYSBUS_CLOCK_MHZ` |
| [7:0] | HB_MHZ | `HYPERBUS_CLOCK_MHZ` |

#### 0x30 TOBS (read training only)

During a read RWDS toggles on every DDR edge. The observer checks that from
the first data beat to the end of the capture window. PATTERN and ERR_CNT are
a snapshot of lane 0, taken as each read's capture window closes (for a burst
split into tCSM segments, the last segment's). RWDS during writes is the
write mask and is not observed.

| Bits | Name | Description |
|---|---|---|
| [31:13] | -- | Reads 0 |
| [12] | DRIFT | Set when the strobe fails to toggle as it should, in any lane: the trained tap no longer fits. Stays set until software writes 1 here, which also clears the error count. Drives `intr_o` |
| [11:4] | ERR_CNT | Clock cycles of the last read on which the strobe did not toggle as it should, saturating at 255. Restarts with each read |
| [3:0] | PATTERN | The last two clock cycles' RWDS samples of the last read, each as {falling-edge, rising-edge} sample |

#### 0x34 TLINE (read training only)

Lines are numbered lane x 9 + line, line 8 being RWDS: 0-8 with one lane,
0-17 with two.

| Bits | Name | Description |
|---|---|---|
| [31:26] | -- | Reads 0 |
| [25:16] | POS | The tap the selected line is at: its default from reset, then the TARGET (clamped) of each move that selected it. Writes are ignored |
| [15:5] | -- | Reads 0 |
| [4:0] | LINE | Line select, for POS and for TWIN. A write naming a line the IP does not have (byte 0 at or past the line count) answers `SLVERR` and leaves LINE unchanged. 0 from reset |

#### 0x38 TWIN (read training only)

A record kept for software, one per line: the passing window training found,
for the line TLINE.LINE selects. The hardware does not use it.

| Bits | Name | Description |
|---|---|---|
| [31:26] | -- | Reads 0 |
| [25:16] | MAX | Highest passing tap. 0 from reset |
| [15:10] | -- | Reads 0 |
| [9:0] | MIN | Lowest passing tap. 0 from reset |

## 11. Data memory space (AXI4)

The window is the memory's size, from offset 0; the address ports carry
exactly its bits ([section 7](#7-memory-geometries-and-address-mapping)).

**Carried out:**
- INCR bursts of 32-bit beats, reads and writes, 1 to 256 beats. A burst
  must not cross a 4 KB boundary, as AXI requires.
- Single beats of any size up to 32 bits (byte and halfword loads and stores),
  INCR or FIXED. A single beat touches one word: A[1:0] are ignored and WSTRB
  selects the bytes written; a read returns the whole word. A beat with WSTRB
  = 0 writes nothing.
- Exclusive accesses (AxLOCK) are carried out as normal accesses and answered
  OKAY, which tells the master the slave does not support them.

**Refused with `SLVERR`** (memory is not touched): WRAP bursts, the reserved
burst type, FIXED and narrow (AxSIZE below 32 bits) bursts of more than one
beat, and AxSIZE wider than 32 bits. A refused write's beats are accepted and
dropped, then BRESP is `SLVERR`; a refused read returns ARLEN+1 beats of zero
data with RRESP `SLVERR` and RLAST on the last.

A read word the HyperBus side never captured also returns as zero with
`SLVERR`, and the read completes.

**Ordering and bandwidth.** One transaction at a time, in the order accepted;
a read after a write sees the write. A write's data is queued before it goes
out (B comes once it is queued), and each burst costs CS#, three CA clocks and
the 2x latency on the bus, plus tRWR after a read. The bus moves 4 bytes per
HyperBus clock with two x8 devices or one x16 (800 MB/s at 200 MHz), 2 bytes
per clock with one x8; the AXI4 side moves at most 4 bytes per `clk_i` cycle.

## 12. Read capture and read training

### 12.1 How a read is captured

The device's read data arrives tCKD (1 to 5 ns) after CK, more than a bit
period apart across devices and temperature, so the capture cannot be a fixed
count. Three things find it:

1. **A coarse window** (`latency_gate`), opened a fixed number of clk0 cycles
   after CS# falls, once the latency has passed; it keeps the RWDS indication
   the device gives during the command phase from being mistaken for data.
2. **Beat 0** (`beat0_mark`): the first RWDS transition inside the window, seen
   by `hb_rwds_obs`. Capture runs from there, and holds a few cycles past
   the window's close for the pipeline (`RD_WINDOW_EXTEND` adds one more).
   The same edge decides the **word grouping**: which of the two IDDR samples
   holds a word's first beat (section 4.5). It is chosen per burst, so no
   board-dependent setting is needed, and TOBS[14:13] show the choice.
3. **A delay line per pad**, so each line's sample lands inside its data eye.
   Each loads its default tap after reset; with read training built, software
   moves them through TTAP and checks the result.

The receive window closes a fixed number of clk0 cycles after CS# rises, so
a single-beat read whose word arrives very late is refused with `SLVERR`
rather than returned wrong. Measured in simulation: on x16, about
1.2 HyperBus periods of round trip without `RD_WINDOW_EXTEND` and about
2.25 with it; an x8 lane keeps CS# low longer and is not refused within 2.5
periods. tCKD alone reaches 5 to 7 ns at 200 MHz, so set "Enable Read Capture
Window" there. Bursts are unaffected.

### 12.2 Why training exists, and what it does and does not set

The IDDR on every DQ and RWDS pad takes a snapshot at each rising and each
falling edge of clk0. Those instants are fixed by the clock. What varies is
when the data arrives: the memory's tCKD (1 to 5 ns in the datasheet, 5 to
7 ns for a HyperRAM 3.0 part at 200 MHz), the board, the pads and the FPGA's
clock tree, and tCKD drifts with voltage and temperature. A beat is on the pin
for half a HyperBus period, 2.5 ns at 200 MHz, and the guaranteed valid part
of it (tDV) is about 1.45 ns. Training moves each line's data, through the
delay cell in its input path, so that the snapshot lands in the middle of
that valid part.

| Training sets | Training does not set |
|---|---|
| The input delay tap of every DQ line and, optionally, every RWDS line: where inside the beat the snapshot falls. Taps are 12.5 ps apart on Nexus (0-191, 2.4 ns) and 10 ps on Avant (0-511) | Which two snapshots form a word (the "grouping"): the PHY decides that per burst from the RWDS edge, with no setting ([section 4.5](#45-hyperbus_phy-one-x8-lane)) |
| Each line's recorded passing window (TWIN), for software's own use | The write side: the DQ drivers have no delay cell, and the write timing is centred by the 90-degree CK launch and the one-cycle-early enable |
| | The CK phase: fixed by the PLL at 270 degrees; there is no run-time phase step |

Without training (`RD_TRAINING_EN` = 0) every line sits at its configurator
default for good, which is fine where the board has been characterised and
the taps written into the configurator ("Per-line Default Taps"); with it, the
defaults are only the starting point.

### 12.3 Who does what

The IP owns the actuators and the observers; the user owns the algorithm and
the decisions. "User" is whatever drives the AXI4-Lite registers: firmware on
a processor in the SoC, the hardware trainer in the eval design (`eval/eval_top.sv`, a state machine that
runs the same register sequence from a push button), or an external host or
agent over a debug link.

| The IP provides (hardware) | The user does (firmware, CPU, trainer, host) |
|---|---|
| One delay cell per DQ and RWDS pad, loaded with its default tap at reset | Chooses a scratch buffer in the HyperRAM (64 bytes the training may overwrite) and writes the training pattern through the AXI4 data port |
| A tap engine per lane: a TTAP write with GO moves the lines BIT_SEL selects, in every lane, to TARGET (reload to the default, then step), and reports BUSY, DONE, AT_LIMIT, CFLAG and CURRENT in TSTAT | Sweeps the taps: for each candidate tap, writes TTAP, waits for TSTAT.DONE, reads the pattern back and compares it bit by bit, which gives a pass/fail map per line per tap |
| TLINE: the current tap of every line, kept by the hardware after every move | Finds each line's passing window in that map, decides where to leave the line (the centre), and moves it there |
| TWIN: a record slot per line that the hardware never reads, for the window the user found | Records the window in TWIN, so a later reader (diagnostics, a retrain) can see what was found |
| The RWDS observer: beat 0 for the capture, the word grouping (TOBS[14:13]) and the drift monitor (TOBS.DRIFT, ERR_CNT, PATTERN), and `intr_o` on DRIFT | Handles lines with no window (leave them where they were, report), verifies with a final read, and decides what a failed line means for the system |
| IPCFG: whether training is built, the geometry and the clocks, so the user can size the sweep and refuse what the IP cannot do | Keeps the processor out of the way: invalidates its cache before reading the pattern back, keeps the buffer uncached or write-through, and fences register writes so a status read cannot overtake them |
| Refusals with SLVERR rather than silent misbehaviour: a GO before the previous move's DONE, a line the IP does not have, any training register in an IP built without training | Retrains when `intr_o` rises, then clears DRIFT with a write of 1 to TOBS |

Nothing in the IP decides a tap. It moves lines where it is told and reports
what it sees; the judgement of "this tap passed" is the user's comparison of
read data against the pattern it wrote.

### 12.4 The flow, start to finish

This is the sequence the eval design's trainer runs; any other user does
the same at register level.

1. **After reset.** The IP loads every line's default tap and TLINE's table;
   TSTAT.BUSY is high meanwhile. The user reads IPCFG: with TRAINING clear the
   rest of this list does not apply, and the lines stay at their defaults.
2. **Write the pattern.** 16 words whose two beats differ, at the chosen
   offset. The write side needs no training, so this lands correctly.
3. **Sweep.** For every candidate tap (every fourth tap and the last one,
   for example): write TTAP with GO, BIT_SEL = DQ0-DQ7 and TARGET =
   the tap; wait for TSTAT.DONE; read the 16 words back; for each line, note
   whether every bit it carries came back right (bit b of a word is DQ (b mod
   8), of lane 0 for bits 15:0 and lane 1 for bits 31:16). RWDS stays where
   it is during this pass.
4. **Find each line's window.** The widest run of passing taps in its map,
   then its two edges located tap by tap.
5. **Centre.** A TTAP command reaches the same line number in every lane, so
   lines that share a number are moved together to the centre of the window
   their lanes share. Each line's own window goes into TWIN.
6. **RWDS, the same way** (the eval design always does it): with the DQ
   lines at their centres, sweep the RWDS lines and
   judge them on all the DQ lines that trained. Since the PHY takes the word
   grouping from the RWDS edge, RWDS and DQ must keep their relative timing,
   and training RWDS alongside DQ is now the recommended setting.
7. **Verify.** Read the pattern once more at the taps the lines were left at.
8. **Run.** Every later read is observed. If TOBS.DRIFT rises, `intr_o`
   rises with it: run steps 2 to 7 again and clear DRIFT.

A line with no window, or whose lanes share none, is put back where it
started and reported. A larger sweep step is faster but can miss a window narrower than the step. A
full sweep is a few hundred microseconds to a few milliseconds, dominated by
the reads: each tap move is at most 191 steps of a few clk0 cycles.

### 12.5 The knobs and the statuses

The registers in training terms; [section 10](#10-register-map) has every
bit.

| Register | Role | The user writes | The IP reports |
|---|---|---|---|
| IPCFG | what was built | - | TRAINING, GEOMETRY (how many lanes), the clocks |
| TTAP | the command | TARGET (0-191 or 0-511), BIT_SEL (DQ0-DQ7, RWDS), GO | - |
| TSTAT | the engine | - | BUSY, DONE (TLINE updated too), AT_LIMIT (TARGET clamped), CFLAG (a delay cell at its end), CURRENT |
| TLINE | one line's position | LINE (lane x 9 + line; RWDS is line 8) | POS, the tap that line is at |
| TWIN | one line's window | MIN and MAX for the line TLINE selects | the same, read back |
| TOBS | the observer | DRIFT = 1 to clear it and the count | DRIFT, ERR_CNT, PATTERN of the last read, the grouping each lane chose |
| `intr_o` | the interrupt | - | follows DRIFT |

Configurator settings that shape training: Enable Read Training
(`RD_TRAINING_EN`), Default Read Delay Tap (`DEFAULT_TAP`) and Per-line
Default Taps ([section 8.1](#81-ip-configurator-radiant--propel)); and
Extend Read Capture Window (`RD_WINDOW_EXTEND`), which is not a training
setting but decides how late a single-beat read may arrive before it is
refused ([12.1](#121-how-a-read-is-captured)).

### 12.6 Drift: the IP's self-diagnosis

Training is right for the conditions at training time; tCKD and the delay
cells move with temperature and voltage, so a snapshot can creep toward a
beat edge over hours, and the data path would not notice before a bit flips.
The observer notices first. During a read RWDS is a strobe, high for beat A
and low for beat B, so the IDDR pair of every data cycle should read {1,0}
and repeat; a cycle that does not fit means a snapshot landed on an RWDS
edge, and the DQ snapshots, trained to the same instant, are at the edge of
their beats too. Each such cycle counts in ERR_CNT; the first sets DRIFT and
raises `intr_o`. The monitor only reports; it never alters data. It scores
exactly the cycles the read's data occupies (the controller tells it how
many), not the trailing cycles in which the memory holds RWDS at its last
level before releasing the bus; scoring those used to raise DRIFT on every
clean read on hardware. It observes
only while reads happen, so a long-idle system learns of drift on its first
read back; and it watches each lane's RWDS line as the proxy for that lane's
DQ lines.

## 13. Eval design and testbench

Both are written for the IP as Radiant generates it (IPGEN), not only for the
RTL in `rtl/`: Radiant copies `eval/` and `testbench/` beside every generated
instance, with `dut_params.v` and `dut_inst.v` written for that instance's
settings, and neither file names a module or instance inside the IP, whose
modules IPGEN renames.

### 13.1 `eval/eval_top.sv`: the eval design

A design that puts the IP on the LFMXO5-65T-EVN board and exercises it from
push buttons:

- **A traffic generator** that writes bursts of a pattern over a chosen range
  of the memory, reads them back and compares, in several modes (linear
  bursts, wrapped bursts, random single accesses, byte-masked writes, long
  bursts, PRBS data distinct per byte lane), and reports done, pass and error
  on LEDs. A device ID read at power-up is shown on LEDs too.
- **A hardware read trainer**, a state machine that runs the register sequence
  of [section 12.4](#124-the-flow-start-to-finish) from a button: sweep the
  DQ lines, then RWDS, centre each line and verify.
- **The clocks**: the Radiant PLL core (`pll_core_200m.v` for Nexus,
  `pll_core_200m_avant.v` for Avant) behind `hb_pll.v`, which computes the
  divider and phase settings from the frequencies in `dut_params.v`, so the
  same source serves every family and clock setting.
- **Constraints**: `constraints.pdc` with the board's pins, the reference
  clock, the clock groups and the timing exceptions the IP needs
  ([section 6.5](#65-timing-constraints)).

Only `eval_top.sv` is added to a Radiant project; it includes everything else
it needs from its directory. `QUICKSTART.md` has the build steps and the
button and LED assignments. A `SIM` parameter, 0 in a hardware build, lets
the testbench bypass the button debounce and drive the traffic generator's
arguments from ports.

### 13.2 `testbench/tb_top.sv`: the eval design's testbench

A self-checking testbench around `eval_top` with the IP inside it, run in
Radiant's Simulation Wizard or any Questa project. It builds the memory from
Infineon S27KS0641 models in whichever geometry `dut_params.v` gives: one or
two x8 models, or two sharing CS#, CK and RESET# for an x16 device. The
placeholder `testbench/s27ks0641.v` never drives DQ or RWDS; the full model
from Infineon is compiled in its place, with `+delay_mode_zero`.

The tests, in order:

| Test | Checks |
|---|---|
| 1-5 | The traffic generator's modes: linear bursts, wrapped bursts, random accesses, byte masks, a long burst |
| 6 | PRBS data with distinct upper and lower halves, so a swapped or stuck byte lane is caught |
| 7 | The device ID registers of every memory model, read through the IP |
| 8 | A latency-code sweep: every code the HyperBus clock allows, checked for the latency the device latched, the data, the capture window's placement and the controller's milestones |
| 9 | The hardware trainer configures the IP correctly: the lines a tap command moved, the taps it left them at, and the pattern read back at those taps |

## 14. Resource utilization

Radiant 2026.1, Synplify Pro with pipelining and retiming off,
LFMXO5-65T-8BBG484C, `hyperram_mc` as top, two x8 devices and every other
parameter at its RTL default (150 MHz system clock, 200 MHz HyperBus). LUT4s
and registers are the map report's.

| Build | LUT4s | Registers | EBR |
|---|---|---|---|
| Read training built, one default tap for every line | 1406 | 1093 | 6 |
| Read training built, every line its own default tap | 1549 | 1101 | 6 |
| Read training left out (`RD_TRAINING_EN` = 0) | 932 | 771 | 4 |

Four EBRs are the two clock-crossing FIFOs; read training adds one for the
line positions behind TLINE and one for the TWIN records. Different default
taps cost LUTs only with read training built, where the tap engine looks up
each group's default and compares the target with every line's. Synplify's
result moves by up to about 15 LUT4s
between runs of unchanged source.

## 15. Verification status

| Item | This revision | Notes |
|---|---|---|
| RTL simulation | Passed | 18 configurations (six families, three geometries; HyperBus 50-200 MHz, with three Avant copies at 250 MHz in simulation only; system 20-200 MHz, six with a clk270 error, five with a power-up wait off the default, each with its own board round trip, device hold, skews and driver-enable lateness), 3500 checks, all passing. The eval design's testbench: 18 configurations (six families, three geometries), 9/9 tests each; x16 on LFMXO5 12/12 with RWDS in training |
| Code coverage (union over the 18 configurations) | Measured | Statements 99.8%, branches 98.8%, conditions 91.1%, expressions 99.4%, FSM states 100%; every miss classified |
| FIFO (`hb_fifo`) | Passed | Stand-alone tests, both modes, both families, and the TX FIFO against the one it replaced: 82 of 82 runs |
| Configurator and packaging | Passed | An automated configurator test: 2600 generations over every family, geometry, density, clock and latency, both sides of every limit and every invalid combination, each checked |
| Hardware test | Passed | LFMXO5-65T-EVN, one x16 HyperRAM 3.0 device, the IP as Radiant generates it in a RISC-V SoC running a transaction and read-training test from firmware: at 150 MHz 111 of 111 checks, every tap clean on both lanes; at 200 MHz with `RD_WINDOW_EXTEND` the full transaction test passes (2026-10-19, with the read grouping, CS# and driver-enable fixes) |
| Static timing | Met | In the SoC build (one x16 device, LFMXO5-65T speed 8, clocks from a PLL, both HyperBus phases in one clock group) the HyperBus domain meets 200 MHz, at 210.66 MHz, with no failing path in the IP. The IP ships no constraints file of its own; the eval design's `constraints.pdc` carries the clock groups and the exceptions the IP needs (section 6.5) |

The simulation is functional: the memory model's setup and hold checks are 1
ps placeholders, so it does not prove timing margin. Timing margin comes from
static timing analysis with both HyperBus phases in one clock group.

## 16. Migrating from an earlier revision

- **HyperBus pins in the generated IP.** The IP's ports now match the RTL: the
  HyperBus pins are vectors (`hyperbus_clk_o`, `hyperbus_clkn_o`,
  `hyperbus_csn_o`, `hyperbus_resetn_o`, `hyperbus_rwds_io`, `hyperbus_dq_io`),
  sized by the geometry, and the `HYPERBUS_M0`/`HYPERBUS_M1` bus interfaces
  and the per-device ports are gone. A design wired to
  `hyperbus_<pin>_m0_*` and `hyperbus_<pin>_m1_*` must be re-wired: m0 is
  bit 0 (DQ[7:0]) and m1 is bit 1 (DQ[15:8]).
- **AXI4 address width.** `s_axi_awaddr` and `s_axi_araddr` are
  `AXI_ADDR_WIDTH` bits, the memory's size, instead of 32. Connect the low
  bits of the interconnect's address; the memory map's data window is the
  memory's size.
- **New settings.** Density per Device (`HYPERRAM_DENSITY`, default 64 Mbit);
  the number of devices and the DQ width are now selectable.
- **Registers.** CSR reads 0x00000080 and MCR CRT reads 0; they read undriven
  before.
- **Removed parameters.** `ONE_RANK_EN`, `DATA_COARSE_DELAY_VALUE` and
  `DATA_FINE_DELAY_VALUE` did nothing and are gone, with the configurator's
  "Use multiple Hyperram chips as 1 rank". An instantiation that sets them
  must drop them.
- **Power-up wait.** `TVCS_10US` now reaches the IP; earlier revisions waited
  150 us whatever it said. Its range is now checked (section 8.1).
- **Reset.** The release of `rst_n` is retimed into `clk_i` inside the IP, so
  the `clk_i` logic leaves reset two `clk_i` cycles after `rst_n` rises.
- **Internal.** Both clock-crossing FIFOs are now `hb_fifo`; the bus timing
  is unchanged. `axil_if`'s `OPT_LOWPOWER` parameter is gone (it was never
  set).
- **Eval design.** `eval/eval_top.sv`'s HyperBus pins are now the IP's
  vectors, with the IP's names and widths (from `dut_params.v`), so the
  eval design takes every geometry. Its per-device pins
  (`hyperbus_<pin>_m0_*`, `hyperbus_<pin>_m1_*`) are gone: in a board
  constraint file, m0 becomes bit 0 (DQ[7:0]) and m1 bit 1 (DQ[15:8]).

## 17. Directory structure

What the release contains:

```
hyperram_mc/
|-- rtl/                 the IP's RTL (Verilog-2001)
|-- eval/                the eval design: eval_top.sv, the PLL cores and
|                        hb_pll.v, constraints.pdc for LFMXO5-65T
|-- testbench/           tb_top.sv, the eval design's testbench, and the
|                        s27ks0641.v placeholder
|-- plugin/              plugin.py: configurator callbacks and DRCs
|-- doc/                 introduction.html, shown by Radiant and Propel
|-- metadata.xml         IP definition, settings and ports
|-- bus_interface.xml    AXI4, AXI4-Lite and interrupt interfaces
|-- memory_map.xml       register and data windows
|-- README.md            this file
|-- QUICKSTART.md        quick start: build the eval design, run it on
|                        the board
|-- IP Release Notes.md  release notes
`-- license.txt
```

`testbench/s27ks0641.v` is a licensing placeholder that never drives DQ or
RWDS; a simulation needs the full Infineon model in its place.

## 18. Documentation

- `doc/introduction.html`: the summary Radiant and Propel show.
- `QUICKSTART.md`: building the eval design and running it on the board.
- `IP Release Notes.md`: the release history.
