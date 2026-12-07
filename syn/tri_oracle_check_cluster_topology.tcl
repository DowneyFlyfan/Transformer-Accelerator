# Tri-Oracle Fig. 31.6.2 has four cores in each of five clusters. Check instance
# locations before synthesis can flatten or rename the hierarchy.
proc tri_oracle_check_cluster_topology {report} {
    set clusters [lsort -unique [get_db [get_db hinsts -if {.module.name == tri_oracle_sram_compute_cluster*}] .name]]
    if {[llength $clusters] != 5} {error "Expected five compute clusters, found $clusters"}
    set families {tri_oracle_sram_memory_compute tri_oracle_pe_array tri_oracle_core_head450 tri_oracle_core_strip448}
    set counts {}
    foreach family $families {
        set locations [get_db [get_db hinsts -if [list .module.name == ${family}*]] .name]
        if {[llength $locations] != 20} {error "Expected 20 instances of $family"}
        foreach path $locations {
            if {![regexp {^(.+)/cores\[([0-3])\]/.+$} $path -> cluster core] || $cluster ni $clusters} {
                error "Instance of $family is outside the five four-core clusters: $path"
            }
            dict incr counts [list $cluster $core $family]
        }
    }
    set rows {}
    foreach cluster $clusters {
        for {set core 0} {$core < 4} {incr core} {
            foreach family $families {
                set key [list $cluster $core $family]
                if {![dict exists $counts $key] || [dict get $counts $key] != 1} {
                    error "Expected one $family in core $core of $cluster"
                }
            }
        }
        lappend rows [list cluster $cluster cores 4 arrays 4 head_predictors 4 strip_predictors 4]
    }
    set stream [open $report w]
    puts $stream [join $rows "\n"]
    close $stream
}
