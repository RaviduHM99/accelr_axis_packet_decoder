# =============================================================================
# Vivado RTL Linting & Behavioral Simulation Script
# =============================================================================
# Usage (from anywhere):
#   vivado -mode batch -source tcl/lint_sim.tcl -tclargs <mode> [options]
#   vivado -mode gui   -source tcl/lint_sim.tcl -tclargs gui [options]
#
# Modes:
#   all     - Run RTL lint followed by behavioral simulation (default)
#   lint    - Run Vivado RTL lint only
#   sim     - Run behavioral simulation only (batch)
#   gui     - Run RTL lint and launch behavioral simulation in Vivado GUI
#   gui_sim - Launch behavioral simulation only in Vivado GUI (no lint)
#
# Optional key=value arguments:
#   PART=<vivado_part>   e.g. PART=xc7a100tcsg324-1
#   LATENCY=<cycles>     e.g. LATENCY=6
#   FIFO_DEPTH=<depth>   e.g. FIFO_DEPTH=512
#   RAND_PKTS=<count>    e.g. RAND_PKTS=400
#   SEED=<int>           e.g. SEED=539365929
#   NO_CLEAN=<0|1>       1 = keep existing work/ (used by run.sh after pre-clean)
# =============================================================================

# -----------------------------------------------------------------------------
# 1. Resolve repository root & parse arguments
# -----------------------------------------------------------------------------
set script_dir [file dirname [file normalize [info script]]]
set repo_root  [file normalize [file join $script_dir ..]]
set work_dir   [file join $repo_root work]
set proj_name  "accelr_axis_packet_decoder"
set top_rtl    "accelr_axis_packet_decoder"
set top_tb     "tb_accelr_axis_packet_decoder"

set mode       "all"
set part_arg   ""
set latency    ""
set fifo_depth ""
set rand_pkts  ""
set seed       ""
set no_clean   0

foreach arg $argv {
    if {$arg in {all lint sim gui gui_sim}} {
        set mode $arg
    } elseif {[regexp {^PART=(.+)$} $arg -> val]} {
        set part_arg $val
    } elseif {[regexp {^LATENCY=([0-9]+)$} $arg -> val]} {
        set latency $val
    } elseif {[regexp {^FIFO_DEPTH=([0-9]+)$} $arg -> val]} {
        set fifo_depth $val
    } elseif {[regexp {^RAND_PKTS=([0-9]+)$} $arg -> val]} {
        set rand_pkts $val
    } elseif {[regexp {^SEED=(.+)$} $arg -> val]} {
        set seed $val
    } elseif {[regexp {^NO_CLEAN=([01])$} $arg -> val]} {
        set no_clean $val
    } else {
        puts "ERROR: Unknown argument '$arg'"
        exit 1
    }
}

set is_gui [expr {$mode eq "gui" || $mode eq "gui_sim"}]

puts "============================================================"
puts "accelr_axis_packet_decoder | mode=$mode | root=$repo_root"
puts "============================================================"

# -----------------------------------------------------------------------------
# 2. Pick a valid FPGA part installed in the user's Vivado
# -----------------------------------------------------------------------------
if {$part_arg ne ""} {
    set part $part_arg
} else {
    set preferred_part "xc7a100tcsg324-1"
    if {[llength [get_parts -quiet $preferred_part]] > 0} {
        set part $preferred_part
    } else {
        set part [lindex [get_parts] 0]
    }
}
puts "Using part: $part"

# -----------------------------------------------------------------------------
# 3. Validate sources, clean work/, create project, and add RTL + TB sources
# -----------------------------------------------------------------------------
set rtl_files [list \
    [file join $repo_root rtl axis_fifo_wrapper.sv] \
    [file join $repo_root rtl accelr_axis_packet_decoder.sv] \
]
set tb_files [list \
    [file join $repo_root tb tb_accelr_axis_packet_decoder.sv] \
]
set wcfg_file [file join $repo_root tb tb_accelr_axis_packet_decoder_behav.wcfg]

foreach f [concat $rtl_files $tb_files] {
    if {![file exists $f]} {
        puts "ERROR: Missing source file: $f"
        if {$is_gui} {
            return
        }
        exit 1
    }
}

