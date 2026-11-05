# -----------------------------------------------------------------------------
#   Copyright (c) 2025 by Lattice Semiconductor Corporation
#   ALL RIGHTS RESERVED
#   Subject to Lattice's Software License Agreement
# -----------------------------------------------------------------------------
# =============================================================================
# >>>>>>>>>>>>>>>>>>>>>>>>> COPYRIGHT NOTICE <<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<
# -----------------------------------------------------------------------------
#   Copyright (c) 2019 by Lattice Semiconductor Corporation
#   ALL RIGHTS RESERVED
# -----------------------------------------------------------------------------
#
#   Permission:
#
#      Lattice SG Pte. Ltd. grants permission to use this code
#      pursuant to the terms of the Lattice Reference Design License Agreement.
#
#
#   Disclaimer:
#
#      This VHDL or Verilog source code is intended as a design reference
#      which illustrates how these types of functions can be implemented.
#      It is the user's responsibility to verify their design for
#      consistency and functionality through the use of formal
#      verification methods.  Lattice provides no warranty
#      regarding the use or functionality of this code.
#
# ------------------------------------------------------------------------------
#
#                  Lattice SG Pte. Ltd.
#                  101 Thomson Road, United Square #07-02
#                  Singapore 307591
#
#
#                  TEL: 1-800-Lattice (USA and Canada)
#                       +65-6631-2000 (Singapore)
#                       +1-503-268-8001 (other locations)
#
#                  web: http://www.latticesemi.com/
#                  email: techsupport@latticesemi.com
#
# ------------------------------------------------------------------------------
#
# ==============================================================================
#                         FILE DETAILS
# Project               : iCE40UP
# File                  : plugin.py
# Title                 :
# Dependencies          : 1.
#                       : 2.
# Description           :
# ==============================================================================
#                        REVISION HISTORY
# Version               : 1.0.0
# Author(s)             :
# Mod. Date             :
# Changes Made          : Initial release.
# ==============================================================================

# ------------------------------------------------------------------------------
# External Functions
# ------------------------------------------------------------------------------

# ==============================================================================
# plugin.py
#
# This file serves TWO roles:
#   1. IP-configurator plugin  -- Radiant loads this module and calls the DRC /
#      helper functions below (e.g. check_dq_hyperram, referenced from the
#      metadata.xml drc= attributes).  In this mode Radiant injects the
#      runtime_info / PluginUtil globals.
#   2. IP componentGenerator   -- refreshes a dut_params.v for the eval design
#      (eval/eval_top.sv) after the IP instance is generated ("Generate"
#      button).  Radiant runs a
#      componentGenerator from the generated INSTANCE and only ships eval/ or
#      testbench/ scripts there (plugin/ is DRC-only, never copied), so
#      create-ipk.tcl duplicates THIS file into the package as
#      testbench/gen_dut_instance.py, which metadata.xml <generatorExe> points to.
#      See the generator section at the bottom of this file.
#
#      It does NOT emit dut_inst.v.  Radiant IPGEN builds the instantiation
#      template itself from metadata.xml <lsccip:ports>, so a second hand-
#      maintained copy here could only ever drift out of step with the port
#      list -- which is exactly what happened when hyperbus_clk270_i was added.
#
# The generator main() is guarded so it runs ONLY when this file is executed as
# a script, never when the module is imported/loaded for the DRC plugin role.
# ==============================================================================
import os
import sys
# NOTE: Radiant runs the componentGenerator (bottom of this file) with its own
# stripped-down interpreter (ispfpga/data/python) that ONLY provides os / sys /
# io -- json, re, string and collections are all missing.  Keep the top-level
# imports to os / sys and parse the .cfg by hand (see _gen_parse_cfg_text).

