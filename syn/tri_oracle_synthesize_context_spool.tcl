# Standalone block characterization at the project's slow 28 nm setup corner.
set root [file normalize $::env(TRI_ORACLE_ROOT)]
set out [file normalize $::env(TRI_ORACLE_CONTEXT_OUT)]
set top tri_oracle_context_spool
set_db max_cpus [expr {max(1, [exec nproc] - 2)}]
set_db fail_on_error_mesg true
# A fresh run saves each completed stage. A resumed run writes only
# the checkpoints and reports remaining after its saved stage.
set stage fresh
if {[info exists ::env(TRI_ORACLE_CONTEXT_CHECKPOINT)]} {
    set checkpoint [file normalize $::env(TRI_ORACLE_CONTEXT_CHECKPOINT)]
    set stage [file rootname [file tail $checkpoint]]
    if {$stage ni {elaborated generic mapped optimized}} {
        error "Unrecognized context spool checkpoint: $checkpoint"
    }
}
set outputs {mapped_check.rpt timing_intent.rpt area.rpt timing.rpt netlist.v constraints.sdc}
if {$stage eq "fresh"} {lappend outputs elaboration.rpt elaborated.db}
if {$stage in {fresh elaborated}} {lappend outputs generic.db}
if {$stage in {fresh elaborated generic}} {lappend outputs mapped.db}
if {$stage ne "optimized"} {lappend outputs optimized.db}
file mkdir $out
foreach output $outputs {
    set target [file join $out $output]
    if {![catch {file lstat $target details}]} {
        puts stderr "Refusing to overwrite context spool output: $target"
        exit 1
    }
}
if {$stage ne "fresh"} {
    read_db $checkpoint
    if {[llength [get_db designs $top]] != 1} {
        error "Checkpoint does not contain $top"
    }
} else {
    read_libs [file join $root .cache physical library tcbn28hpcplusbwp12t40p140ssg0p9v125c.lib]
    foreach rtl {tri_oracle_attention_projection_scale.sv tri_oracle_attention_projection_scale_quotient_first.sv attention_post/tri_oracle_context_spool.sv} {
        read_hdl -sv [file join $root verilog $rtl]
    }
    elaborate $top
    check_design -unresolved > $out/elaboration.rpt
    create_clock -name core_clock -period 1.724137931 [get_ports clk]
    set_clock_uncertainty 0.05 [get_clocks core_clock]
    set inputs [remove_from_collection [all_inputs] [get_ports {clk rst_n}]]
    set_input_transition 0.05 $inputs
    set_input_delay 0.2 -clock core_clock $inputs
    set_output_delay 0.2 -clock core_clock [all_outputs]
    set_load 0.005 [all_outputs]
    set_false_path -from [get_ports rst_n]
    write_db $out/elaborated.db
}
if {$stage in {fresh elaborated}} {
    syn_generic
    write_db $out/generic.db
}
if {$stage in {fresh elaborated generic}} {
    syn_map
    write_db $out/mapped.db
}
if {$stage ne "optimized"} {
    syn_opt
    write_db $out/optimized.db
}
check_design -unresolved > $out/mapped_check.rpt
check_timing_intent -verbose > $out/timing_intent.rpt
report_area > $out/area.rpt
report_timing -max_paths 5 > $out/timing.rpt
write_hdl > $out/netlist.v
write_sdc > $out/constraints.sdc
puts "CONTEXT_SPOOL_GENUS_DONE"
exit
