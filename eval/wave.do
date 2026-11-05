# -----------------------------------------------------------------------------
#   Copyright (c) 2025 by Lattice Semiconductor Corporation
#   ALL RIGHTS RESERVED
#   Subject to Lattice's Software License Agreement
# -----------------------------------------------------------------------------
# =============================================================================
# Waveform setup for testbench/tb_top.sv
# =============================================================================
# No instance inside the IP is named here. Radiant IPGEN renames the wrapper
# instance and every module in the generated netlist (<ip>_ipgen_<module>), so
# a fixed path breaks whenever the IP instance is renamed. Signal names come
# from the RTL and do not move, so the IP scope is located once by searching
# for a signal that exists only there, and every other path is derived from it.
#
# NO SCOPE IS HARDCODED, not even the testbench. Each one is located by a
# signal that exists only there, so this file survives a renamed testbench, a
# renamed IP instance, and the IPGEN wrapper alike.
onerror {resume}
quietly WaveActivateNextPane {} 0

# ---- Locate the design, and say why when it cannot be located ---------------
# Three different problems all show up as "no match" on every pattern below, so
# they are separated here rather than left to be guessed at:
#
#   1. NO SIGNAL VISIBILITY. The design was optimised without +acc, so nothing
#      is findable -- not even a plain testbench signal like ref_clk_i. This is
#      by far the most common cause, and it is fixed at ELABORATION, not here:
#          vopt <top> -o design_opt +acc          (see sim/qsim.do)
#          vsim -voptargs=+acc <top>
#      In the Radiant Simulation Wizard it is the debug/visibility option.
#   2. WRONG TOP. Something other than the testbench was elaborated -- eval_top
#      on its own, for instance -- so there is no scope holding ref_clk_i.
#   3. NOTHING LOADED. No design at all.
#
# Only case 1 can be mistaken for a broken wave file, hence the explicit probe.

# find instances annotates every result as "path (designunit)", while find
# signals returns a bare path. Strip the annotation so either can be used as a
# path -- without this, a root reported as "/tb_top (tb_top)" is pasted
# straight into the search patterns and nothing ever matches.
proc cleanpath {s} {
    set s [string trim $s]
    if {[regexp {^(\S+)\s+\(.*\)$} $s -> p]} { return $p }
    return $s
}

# What the simulator actually has at the root, used only in failure messages.
# A SystemVerilog PACKAGE is a root scope too -- tb_top.sv declares
# hb_probe_pkg -- so "a root scope exists" is not the same as "the testbench
# elaborated", and the difference is invisible unless it is printed.
proc rootscopes {} {
    set out {}
    foreach r [find instances /*] {
        set p [cleanpath $r]
        if {[lsearch -exact $out $p] < 0} { lappend out $p }
    }
    return $out
}

# Locate a scope by a signal that exists only inside it. Shallowest match wins,
# which is a safeguard for any name that also appears on a submodule port.
proc findscope {what sig pats} {
    foreach p $pats {
        set hits [find signals $p/$sig]
        if {[llength $hits] > 0} {
            set s [file dirname [cleanpath [lindex $hits 0]]]
            echo "wave.do: $what found at $s"
            return $s
        }
    }
    return ""
}

# Every scope that holds a given signal, de-duplicated. findscope above stops
# at the first hit because it is looking for one unique scope; the tap engines
# and delay cells come one per lane and one per line, so they all matter.
proc findscopes {sig pats} {
    set out {}
    foreach p $pats {
        foreach h [find signals $p/$sig] {
            set s [file dirname [cleanpath $h]]
            if {[lsearch -exact $out $s] < 0} { lappend out $s }
        }
    }
    return [lsort $out]
}

# ---- Visibility probe -------------------------------------------------------
# If not one signal is findable anywhere below the root, nothing below can work.
if {[llength [find signals /*/*]] == 0} {
    echo "wave.do: no signals are visible anywhere in the design."
    echo "wave.do: either nothing is loaded, or it was elaborated WITHOUT"
    echo "wave.do: signal visibility. Re-elaborate with +acc:"
    echo "wave.do:     vopt <top> -o design_opt +acc     (see sim/qsim.do)"
    echo "wave.do:     vsim -voptargs=+acc <top>"
    echo "wave.do: in the Radiant Simulation Wizard, enable debug/visibility."
    echo "wave.do: scopes at the root: [rootscopes]"
    return
}

