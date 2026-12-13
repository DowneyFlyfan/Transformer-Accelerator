# Run in a new project cache directory with TRI_GENUS_PRIOR_DIR pointing at the
# previous retained-compute synthesis outputs. Reuse its exact flow and inputs
# to verify the optimized checkpoint before applying one additional pass.
set prior [file normalize $::env(TRI_GENUS_PRIOR_DIR)]
set tri_oracle_load_genus_procs 1
source [file join $prior .. .. syn tri_oracle_synthesize_retained_compute.tcl]

proc executable_constraints {file} {
    # Genus writes a creation timestamp in a comment. Compare all executable
    # lines in their original order, including every port-specific constraint.
    set commands {}
    foreach line [split [file_text $file] "\n"] {
        if {![string match "#*" $line] && [string trim $line] ne ""} {lappend commands $line}
    }
    return $commands
}

proc verify_same_constraints {previous current} {
    set reference [executable_constraints $previous]
    if {![llength $reference] || [executable_constraints $current] ne $reference} {
        error "Exported timing constraints differ: $current versus $previous"
    }
}

proc refine_retained_timing {} {
    global prior out cgroup
    if {[file normalize $out] eq $prior} {error "A separate output directory is required"}
    if {[exec nproc] != 80} {error "Expected 80 logical processors"}
    if {![regexp -line {^0::(.*)$} [file_text /proc/self/cgroup] -> group]} {
        error "Cannot identify the container control group"
    }
    set cgroup [file join /sys/fs/cgroup [string trimleft $group /]]
    set report [open resources.tsv {WRONLY CREAT EXCL}]
    puts $report "stage\trequested_processors\tstart_s\tend_s\tstart_cpu_us\tend_cpu_us\twall_s\taverage_busy_processors\tmemory_start\tmemory_end\ttcl_status"
    close $report

    set_db fail_on_error_mesg true
    set libraries [read_sources]
    synthesis_policy optimized before_read
    measured restore {
        restore_checkpoint [file join $prior optimized.db] optimized $libraries
        synthesis_policy optimized after_read
        verify_clock
        verify_same_constraints [file join $prior mapped.sdc] restored.sdc
        require_resolved before_check.rpt
        record_candidate before_hierarchy.rpt
        verify_stage_feedback before
    }
    measured refine {
        set_db syn_opt_effort extreme
        if {[get_db / .syn_opt_effort] ne "extreme"} {error "Unexpected optimization effort"}
        verify_workers $libraries
        syn_opt
        write_db refined.db
        if {![file isfile refined.db] || ![file size refined.db]} {error "Missing refined checkpoint"}
    }
    measured reports {
        verify_stage_feedback refined
        require_resolved mapped_check.rpt
        record_candidate mapped_hierarchy.rpt
        tri_oracle_check_cluster_topology refined_clusters.rpt
        report_area > area.rpt
        report_timing -max_paths 10 > timing.rpt
        check_timing_intent -verbose > timing_intent.rpt
        write_hdl > mapped.v
        write_sdc > mapped.sdc
        verify_same_constraints [file join $prior mapped.sdc] mapped.sdc
        set_db / .enable_ui_precision true
        set_db / .ui_precision_timing 8
        report_timing -max_paths 10 > timing_precise.rpt
    }
    puts "TRI_RETAINED_REFINEMENT_COMPLETE"
}

if {[catch {refine_retained_timing} message options]} {
    puts stderr [dict get $options -errorinfo]
    exit 1
}
exit 0
