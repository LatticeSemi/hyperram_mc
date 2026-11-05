# IP Release Notes

## 1. Introduction

This document contains the Release Notes for the HyperRAM Memory Controller IP. For specific details about the IP, refer to the following:
- README.md
- QUICKSTART.md

---

## HyperRAM Memory Controller IP v1.1.0

| Software | Software Version | Summary of Changes |
|----------|------------------|-------------------|
| Lattice Radiant | 2026.2 | • Added: single x16 HyperRAM 3.0 device support, alongside one or two x8 devices<br>• Added: configurator settings for Number of HyperRAM Devices, DQ Width per Device and Density per Device (32 to 512 Mbit per device, up to 64 MB total), with rule checks between them<br>• Added: Avant family support (LAV-AT, LATG1, LN2-CT, LN2-MH) in addition to Nexus<br>• Added: read training with run-time delay taps per lane and per DQ line, controlled through the AXI4-Lite registers, with per-line default taps in the configurator (Enable Read Training, Extend Read Capture Window)<br>• Added: eval design support for J+ devices (device names ending in P) on Radiant releases after 2025.2<br>• Interface change: the HyperBus pins are now vectors sized by the geometry (hyperbus_clk_o, hyperbus_clkn_o, hyperbus_csn_o, hyperbus_resetn_o, hyperbus_rwds_io, hyperbus_dq_io). The per-device _m0/_m1 ports and the HYPERBUS_M0/M1 bus interfaces are removed<br>• Interface change: s_axi_awaddr and s_axi_araddr are AXI_ADDR_WIDTH bits wide (22 to 26, the memory size) instead of 32<br>• Changed: rst_n may be released at any time, its release is retimed inside the IP<br>• Changed: the eval design (eval/) replaces example_design/ and supports every family and geometry. Common CDC modules from the Lattice IP library (lscc_sync, lscc_reset_async) are included in the package<br>• Removed: the ONE_RANK_EN, DATA_COARSE_DELAY_VALUE, DATA_FINE_DELAY_VALUE and OPT_LOWPOWER parameters, which had no effect<br>• Fixed: a read could hang the IP under some RREADY patterns<br>• Fixed: the power-up reset time setting (TVCS_10US) had no effect<br>• Fixed: CSR status flags and reserved bits read undriven, they now read 0<br>• Fixed: read data capture is now robust to board round-trip delay (word pairing is selected per burst from RWDS) and CS# is held through the last read beat<br>• Fixed: write data could be corrupted in the first beat at 200 MHz, the DQ drivers now enable one cycle early with a tristate register per pad<br>• Hardware verified: LFMXO5-65T-EVN with one x16 HyperRAM 3.0 device at 150 MHz and 200 MHz |

---## HyperRAM Memory Controller IP v1.0.2

| Software | Software Version | Summary of Changes |
|----------|------------------|-------------------|
| Lattice Radiant | 2025.2 | • Update QUICKSTART.md to be clearer in the Simulation instruction<br>• Update details in the Support section |

---## HyperRAM Memory Controller IP v1.0.1

| Software | Software Version | Summary of Changes |
|----------|------------------|-------------------|
| Lattice Radiant | 2025.2 | • Add simulation support<br>• Add example design for simulation<br>• Update documentation |

---## HyperRAM Memory Controller IP v1.0.0

| Software | Software Version | Summary of Changes |
|----------|------------------|-------------------|
| Lattice Radiant | 2025.2 | • Initial release of HyperRAM Memory Controller IP<br>• Supports AXI4 and AXI4-Lite interfaces<br>• Configurable for single and dual HyperRAM devices<br>• Includes complete RTL implementation, testbench, and documentation |

---