# ---- Locate each scope by a signal unique to it ------------------------------
# tb  : ref_clk_i,         the testbench's own clock source
# top : hyperbus_clk,      which eval_top drives into the IP
# ip  : tap_current_lane,  declared in hyperram_mc and nowhere below it (the
#                          lanes call the same signal tap_current)
#
# Patterns are searched from the ROOT, never from a hardcoded name, so a
# renamed testbench, a renamed IP instance and the IPGEN wrapper all work:
#   <top>/                         IP instantiated directly in eval_top
#   <top>/u_hyperram_mc/           a dut_inst.v that instantiates hyperram_mc
#   <top>/u_mem/hyperram_mc_inst/  IPGEN wrapper, IP instance named "mem"
# ref_clk_i is tb_top's own clock source and exists nowhere else. No tb_top
# means this file has nothing to show, so stop immediately rather than hunt for
# the scopes below -- see the note on anchoring that follows.
set tb [findscope "testbench" ref_clk_i {/* /*/*}]
if {$tb eq ""} {
    echo "wave.do: tb_top is not in this design (no scope holds ref_clk_i)."
    echo "wave.do: scopes at the root: [rootscopes]"
    echo "wave.do:"
    echo "wave.do: THE SIMULATION TOP IS WRONG. Re-elaborate with:"
    echo "wave.do:     vsim -voptargs=+acc work.tb_top"
    echo "wave.do:"
    echo "wave.do: Note tb_top.sv also declares hb_probe_pkg, and hb_ctrl_probe"
    echo "wave.do: when HB_CTRL_TYPE is set. Neither is a testbench; if one of"
    echo "wave.do: those is the root, a tool picked the top automatically and"
    echo "wave.do: chose wrong -- hb_ctrl_probe even sorts before tb_top."
    return
}

# EVERYTHING BELOW IS ANCHORED UNDER $tb, with no global fallback, and that is
# deliberate. Signal names are not unique across testbenches: tb_tests declares
# its own hyperbus_clk, so a search that could reach the root would happily
# report "eval_top found at /tb_tests" and then build every path from the wrong
# scope. Anchoring makes a wrong match impossible rather than merely unlikely.
#
# clk_sys is the signature rather than hyperbus_clk for the same reason: it
# belongs to eval_top alone.
set top [findscope "eval_top" clk_sys [list $tb/u_dut $tb/* $tb]]
if {$top eq ""} {
    echo "wave.do: eval_top not found under $tb -- eval-design groups will be empty."
    set top "$tb/eval_top_not_found"
}

set ip [findscope "IP" tap_current_lane [list $top $top/* $top/*/* $top/*/*/*]]
if {$ip eq ""} {
    echo "wave.do: hyperram_mc not found under $top -- IP groups will be empty."
    set ip "$top/hyperram_mc_not_found"
}

# controller and the lane instances keep their RTL instance names
# through IPGEN, so only the scope above them had to be discovered.
set ctrl $ip/controller

# ---- Add helper --------------------------------------------------------------
# Expands wildcards, warns instead of aborting when a pattern matches nothing,
# so one file serves x8, x16, the raw RTL build and the IPGEN wrapper build.
# Pass "-" as the radix to leave it at the default.
proc wv {group radix args} {
    foreach pat $args {
        set hits [find signals $pat]
        if {[llength $hits] == 0} {
            echo "wave.do: no match for $pat"
            continue
        }
        foreach obj [lsort $hits] {
            if {$radix eq "-"} {
                add wave -group $group $obj
            } else {
                add wave -group $group -radix $radix $obj
            }
        }
    }
}

# ---- Groups ------------------------------------------------------------------
# Both HyperBus phases are generated in eval_top, not inside the IP, so they
# are watched at the eval-design level. The IP has no clk0 / clk270 nets of
# its own any more: hyperbus_clk_i and hyperbus_clk270_i go straight to the PHY.
wv {01 Clocks and Reset} - \
    $tb/ref_clk_i $tb/rst_n_i \
    $top/clk_sys $top/hyperbus_clk $top/hyperbus_clk270 \
    $top/pll_lock $top/rst_n_sync \
    $ip/ddr_rst

