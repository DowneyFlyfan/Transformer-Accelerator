# Reuse an exported child netlist and checkpoint each new size-service stage.
set root $::env(TRI_ORACLE_ROOT)
set out $::env(TRI_ORACLE_SIZE_OUTPUT)
set top tri_oracle_retained_row_sizes
set child tri_oracle_retained_position_map
set sources [list tri_oracle_retained_row_sizes]
if {[info exists ::env(TRI_ORACLE_MAPPED_SIZE_SERVICE)]} {
    set top tri_oracle_frame_token_sizes
    set child tri_oracle_retained_row_sizes
    set sources [list tri_oracle_merge_map_dispatch tri_oracle_frame_token_sizes]
}
set_db fail_on_error_mesg true
set_db max_cpus [exec nproc]
set_db auto_ungroup none

proc save_child_inventory {child path} {
    set blocks [get_db hinsts -if ".module.name == $child"]
    if {[llength $blocks] != 1} {error "Expected one mapped child named $child"}
    set block [lindex $blocks 0]
    if {![get_db $block .preserve]} {error "Mapped child lost preservation"}
    set prefix "[get_db $block .name]/"
    set rows {}
    foreach cell [get_db insts] {
        set name [get_db $cell .name]
        if {[string first $prefix $name] == 0} {
            set master [get_db $cell .base_cell.name]
            if {![string match *BWP12T40P140 $master]} {error "Unexpected cell $name $master"}
            lappend rows [list [string range $name [string length $prefix] end] $master]
        }
    }
    if {![llength $rows]} {error "Empty mapped child"}
    set stream [open $path {WRONLY CREAT EXCL}]
    foreach row [lsort -ascii $rows] {puts $stream $row}
    close $stream
}

set stage fresh
if {[info exists ::env(TRI_ORACLE_SIZE_CHECKPOINT)]} {
    set db [file normalize $::env(TRI_ORACLE_SIZE_CHECKPOINT)]
    set stage [file rootname [file tail $db]]
    if {$stage ni {elaborated generic mapped optimized}} {error "Unknown checkpoint stage $stage"}
    read_db $db
    if {[llength [get_db designs $top]] != 1} {error "Wrong parent checkpoint"}
} else {
    read_libs [file join $root .cache physical library tcbn28hpcplusbwp12t40p140ssg0p9v125c.lib]
    if {$child eq "tri_oracle_retained_row_sizes"} {
        read_hdl -netlist $::env(TRI_ORACLE_MAPPED_SIZE_SERVICE)
    } else {
        read_hdl -netlist $::env(TRI_ORACLE_MAPPED_POSITION)
    }
    foreach name $sources {read_hdl -sv [file join $root verilog attention_post ${name}.sv]}
    elaborate $top
    check_design -unresolved > $out/elaboration.rpt
    if {[check_design -unresolved -status]} {error "Unresolved elaborated modules"}
    set blocks [get_db hinsts -if ".module.name == $child"]
    if {[llength $blocks] != 1} {error "Missing mapped position resolver"}
    set_db $blocks .preserve true
    set_db [get_db modules $child] .preserve true
    create_clock -name core_clock -period 1.724137931 [get_ports clk]
    set_clock_uncertainty 0.05 [get_clocks core_clock]
    set data [remove_from_collection [all_inputs] [get_ports {clk rst_n}]]
    set_input_transition 0.05 $data
    set_input_delay 0.2 -clock core_clock $data
    set_output_delay 0.2 -clock core_clock [all_outputs]
    set_load 0.005 [all_outputs]
    set_false_path -from [get_ports rst_n]
    write_db $out/elaborated.db
}
save_child_inventory $child $out/child_before.tsv
if {$stage in {fresh elaborated}} {syn_generic; write_db $out/generic.db}
if {$stage in {fresh elaborated generic}} {syn_map; write_db $out/mapped.db}
if {$stage ne "optimized"} {syn_opt; write_db $out/optimized.db}
save_child_inventory $child $out/child_after.tsv
check_design -unresolved > $out/check.rpt
if {[check_design -unresolved -status]} {error "Unresolved final modules"}
report_area > $out/area.rpt
report_timing -max_paths 10 > $out/timing.rpt
write_sdc > $out/constraints.sdc
write_hdl > $out/netlist.v
puts [exec python3 -B [file join $root syn check_tri_oracle_retained_size_ports.py] $out/netlist.v]
puts "RETAINED_ROW_SIZES_MAPPED"
exit