if {!$no_clean && [file exists $work_dir]} {
    puts "Removing existing work directory: $work_dir"
    catch {close_sim -quiet}
    close_project -quiet
    if {[catch {file delete -force -- $work_dir} err]} {
        puts "ERROR: Could not delete '$work_dir':\n$err"
        puts "Close any Vivado window or process using files in '$work_dir' and retry."
        if {$is_gui} {
            return
        }
        exit 1
    }
}

file mkdir $work_dir
create_project -force $proj_name $work_dir -part $part

# Enable Xilinx Parameterized Macros (required for xpm_fifo_sync)
set_property XPM_LIBRARIES {XPM_CDC XPM_MEMORY XPM_FIFO} [current_project]

add_files -fileset sources_1 $rtl_files
add_files -fileset sim_1     $tb_files
if {[file exists $wcfg_file]} {
    add_files -fileset sim_1 $wcfg_file
}

set_property top $top_rtl [get_filesets sources_1]
set_property top $top_tb  [get_filesets sim_1]
update_compile_order -fileset sources_1
update_compile_order -fileset sim_1

# -----------------------------------------------------------------------------
# 4. Run RTL Linting (if mode is lint, all, or gui)
#    Note: synth_design -lint and -rtl are mutually exclusive in Vivado.
# -----------------------------------------------------------------------------
if {$mode eq "lint" || $mode eq "all" || $mode eq "gui"} {
    puts "\n--- Running Vivado RTL Lint ($top_rtl) ---"
    set lint_rpt [file join $work_dir lint_report.rpt]
    if {[catch {
        synth_design -lint -top $top_rtl -part $part -file $lint_rpt
    } err]} {
        puts "ERROR: RTL lint failed:\n$err"
        if {$is_gui} {
            return
        }
        close_project
        exit 1
    }

    if {[file exists $lint_rpt]} {
        set fp [open $lint_rpt r]
        set lint_text [read $fp]
        close $fp
        if {[string trim $lint_text] ne ""} {
            puts $lint_text
        }
    }

    if {!$is_gui} {
        catch {close_design}
    }
    puts "PASS: RTL lint completed. Report: $lint_rpt"
}

# -----------------------------------------------------------------------------
# 5. Run Behavioral Simulation (if mode is sim, all, gui, or gui_sim)
# -----------------------------------------------------------------------------
if {$mode eq "sim" || $mode eq "all" || $is_gui} {
    puts "\n--- Running Behavioral Simulation ($top_tb) ---"

    # Build optional xsim plusargs
    set more_opts {}
    if {$latency ne ""}    { lappend more_opts "-testplusarg" "LATENCY=$latency" }
    if {$fifo_depth ne ""} { lappend more_opts "-testplusarg" "FIFO_DEPTH=$fifo_depth" }
    if {$rand_pkts ne ""}  { lappend more_opts "-testplusarg" "RAND_PKTS=$rand_pkts" }
    if {$seed ne ""}       { lappend more_opts "-testplusarg" "SEED=$seed" }

    set_property -name {xsim.simulate.runtime} -value {1ms} -objects [get_filesets sim_1]
    if {[llength $more_opts] > 0} {
        set_property -name {xsim.simulate.xsim.more_options} -value [join $more_opts " "] -objects [get_filesets sim_1]
    }

    if {$is_gui} {
        if {[catch {launch_simulation -mode behavioral} err]} {
            puts "ERROR: Simulation launch failed:\n$err"
        }
        return
    }

    if {[catch {
        launch_simulation -mode behavioral
    } err]} {
        puts "ERROR: Simulation launch failed:\n$err"
        close_project
        exit 1
    }

    set sim_log [file join $work_dir "${proj_name}.sim" sim_1 behav xsim simulate.log]
    close_sim -quiet

    if {![file exists $sim_log]} {
        puts "ERROR: Simulation log not found at $sim_log"
        close_project
        exit 1
    }

    set fp [open $sim_log r]
    set log_text [read $fp]
    close $fp

    if {[string match "*TEST PASSED*" $log_text]} {
        puts "\nPASS: Behavioral simulation passed! Log: $sim_log"
    } else {
        puts "\nFAIL: Behavioral simulation did not report TEST PASSED. Check log: $sim_log"
        close_project
        exit 1
    }
}

close_project
puts "\nDone."
exit 0