wv {02 Test Control and Result} - \
    $tb/tg_start_i $top/tg_done_w $top/tg_pass_w $top/tg_error_w
wv {02 Test Control and Result} unsigned \
    $tb/tg_mode_i $tb/tg_burst_len_i \
    $top/u_traffic_gen/state $top/u_traffic_gen/burst_cnt \
    $top/u_traffic_gen/beat_cnt
wv {02 Test Control and Result} hexadecimal \
    $tb/tg_base_addr_i \
    $top/tg_err_addr_w $top/tg_err_expect_w $top/tg_err_actual_w

wv {03 HyperBus} - \
    $tb/hyperbus_resetn_o $tb/hyperbus_csn_o \
    $tb/hyperbus_clk_o $tb/hyperbus_clkn_o $tb/hyperbus_rwds_io
wv {03 HyperBus} hexadecimal $tb/hyperbus_dq_io

wv {04 AXI4 Write Address} - $top/s_axi_awvalid $top/s_axi_awready
wv {04 AXI4 Write Address} hexadecimal $top/s_axi_awid $top/s_axi_awaddr
wv {04 AXI4 Write Address} unsigned $top/s_axi_awlen $top/s_axi_awsize
wv {04 AXI4 Write Address} binary $top/s_axi_awburst

wv {05 AXI4 Write Data Response} - \
    $top/s_axi_wvalid $top/s_axi_wready $top/s_axi_wlast \
    $top/s_axi_bvalid $top/s_axi_bready
wv {05 AXI4 Write Data Response} hexadecimal \
    $top/s_axi_wdata $top/s_axi_wstrb $top/s_axi_bid
wv {05 AXI4 Write Data Response} binary $top/s_axi_bresp

wv {06 AXI4 Read Address} - $top/s_axi_arvalid $top/s_axi_arready
wv {06 AXI4 Read Address} hexadecimal $top/s_axi_arid $top/s_axi_araddr
wv {06 AXI4 Read Address} unsigned $top/s_axi_arlen $top/s_axi_arsize
wv {06 AXI4 Read Address} binary $top/s_axi_arburst

wv {07 AXI4 Read Data} - $top/s_axi_rvalid $top/s_axi_rready $top/s_axi_rlast
wv {07 AXI4 Read Data} hexadecimal $top/s_axi_rid $top/s_axi_rdata
wv {07 AXI4 Read Data} binary $top/s_axi_rresp

wv {08 AXI-Lite Write} - \
    $top/s_axil_awvalid $top/s_axil_awready \
    $top/s_axil_wvalid $top/s_axil_wready \
    $top/s_axil_bvalid $top/s_axil_bready
wv {08 AXI-Lite Write} hexadecimal \
    $top/s_axil_awaddr $top/s_axil_wdata $top/s_axil_wstrb
wv {08 AXI-Lite Write} binary $top/s_axil_bresp

wv {09 AXI-Lite Read} - \
    $top/s_axil_arvalid $top/s_axil_arready \
    $top/s_axil_rvalid $top/s_axil_rready
wv {09 AXI-Lite Read} hexadecimal $top/s_axil_araddr $top/s_axil_rdata
wv {09 AXI-Lite Read} binary $top/s_axil_rresp

wv {10 Tap Training Command} - $ip/ttap_go $ip/tap_go_c
wv {10 Tap Training Command} unsigned $ip/ttap_target $ip/tap_target_c
wv {10 Tap Training Command} hexadecimal $ip/ttap_bit_sel $ip/tap_bit_sel_c

wv {11 Tap Training Status} - \
    $ip/tstat_busy $ip/tstat_done $ip/tstat_at_limit $ip/tstat_cflag \
    $ip/tap_busy_lane $ip/tap_done_lane $ip/tap_limit_lane $ip/tap_cflag_lane
wv {11 Tap Training Status} unsigned $ip/tstat_tap_current $ip/tap_current_lane