# Devices that need PLLD but are NOT named with a J+ "P" suffix.
#
# THERE IS NO RULE. Each of these was measured: the build either raises
# ERROR 52371000 with PLL, or it does not. Nothing coarser predicts it --
#
#   device          sub-family   needs PLLD
#   LFMXO5-130T     jd5b00       yes
#   LFMXO5-90T      jd5b00       yes
#   LFMXO5-75TDQ    lfmxo5t1     yes
#   LFMXO5-65T      lfmxo5t1     NO      <- same sub-family as 75TDQ
#   LFMXO5-100TP    lfmxo5t      yes (caught by the "P" suffix)
#   LFMXO5-100T     lfmxo5t      NO      <- same sub-family as 100TP
#   LFMXO5-65TDQ    lfmxo5t      NO
#
# Sub-family splits both ways, and so does the name: 75TDQ and 65TDQ share a
# suffix and differ, 130T and 65T share one and differ. Among the TDQ parts
# only 75TDQ needs PLLD -- 55TDQ, 55TDQE and 65TDQ do not.
#
# THE LIST IS COMPLETE FOR LFMXO5 as of Radiant 2026.2. All 31 devices in the
# family's device table were swept, one eval_top synthesis each: 28 build, and
# exactly six need PLLD --
#     by the "P" suffix : LFMXO5-25P, LFMXO5-55TP, LFMXO5-100TP
#     by this list      : LFMXO5-75TDQ, LFMXO5-90T, LFMXO5-130T
# The other 22 synthesise clean with PLL. Three parts take no valid part number
# in any of 24 package/speed combinations and so could not be tested:
# LFMXO5-15D-AQA, LFMXO5-15D-HBN, and jd5b103, which is an engineering alias of
# the 130T rather than an orderable part. jd5b103 is listed below anyway, since
# it names the same silicon.
#
# A LATER RADIANT MAY ADD PARTS. Re-run the sweep against a new release rather
# than assuming this still holds.
#
# WHY A LIST AND NOT THE ARCHITECTURE. The obvious fix is to key on the
# architecture, and it cannot be done: runtime_info.device_info.architecture(1)
# returns "LFMXO5" for LFMXO5-130T, LFMXO5-65T and LFMXO5-25P alike -- the
# family, not the sub-family -- which was confirmed by probing the live API
# during generation. The whole interface is
#     architecture, device, get_hard_ip_num_map, get_io_list,
#     get_memory_size_map, get_memory_type_list, operation, package, part, speed
# and none of it reports the sub-family. get_hard_ip_num_map comes closest,
# giving a PLL COUNT (4 on the 130T, 2 on the 65T), but not which primitive
# those PLLs are. So the device name is the only signal available.
#
# IF A FUTURE jd5b00 PART IS MISSED the build does not silently misbehave: it
# reaches PLL and postsyn stops with
#     ERROR 52371000 - Current device doesn't support PLL instance ...
#                      Please use primitive PLLD instead.
# which names both the problem and the fix. Add the device here when that
# happens.
PLLD_DEVICES = frozenset((
    "lfmxo5-130t",
    "lfmxo5-90t",
    "lfmxo5-75tdq",
    "jd5b103",
))


def check_is_jp_device():
    """True for a part that needs PLLD instead of PLL/PLLA.

    Two families of them, and the name is the only way to tell:

      * J+ parts, whose device name ends in "P" -- LFMXO5-25P, LIFCL-40P.
      * The jd5b00 sub-family, PLLD_DEVICES above, whose names end in "T" and
        which the original suffix rule therefore missed. LFMXO5-130T and
        LFMXO5-90T were both measured failing postsyn with ERROR 52371000 and
        both mapping with zero errors once IS_JP_DEVICE was set.

    Reaching PLL or PLLA on any of them fails postsyn with
        ERROR 52371000 - Current device doesn't support PLL instance ...
                         Please use primitive PLLD instead.

    The result is published as the IS_JP_DEVICE verilog_macro in metadata.xml,
    which is what eval/pll_core_200m.v's `ifdef selects on.

    NOTE softip-ddr3_mc carries the suffix-only form of this check. The two
    were deliberately kept identical so the IPs agree on what "J+" means; they
    no longer do, and ddr3 has the same gap on these parts.
    """
    # device(1) can come back None -- seen on LFCPNX-50P, where it took the
    # whole generation down with
    #     AttributeError: 'NoneType' object has no attribute 'lower'
    # reported as "Error ... in SettingInstance: IS_JP_DEVICE" and ipgen exit 1.
    # A device this cannot read is reported as NOT J+, which is the safe way
    # round: the worst case is a build that reaches PLL on a J+ part and fails
    # postsyn with a message naming PLLD, rather than no IP at all.
    dev = runtime_info.device_info.device(1)
    if not dev:
        return False
    dev = dev.strip().lower()
    return dev.endswith('p') or dev in PLLD_DEVICES


