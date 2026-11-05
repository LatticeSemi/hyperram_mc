# HyperRAM Memory Controller - Quick Start

Two things you can do with this repository: build the eval design for the
LFMXO5-65T board, and run it. The eval design (`eval/`) ships with the IP.

---

## Contents

- [Prerequisites](#prerequisites)
- [Getting the IP](#getting-the-ip)
- [Building the eval design](#building-the-eval-design)
- [Running on the board](#running-on-the-board)
- [Using the IP in your own design](#using-the-ip-in-your-own-design)

---

## Prerequisites

- **Git**, to clone the repository.
- **Lattice Radiant** 2026.1 or later, with Synplify as the synthesis tool.
- **To simulate the eval design's testbench** (`testbench/tb_top.sv`): Questa
  (the Radiant bundle's `vsim -radiant_q`) and the Infineon S27KS0641 Verilog
  model. `testbench/s27ks0641.v` is a licensing placeholder that never drives
  DQ or RWDS; download the model from Infineon (free myInfineon account) and
  compile it in place of the placeholder.
- For the board: an **LFMXO5-65T-EVN** (MachXO5-NX-65T development board, with
  its HyperRAM 3.0 x16 device) and Lattice Programmer.

---

## Getting the IP

The IP is distributed as a Git repository, and Radiant and Propel pick it up
from their local IP repositories: `RadiantIPLocal` for Radiant and
`PropelIPLocal` for Propel, both in your home directory (the IP Catalog's
settings show the path in use). Clone the repository into the one you need:

```bash
# Radiant
cd ~/RadiantIPLocal
git clone https://github.com/LatticeSemi/hyperram_mc.git

# Propel
cd ~/PropelIPLocal
git clone https://github.com/LatticeSemi/hyperram_mc.git
```

Check out the release tag you want, then refresh the IP Catalog (Radiant:
the refresh button at the top of the catalog; Propel: Refresh in the IP
catalog view). `hyperram_mc` appears under the local repository, at the
version in its `metadata.xml`. To update the IP later, pull in the clone and
refresh the catalog again.

---

## Building the eval design

The eval design is a traffic generator around the IP, with the PLL and the
constraints for the LFMXO5-65T-EVN. It is what Radiant copies beside a
generated IP instance.

1. **Generate the IP.** In Radiant open the IP Catalog, find `hyperram_mc`
   under the local repository ([Getting the IP](#getting-the-ip)) and
   generate it with:
   - Device Architecture `LFMXO5`, one HyperRAM device, DQ width 16, density
     256 Mbit (the board's HyperRAM 3.0 device);
   - System Clock 125 MHz, HyperBus Clock 200 MHz, Initial Latency code 2;
   - Read Training enabled, and **Enable Read Capture Window** on for
     200 MHz (the device's clock-to-data delay alone exceeds one period there;
     see README section 12).

   The generated instance directory contains `rtl/<instance>.sv`, the IP, and
   `eval/` with `eval_top.sv`, the PLL cores, `constraints.pdc` and
   `dut_params.v` / `dut_inst.v` sized for your settings.

2. **Make the project.** Create a Radiant project for `LFMXO5-65T-8BBG484C`,
   Synplify Pro, and add two source files: the generated `rtl/<instance>.sv`
   and `eval/eval_top.sv`. `eval_top.sv` includes everything else it needs
   from its own directory (`dut_params.v`, `dut_inst.v`, the PLL cores,
   `hb_pll.v`, the synchronisers). Add `eval/constraints.pdc` as the physical
   constraint file: it carries the pin locations, I/O standards, the reference
   clock and the timing exceptions the IP needs. Set `eval_top` as the top
   module.

3. **Build.** Run synthesis through bitstream. The HyperBus domain closes at
   200 MHz on speed grade 8; if it misses, raise the placement effort
   (Strategy: `PlcIterParDes` 10, `ImposeHoldTimeCorrect`, `StopZero`) before
   suspecting the design. In the map report's I/O table every DQ pad should
   show `T` in the REG column: the per-pad tristate registers were packed into
   the I/O cells.

The same flow builds for any other supported device: change the device, the
pin locations and the PLL settings in `constraints.pdc` and `dut_params.v`.

**Simulating it.** `testbench/tb_top.sv` is a self-checking testbench around
the eval design and the generated IP (README section 13). Be sure to add the 
testbench/tb_top.sv to the Radiant project first before running the simulation. 
Run it from Radiant's Simulation Wizard with `tb_top` as the top, the generated 
`eval/` and `testbench/` directories on the include path, and the full Infineon
S27KS0641 model compiled in place of the placeholder. It ends with a pass/fail 
summary of its nine tests.

---

## Running on the board

Program the bitstream, then use the board's switches and LEDs
(`eval/constraints.pdc` names every pin):

| Control | Function |
|---|---|
| SW2 (D6) | Reset. Hold it to restart the IP's power-up sequence |
| SW4 (D5) | Start a traffic run: 16-beat burst writes of a pattern over the memory, read back and compared |
| SW1 (W5) | Run a read-training tap sweep through the IP's registers |
| DIPSW1, DIPSW2 (T19, T20) | Traffic mode: pattern and address range |

| LED | Meaning |
|---|---|
| LED_0 (E20) | Traffic run done |
| LED_1 (E21) | Traffic run passed |
| LED_17 (A15, red) | Traffic run found an error |
| LED_4 (D19) | Heartbeat |
| LED_5, LED_6 (D18, B20) | The device ID read at power-up |
| LED_7 (A21) | Reset is released |
| D14, D15 (C18, A20) | Training sweep done, training sweep passed |

Press SW4 after the heartbeat starts. A pass lights LED_0 and LED_1; an error
lights LED_17. The training sweep (SW1) moves every line's delay tap through
its range and lights D15 when a passing window was found on every line.

---

## Using the IP in your own design

Instantiate the generated `<instance>.sv`, or `rtl/hyperram_mc.v` directly
with the parameters in README section 8.2. The IP contains no PLL: supply the
system clock on `clk_i`, the HyperBus clock on `hyperbus_clk_i` and the same
clock at 270 degrees on `hyperbus_clk270_i` (README section 6). Drive `rst_n`
from your reset ANDed with the PLL's lock.

Copy the timing exceptions from `eval/constraints.pdc`; the IP ships no
constraint file of its own.

---

## Additional resources

- [README.md](README.md): the IP in full.
- [doc/introduction.html](doc/introduction.html): the summary Radiant shows.
- [IP Release Notes.md](IP%20Release%20Notes.md): release history.