# ---- Per-lane tap engine and the delay cells themselves ----------------------
# WHY THIS EXISTS. tap_current_lane in group 11 is ONE tap per LANE. It cannot
# show which DQ line moved, because the IP does not track that -- a line's
# position lives in its delay cell and nowhere else. move, load_n and direction
# below are per line, bit n being DQ n and bit 8 being RWDS, so this is the only
# place a per-DQ move is visible on a waveform.
#
# The scopes sit several generate levels down and the depth differs by geometry:
#   x8 : <ip>/gen_dq_8/channel[n]/phy/...
#   x16: <ip>/gen_dq_16/phy_lo|phy_hi/...
# so they are SEARCHED FOR rather than spelled out, the same as every other
# scope in this file. grp and a, being internal to hb_tap_ctl and hb_idelay,
# are signatures that appear nowhere else.
set tapscopes [findscopes grp [list $ip/*/*/g_tap/u_tap $ip/*/*/*/g_tap/u_tap]]
set dlyscopes [findscopes a   [list $ip/*/*/slice*/u_d  $ip/*/*/*/slice*/u_d]]

if {[llength $tapscopes] == 0} {
    echo "wave.do: no tap engine found under $ip -- is RD_TRAINING_EN 0?"
} else {
    echo "wave.do: tap engines: [llength $tapscopes], delay cells: [llength $dlyscopes]"
}

foreach sc $tapscopes {
    wv {11a Tap Engine per Lane} - $sc/go $sc/busy $sc/done $sc/at_limit
    wv {11a Tap Engine per Lane} unsigned $sc/tap_target $sc/current
    # grp is the group of lines the engine is driving this pass; move, load_n
    # and direction are what actually reaches the cells.
    wv {11a Tap Engine per Lane} binary $sc/bit_sel $sc/grp \
        $sc/move $sc/load_n $sc/direction
}

# One entry per delay cell: 9 per lane, DQ0..7 then RWDS.
#
# These are hb_idelay's PORTS, not the DELAYA/DELAYD pins one level below them.
# That is deliberate. The ports are wired straight to the primitive -- .MOVE
# (move), .DIRECTION(direction), .CFLAG(cflag) -- so they carry identical
# values, and unlike the primitive's pins they are RTL and always visible. The
# library cell's own pins resolve to nothing in this flow; adding them produced
# 90 "no match" lines on x16 and showed nothing the ports do not.
foreach sc $dlyscopes {
    wv {11b Delay Cells} - $sc/move $sc/load_n $sc/direction $sc/cflag
}

# There is no CK phase-training group. TCKPH stepped the phase of the PLL that
# used to sit inside the IP; with clock generation external there is no PLL here
# to rotate, so the register and its signal path were removed. Adjust the 270 deg
# phase at the source PLL instead.

wv {12 RWDS Observation Drift} - \
    $ip/latency_gate $ip/beat0_lane $ip/tobs_drift $ip/tobs_drift_clr \
    $top/intr_o
wv {12 RWDS Observation Drift} hexadecimal $ip/tobs_pattern
wv {12 RWDS Observation Drift} unsigned $ip/tobs_err_cnt

wv {13 Controller Internals} - \
    $ctrl/core_busy $ctrl/csn_raw $ctrl/clk_en \
    $ctrl/dq_out_en $ctrl/rwds_out_en $ctrl/start_latency
wv {13 Controller Internals} hexadecimal \
    $ctrl/ctrl_state $ctrl/data_state \
    $ctrl/dq_rawdata_o $ctrl/dq_rawdata_i
wv {13 Controller Internals} binary $ctrl/rwds_o $ctrl/rwds_i

# Latency decode and read-window placement, the subjects of the latency sweep.
wv {14 Latency and Read Window} unsigned \
    $ctrl/latency $ctrl/latency_count $ctrl/rd_win_start

wv {15 Device ID and Debug} - \
    $top/hw_dbg_id_valid_o $top/hw_dbg_err_valid
wv {15 Device ID and Debug} hexadecimal \
    $top/hw_dbg_id0_o $top/hw_dbg_id1_o \
    $top/hw_dbg_err_addr $top/hw_dbg_err_expect $top/hw_dbg_err_actual

TreeUpdate [SetDefaultTree]
configure wave -namecolwidth 280
configure wave -valuecolwidth 110
configure wave -timelineunits ns
WaveRestoreZoom {0 ps} {200 us}