def get_device_name():
    x = runtime_info.device_info.architecture(1)
    if x in ("LIFCL", "LFD2NX", "LFCPNX","LFMXO5","jd5r00"):
        return "LIFCL"
    elif x in ("LATG1", "LAV-AT"):
        return "LATG1"
    else:
        PluginUtil.post_error("the device is not supported.")
        return x

def check_dq_hyperram(dq_io_num, hyperram_num):
    """
    DRC callback for both DQ_IO_NUM and HYPERRAM_NUM, which depend on each
    other (rtl/hyperram_mc.v): two devices must both be x8, and an x16
    HyperRAM 3.0 device must be the only one. Whichever setting was changed
    last, the other combination is reported.
    """
    try:
        dq = int(dq_io_num)
        num = int(hyperram_num)
    except (TypeError, ValueError):
        return
    if dq == 16 and num != 1:
        PluginUtil.post_error(
            "Two HyperRAM devices must both be x8, and an x16 (HyperRAM 3.0) "
            "device must be the only one. Set Number of HyperRAM Devices to 1 "
            "for x16, or DQ Width per Device to x8 for two devices."
        )


# ---- Memory size ----------------------------------------------------------------
# Must agree with rtl/hyperram_mc.v (HYPERRAM_DENSITY, AXI_ADDR_WIDTH): the
# controller's word address reaches 64 MB, 512 Mbit, in all.
HYPERRAM_DENSITIES = (32, 64, 128, 256, 512)
MEM_MAX_MBIT = 512


def density_options(hyperram_num):
    """Densities per device whose total the controller can address."""
    num = int(hyperram_num)
    return [("%d Mbit" % d, d) for d in HYPERRAM_DENSITIES if num * d <= MEM_MAX_MBIT]


