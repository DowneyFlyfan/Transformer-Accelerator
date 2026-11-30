# Run from a fresh build directory. INPUT is the source root, with the tested
# row netlist and explicit packed-port adapter from the Xcelium run.
set root $::env(TRI_FRAME_INPUT)
set top tri_oracle_retained_frame_attention
set row tri_oracle_frame_attention_row
set_db fail_on_error_mesg true
set_db max_cpus [exec nproc]
set_db auto_ungroup none
read_libs [file join $root .cache physical library tcbn28hpcplusbwp12t40p140ssg0p9v125c.lib]
read_hdl -netlist [file join $root .cache frame_row_address_timing_v1 netlist.v]
foreach source {
    tri_oracle_wac_softmax_types.sv tri_oracle_fabric_owner_types.sv
    tri_oracle_fabric_owner_mux.sv tri_oracle_attention_tile_batch413.sv
    tri_oracle_attention_head_classifier410.sv native_shared_array/13_tri_oracle_attention_head_predictor415.sv
    native_shared_array/23_tri_oracle_batched_projection356.sv tri_oracle_external_tensor390.sv
    tri_oracle_qkv429.sv tri_oracle_qkv_store430.sv tri_oracle_head_mask_commit.sv
    attention_post/tri_oracle_committed_qkv_cache_v1.sv attention_post/tri_oracle_attention_post_qkv_path_v1.sv
    attention_post/tri_oracle_qkv_tensor_cache_path.sv attention_post/tri_oracle_qkv_attention_owner.sv
    attention_post/tri_oracle_qkv_attention_fabric.sv attention_post/tri_oracle_retained_head_prediction.sv
} {
    read_hdl -sv [file join $root verilog $source]
}
read_hdl -sv [file join $root .cache owned_frame_placed_heads_v2 simulation tri_oracle_retained_frame_attention.sv]
elaborate -parameters {{PREDICT_HEADS 1}} $top
check_design -unresolved > elaboration.rpt
if {[check_design -unresolved -status]} {error "Unresolved frame controller hierarchy"}
set row_instances [get_db hinsts -if [list .module.name == $row]]
if {[llength $row_instances] != 1} {error "Expected one mapped row"}
set row_path [get_db $row_instances .name]
foreach module [concat $row tri_oracle_broker_qkv_reader [get_db [get_db modules tested_gate_*] .name]] {
    set_db [get_db modules $module] .preserve true
    set_db [get_db hinsts -if [list .module.name == $module]] .preserve true
}
proc row_cells {prefix} {
    set cells [get_db insts "${prefix}/*"]
    if {[llength $cells] != 87068} {error "Expected 87068 cells under $prefix, got [llength $cells]"}
    set names [get_db $cells .name]
    set masters [get_db $cells .base_cell.name]
    set inventory [dict create]
    foreach name $names master $masters {dict set inventory $name $master}
    return $inventory
}
set original [row_cells $row_path]
create_clock -name core_clock -period 1.724137931 [get_ports clk]
set_clock_uncertainty 0.05 [get_clocks core_clock]
set data_inputs [remove_from_collection [all_inputs] [get_ports {clk rst_n}]]
set_input_transition 0.05 $data_inputs
set_input_delay 0.2 -clock core_clock $data_inputs
set_output_delay 0.2 -clock core_clock [all_outputs]
set_load 0.005 [all_outputs]
set_false_path -from [get_ports rst_n]
write_db elaborated.db
syn_generic
write_db generic.db
syn_map
write_db mapped.db
syn_opt
write_db optimized.db
set final [row_cells $row_path]
dict for {name master} $original {
    if {![dict exists $final $name] || [dict get $final $name] ne $master} {error "Mapped row cell changed: $name"}
}
check_design -unresolved > mapped_check.rpt
if {[check_design -unresolved -status]} {error "Unresolved final hierarchy"}
report_area > area.rpt
report_timing -max_paths 10 > timing.rpt
check_timing_intent -verbose > timing_intent.rpt
write_hdl > netlist.v
write_sdc > constraints.sdc
puts "RETAINED_FRAME_MAPPING_COMPLETE preserved_row_cells=[dict size $original]"
exit