def check_density(hyperram_num, density):
    """DRC callback for HYPERRAM_DENSITY: the total must fit 64 MB."""
    try:
        num = int(hyperram_num)
        mbit = int(density)
    except (TypeError, ValueError):
        return
    if num * mbit > MEM_MAX_MBIT:
        PluginUtil.post_error(
            "%d devices of %d Mbit is %d MB; the controller addresses at most "
            "64 MB. Choose %d Mbit or less per device."
            % (num, mbit, num * mbit // 8, MEM_MAX_MBIT // num)
        )


def axi_addr_width(hyperram_num, density):
    """Byte address width spanning the memory: HYPERRAM_NUM x density Mbit."""
    total = int(hyperram_num) * int(density) * 131072
    width = 0
    while (1 << width) < total:
        width += 1
    return width


# ---- HyperBus clock and initial latency --------------------------------------
# Must agree with rtl/hyperram_mc.v (HB_MHZ_MAX, INITIAL_LATENCY_MIN).
AVANT_FAMILIES = ("LAV-AT", "LATG1", "LN2-CT", "LN2-MH", "kr6a00")

# HyperRAM speed-grade table for the initial-latency codes the IP offers:
# (CR0[7:4] code, clocks, highest HyperBus clock in MHz). 7 clocks runs above
# 200 MHz only on a 250 MHz-grade device, and HyperRAM 1.0 devices reserve it.
LATENCY_CODES = ((0, 5, 133), (1, 6, 166), (2, 7, 250))


def hb_clock_max(family):
    """Highest HyperBus clock, in MHz, the IP supports on this family."""
    return 250 if family in AVANT_FAMILIES else 200


# ---- Power-up wait --------------------------------------------------------------
# Must agree with rtl/hyperram_mc.v (TVCS_10US_MIN, TVCS_10US_MAX).
def tvcs_max(sysbus_mhz):
    """
    Largest TVCS_10US the IP takes at this system clock: MTR_EXT.TVCS holds
    the wait as SYSBUS_CLOCK_MHZ x TVCS_10US x 10 clk_i cycles in 16 bits.
    """
    return 65535 // (10 * int(sysbus_mhz))


def initial_latency_min(hb_mhz):
    """Shortest initial-latency code the speed-grade table allows at hb_mhz."""
    for code, _clocks, fmax in LATENCY_CODES:
        if int(hb_mhz) <= fmax:
            return code
    return LATENCY_CODES[-1][0]


def initial_latency_options(hb_mhz):
    """Initial-latency codes legal at hb_mhz, labelled in clocks."""
    lo = initial_latency_min(hb_mhz)
    return [("%d clocks" % clocks, code)
            for code, clocks, _fmax in LATENCY_CODES if code >= lo]


def check_initial_latency(hb_mhz, latency):
    """
    DRC callback for INITIAL_LATENCY. A code shorter than the HyperBus clock
    allows leaves the device less than its access time to fetch the first
    word; the device takes it without complaint and reads return wrong data.
    """
    try:
        mhz = int(hb_mhz)
        code = int(latency)
    except (TypeError, ValueError):
        return
    if code < initial_latency_min(mhz):
        PluginUtil.post_error(
            "Initial Latency code %d is too short for a %d MHz HyperBus clock; "
            "the shortest legal code is %d." % (code, mhz, initial_latency_min(mhz))
        )


# ---- Read-delay default taps --------------------------------------------------
# Must agree with rtl/hyperram_mc.v (TAP_DEF_MAX).
def default_tap_max(family):
    """
    Largest default tap a read-delay line takes: 0..511 on Avant. On Nexus a
    line loads its fine cell and the tap controller starts it in coarse band
    0, so 0..63.
    """
    return 511 if family in AVANT_FAMILIES else 63


def line_tap_str(per_line, line_tap, default_tap):
    """
    One line's DEL_VALUE text: its own tap with per-line taps on, the common
    default otherwise.
    """
    return str(int(line_tap) if per_line else int(default_tap))


def get_top_module_name():
    """
    Returns the top-level module name for the IP.
    This function is called by Propel Builder to determine the top module name.
    """
    return "hyperram_mc"

def get_file_list():
    """
    Returns a list of RTL files to include in the design.
    This function is called by Propel Builder to get the file list.
    """
    # Propel Builder will automatically discover RTL files from the rtl/ directory
    # This function can be used to customize the file list if needed
    return []


# =============================================================================
#  IP componentGenerator -- refresh the eval design's instance parameters
# -----------------------------------------------------------------------------
#  Registered in metadata.xml (<lsccip:componentGenerators>) so Radiant runs
#  this file as a script after the IP instance is generated ("Generate" button).
#
#  It refreshes a dut_params.v, the parameter file eval/eval_top.sv includes
#  (the repository's own copies for simulation are sim/tb_top/<geometry>/),
#  using the parameter values chosen in the IP wizard (read from the generated
#  <instance>.cfg). The example_design/ directory is no longer released; the
#  eval design is what ships, and a generated IP writes its dut_params.v beside
#  its own eval files.
#
#  dut_inst.v is NOT written here.  Radiant IPGEN derives the instantiation
#  template from metadata.xml <lsccip:ports>, which is the single source of
#  truth for the port list; anything hand-maintained alongside it just drifts.
#
#  IMPORTANT -- output location:
#  The generator runs from a copy inside the generated IP instance (installed
#  .ipk), so it cannot auto-discover this source repo.  It therefore writes to:
#      1) $HYPERRAM_MC_EXAMPLE_DIR   (if the environment variable is set), else
#      2) DEFAULT_OUT_DIR below      (a development checkout's J10 directory,
#         kept for the legacy example_design/J10_HyperRam layout).
#  Edit DEFAULT_OUT_DIR if the repo moves, or set HYPERRAM_MC_EXAMPLE_DIR.
# =============================================================================

# ---- Absolute fallback path (legacy example design directory) ----------------
DEFAULT_OUT_DIR = r"C:\project\HyperRAM\Development\hyperram_mc\example_design\J10_HyperRam"

# ---- Defaults (used when a setting is missing from the generated .cfg) -------
# These mirror the J10NX example configuration (S80KS2564 HyperRAM 3.0, x16).
GEN_DEFAULTS = {
    "FAMILY":           "LFMXO5",
    "DQ_IO_NUM":        16,
    "HYPERRAM_NUM":     1,
    "HYPERRAM_DENSITY": 256,
    "ID_W":             4,
    "SYSBUS_CLOCK_MHZ": 125,
    "HYPERBUS_CLOCK_MHZ": 200,
    "INITIAL_LATENCY":  2,
    "RD_WINDOW_EXTEND": 1,
    "TVCS_10US":        15,
    "RD_TRAINING_EN":   1,
    "DEFAULT_TAP":      48,
    "DEFAULT_TAP_STR":  "48",
}
# Per-line DEL_VALUE text, lane 0 then lane 1, DQ0..DQ7 then RWDS. Empty
# here means "the common default"; filled in from DEFAULT_TAP_STR below.
GEN_LINE_KEYS = tuple("DEFAULT_TAP_L%d_%s_STR" % (lane, line)
                      for lane in (0, 1)
                      for line in ("D0", "D1", "D2", "D3", "D4", "D5", "D6", "D7", "RWDS"))
for _k in GEN_LINE_KEYS:
    GEN_DEFAULTS[_k] = ""
GEN_BOOL_KEYS = ("RD_WINDOW_EXTEND", "RD_TRAINING_EN")
# Keys whose value is a Verilog string literal (kept as text, not int-coerced).
GEN_STR_KEYS = (
    "FAMILY",
    "DEFAULT_TAP_STR",
) + GEN_LINE_KEYS


def _gen_parse_cfg_text(text):
    """Minimal parser for the flat <instance>.cfg JSON object.

    Radiant's bundled generator interpreter has no json module, so this handles
    the simple  "key": value  pairs (value = int / float / quoted string /
    true / false) that the IP wizard writes.  Not a general JSON parser; the
    wizard cfg is always a flat object of scalars.
    """
    result = {}
    body = text.strip()
    lb = body.find("{")
    rb = body.rfind("}")
    if lb != -1 and rb != -1 and rb > lb:
        body = body[lb + 1:rb]
    for chunk in body.split(","):
        if ":" not in chunk:
            continue
        key, _, val = chunk.partition(":")
        key = key.strip().strip('"').strip("'").strip()
        val = val.strip()
        if not key or not val:
            continue
        if len(val) >= 2 and val[0] in ('"', "'") and val[-1] == val[0]:
            result[key] = val[1:-1]
            continue
        low = val.lower()
        if low == "true":
            result[key] = True
        elif low == "false":
            result[key] = False
        elif low in ("null", "none"):
            continue
        else:
            try:
                result[key] = int(val)
            except ValueError:
                try:
                    result[key] = float(val)
                except ValueError:
                    result[key] = val
    return result


def _gen_to_int_bool(value):
    """Coerce a .cfg value (bool / number / string) to an int, or None."""
    if isinstance(value, bool):
        return 1 if value else 0
    if isinstance(value, (int, float)):
        return int(value)
    if isinstance(value, str):
        s = value.strip().lower()
        if s in ("true", "1"):
            return 1
        if s in ("false", "0"):
            return 0
        try:
            return int(s)
        except ValueError:
            return None
    return None


def _gen_read_settings():
    """Read wizard parameter values from the generated <instance>.cfg (JSON)."""
    vals = dict(GEN_DEFAULTS)
    try:
        inst_dir = os.path.realpath(
            os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
        inst_name = os.path.basename(inst_dir)

        cfg_path = os.path.join(inst_dir, inst_name + ".cfg")
        if not os.path.isfile(cfg_path):
            cfg_path = None
            for f in os.listdir(inst_dir):
                if f.endswith(".cfg"):
                    cfg_path = os.path.join(inst_dir, f)
                    break

        if cfg_path and os.path.isfile(cfg_path):
            with open(cfg_path, "r") as fh:
                data = _gen_parse_cfg_text(fh.read())
            lower = {str(k).lower(): v for k, v in data.items()}
            for key in GEN_DEFAULTS:
                raw = lower.get(key.lower())
                if raw is None:
                    continue
                if key in GEN_STR_KEYS:
                    if raw is not None and str(raw).strip() != "":
                        vals[key] = str(raw).strip()
                else:
                    iv = _gen_to_int_bool(raw)
                    if iv is not None:
                        vals[key] = iv
            print("[plugin.gen] settings from {}".format(cfg_path))
        else:
            print("[plugin.gen] no .cfg found; using defaults")
    except Exception as exc:  # never let settings parsing break generation
        print("[plugin.gen] settings read failed ({}); using defaults"
              .format(exc))

    # x16 (HyperRAM 3.0) is only valid for a single device -- keep consistent.
    if vals.get("DQ_IO_NUM") == 16:
        vals["HYPERRAM_NUM"] = 1
    # Derived exactly as metadata.xml derives them.
    vals["RWDS_IO_NUM"] = 2 if vals["DQ_IO_NUM"] == 16 else vals["HYPERRAM_NUM"]
    vals["AXI_ADDR_WIDTH"] = axi_addr_width(vals["HYPERRAM_NUM"], vals["HYPERRAM_DENSITY"])
    # DEL_VALUE is a string parameter, but it represents the same absolute
    # default tap. Derive it here even if a Radiant .cfg omits hidden settings.
    vals["DEFAULT_TAP_STR"] = str(vals["DEFAULT_TAP"])
    for key in GEN_LINE_KEYS:
        if vals[key] == "":
            vals[key] = vals["DEFAULT_TAP_STR"]
    return vals


def _gen_render_dut_params(v):
    return (
        "// =============================================================================\n"
        "//  dut_params.v -- HyperRAM Memory Controller IP instance parameters\n"
        "//\n"
        "//  GENERATED by plugin/plugin.py (Radiant IP componentGenerator, runs on\n"
        "//  'Generate').  Values reflect the IP wizard selections.\n"
        "//  Do not hand-edit; re-run IP generation to refresh.\n"
        "//\n"
        "//  Source of truth for these parameters:\n"
        "//    - User-configurable settings : ../../metadata.xml  (<lsccip:settings>)\n"
        "//    - Port / interface mapping   : ../../metadata.xml + ../../bus_interface.xml\n"
        "//\n"
        "//  This file is `included` by the example top-level\n"
        "//  (machxo5_nx_65t/eval_top.sv) and by the IPGEN-generated dut_inst.v to\n"
        "//  size and configure the hyperram_mc instance.\n"
        "// =============================================================================\n"
        "\n"
        "// ---- Device value (not a user setting; fixed by the target device) -----------\n"
        'localparam FAMILY     = "{FAMILY}";   // target FPGA family\n'
        "\n"
        "// ---- IP settings (ids mirror metadata.xml <lsccip:setting>) ------------------\n"
        'localparam HYPERRAM_NUM     = {HYPERRAM_NUM};    // metadata: "Number of HyperRAM Devices"\n'
        'localparam DQ_IO_NUM        = {DQ_IO_NUM};    // metadata: "DQ Width per Device" (16 = HyperRAM 3.0 x16)\n'
        'localparam HYPERRAM_DENSITY = {HYPERRAM_DENSITY};  // metadata: "Density per Device" (Mbit)\n'
        'localparam RWDS_IO_NUM      = {RWDS_IO_NUM};    // derived: RWDS pads, 2 for x16\n'
        'localparam AXI_ADDR_WIDTH   = {AXI_ADDR_WIDTH};   // derived: "AXI4 Address Width", spans the memory\n'
        'localparam ID_W             = {ID_W};    // metadata: "ID Width"\n'
        'localparam SYSBUS_CLOCK_MHZ = {SYSBUS_CLOCK_MHZ};  // metadata: "System Clock Frequency (MHZ)"\n'
        'localparam HYPERBUS_CLOCK_MHZ = {HYPERBUS_CLOCK_MHZ};  // metadata: "HyperBus Clock Frequency (MHZ)"\n'
        "// CR0[7:4] code: 0 -> 5 clocks, 1 -> 6, 2 -> 7. At least the shortest the speed-grade\n"
        "// table allows at HYPERBUS_CLOCK_MHZ (5 up to 133 MHz, 6 up to 166 MHz, 7 above);\n"
        "// a shorter code reads back wrong data on hardware.\n"
        'localparam INITIAL_LATENCY  = {INITIAL_LATENCY};    // metadata: "Initial Latency"\n'
        'localparam RD_WINDOW_EXTEND = {RD_WINDOW_EXTEND};    // metadata: "Extend Read Capture Window"\n'
        'localparam TVCS_10US        = {TVCS_10US};   // metadata: "power-up reset time (10us based)" (15 = 150 us)\n'
        "\n"
        "// ---- Read delay ---------------------------------------------------------------\n"
        'localparam RD_TRAINING_EN  = {RD_TRAINING_EN};    // metadata: "Enable Read Training"\n'
        "localparam DEFAULT_TAP     = {DEFAULT_TAP};   // metadata: \"Default Read Delay Tap\"\n"
        'localparam DEFAULT_TAP_STR = "{DEFAULT_TAP_STR}";\n'
        "// Each line's DEL_VALUE text (metadata: \"Per-line Default Taps\"); L0 is\n"
        "// device 0, L1 device 1, DQ0..DQ7 then RWDS.\n"
        + "".join('localparam {0:<23} = "{{{0}}}";\n'.format(k) for k in GEN_LINE_KEYS)
    ).format(**v)


def _gen_write_file(path, text):
    with open(path, "w", newline="\n") as fh:
        fh.write(text)
    print("[plugin.gen] wrote {}".format(path))


def generate_dut_files():
    """Refresh the eval design's dut_params.v (generator entry).

    dut_inst.v is deliberately not written: Radiant IPGEN emits the
    instantiation template from metadata.xml <lsccip:ports>.
    """
    vals = _gen_read_settings()
    out_dir = os.environ.get("HYPERRAM_MC_EXAMPLE_DIR", DEFAULT_OUT_DIR)
    try:
        if not os.path.isdir(out_dir):
            os.makedirs(out_dir)
        _gen_write_file(os.path.join(out_dir, "dut_params.v"),
                        _gen_render_dut_params(vals))
        print("[plugin.gen] refreshed eval design parameter file in {}"
              .format(out_dir))
    except Exception as exc:  # never fail IP generation because of this helper
        print("[plugin.gen] WARNING: could not write to {} ({})"
              .format(out_dir, exc))


def _invoked_as_generator():
    """True only when Radiant runs this file as a standalone componentGenerator
    process (python plugin.py).  The DRC-plugin role imports this module (name
    != "__main__") and/or injects runtime_info / PluginUtil, so the generator
    is skipped in that case."""
    if "PluginUtil" in globals() or "runtime_info" in globals():
        return False
    return __name__ == "__main__"


if _invoked_as_generator():
    generate_dut_files()
    sys.exit(0)