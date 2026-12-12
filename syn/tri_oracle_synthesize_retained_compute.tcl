# From a new output directory under the project's .cache, in the 80-processor
# pxie1 Cadence container, run python3 <project>/syn/run_genus_supervised.py --
# genus -batch -no_gui -files <project>/syn/tri_oracle_synthesize_retained_compute.tcl >console.log 2>&1.
# To continue a verified run, export TRI_GENUS_CHECKPOINT=/path/to/<stage>.db.
# Outputs stay in this directory. The existing project job launcher owns the
# experiment registration, host resource checks, completion and cleanup.
set script_dir [file dirname [file normalize [info script]]]
source [file join $script_dir tri_oracle_check_cluster_topology.tcl]
set root [file dirname $script_dir]
set manifest [file join $script_dir tri_oracle_retained_compute_inputs.sha256]
set out [pwd]
set top tri_oracle_retained_compute_top

proc file_text {path} {
    set stream [open $path r]
    set contents [read $stream]
    close $stream
    return $contents
}

proc digest {path} {
    return [lindex [exec sha256sum -- $path] 0]
}

# A signature binds each checkpoint to all preceding transformation inputs.
# Report formatting and downstream transformation changes permit earlier reuse.
proc signature {stage} {
    global manifest top logic_stages
    set ingredients [list [digest $manifest] $top [info body read_sources] [info body elaborate_candidate]]
    if {$stage ne "elaborated"} {
        lappend ingredients [info body synthesis_policy]
        foreach {name command} $logic_stages {
            lappend ingredients $command [stage_policy $name]
            if {$name eq $stage} {break}
        }
    }
    return [lindex [exec sha256sum << $ingredients] 0]
}

proc read_sources {} {
    global root manifest out
    cd $root
    exec sha256sum --check --status $manifest
    set sources {}
    set libraries {}
    foreach line [split [string trimright [file_text $manifest]] "\n"] {
        if {![regexp {^[0-9a-f]{64}  (.+)$} $line -> path]} {
            error "Malformed input checksum: $line"
        }
        switch -glob -- $path {
            verilog/*.sv {lappend sources $path}
            .cache/physical/*.lib {lappend libraries [file join $root $path]}
            default {error "Unexpected input: $path"}
        }
    }
    if {[llength $sources] != 108 || [llength $libraries] != 7} {
        error "Expected 108 ordered sources and seven libraries"
    }
    set bundle [open [file join $out sources.sv] {WRONLY CREAT EXCL}]
    puts $bundle {`define TRI_ORACLE_SRAM_CLUSTER_BIND_PUBLIC}
    puts $bundle {`define QUANTIZED_PROJECTION}
    foreach path $sources {puts $bundle [format {`include "%s"} $path]}
    close $bundle
    cd $out
    return $libraries
}

proc elaborate_candidate {libraries} {
    global root top out
    set_db max_cpus 80
    set_db auto_ungroup none
    read_libs $libraries
    cd $root
    read_hdl -sv [file join $out sources.sv]
    cd $out
    elaborate $top
    create_clock -name core_clock -period 1.724137931 [get_ports clk]
    set_clock_uncertainty 0.05 [get_clocks core_clock]
    set data_inputs [remove_from_collection [all_inputs] [get_ports {clk rst_n}]]
    set_input_transition 0.05 $data_inputs
    set_input_delay 0.2 -clock core_clock $data_inputs
    set_output_delay 0.2 -clock core_clock [all_outputs]
    set_load 0.005 [all_outputs]
    set_false_path -from [get_ports rst_n]
}

# Keep the 80 local workers available to native operations in all stages. Avoid
# partition assembly, which failed on the integrated clock pin during syn_generic.
proc stage_policy {stage} {
    if {$stage ni {generic mapped optimized}} {error "Unknown synthesis stage: $stage"}
    return [list partition_based_synthesis false auto_partition false pbs_mim_flow false \
        auto_super_thread false super_thread_servers localhost max_cpus_per_server 80 auto_ungroup none]
}

proc synthesis_policy {stage phase} {
    set policy [open resource_policy.rpt a]
    foreach {attribute expected} [stage_policy $stage] {
        set_db $attribute $expected
        set actual [get_db / .$attribute]
        puts $policy [list $phase $attribute $actual]
        if {$actual ne $expected} {
            close $policy
            error "Unexpected restored resource policy $attribute=$actual (expected $expected)"
        }
    }
    close $policy
}

proc verify_workers {libraries} {
    # Spawned workers resolve the Liberty names stored in the checkpoint
    # from the working directory where synthesis runs.
    file mkdir lib
    foreach library $libraries {
        set local [file join lib [file tail $library]]
        if {![file exists $local]} {file link -symbolic $local $library}
        if {[digest $local] ne [digest $library]} {error "Worker library differs: $local"}
    }
    redirect -msg -stderr -tee worker_test.rpt {test_super_thread_servers}
    set report [file_text worker_test.rpt]
    if {![regexp -line {^\s*:\s*80 out of 80 super thread servers are launched\.} $report]
        || ![regexp {\[ST-124\]} $report]
        || [regexp -nocase {\[(ST-113|LBR-68|FILE-100|TUI-24)\]|broken pipe} $report]} {
        error "Genus worker startup failed; see worker_test.rpt"
    }
}

proc verify_stage_feedback {stage} {
    global top
    redirect -msg -stderr -tee ${stage}_path.rpt {report_timing -max_paths 1}
    redirect -msg -stderr -tee ${stage}_intent.rpt {check_timing_intent -verbose}
    set timing [file_text ${stage}_path.rpt]
    set intent [file_text ${stage}_intent.rpt]
    if {![regexp -line {^\s*Startpoint:\s*\S+} $timing]
        || ![regexp -line {^\s*Endpoint:\s*\S+} $timing]
        || ![regexp -line {^\s*Module:\s*(\S+)\s*$} $intent -> design] || $design ne $top
        || ![regexp -line {^\s*Loop-breaking cells for combinational feedback\s+0\s*$} $intent]
        || [regexp {\[TIM-20\]} $timing] || [llength [get_db insts -if {.name == *cdn_loop_breaker*}]]} {
        error "Unqualified $stage timing graph; see ${stage}_path.rpt and ${stage}_intent.rpt"
    }
}

proc qualified_elaboration {checkpoint} {
    global manifest out
    # Independent elaboration writes this input-by-input provenance before
    # running direct and cold-reload timing checks in separate processes.
    exec python3 -c {
import hashlib, json, sys
from pathlib import Path
db, manifest, bundle = map(Path, sys.argv[1:])
run = db.parent.parent
receipt = json.loads((run / 'terminal.json').read_bytes())
def digest(path):
    with path.open('rb') as stream:
        h = hashlib.sha256()
        for block in iter(lambda: stream.read(2**20), b''):
            h.update(block)
        return h.hexdigest()
def require(value, message):
    if not value:
        raise ValueError(message)
require(not receipt['errors'] and receipt['controller_feedback']['passed'] is True, 'Unqualified controller')
checkpoint_digest = digest(db)
require(checkpoint_digest == receipt['new_db_sha256'] == receipt['artifacts']['work/candidate_elaborated.db'],
        'Elaboration checkpoint differs')
provenance = db.parent / 'candidate_provenance.rpt'
require(digest(provenance) == receipt['artifacts']['work/candidate_provenance.rpt'], 'Changed provenance')
expected = {}
libraries = []
for row in manifest.read_text().splitlines():
    sha, name = row.split('  ', 1)
    if name.startswith('.cache/physical/'):
        name = 'lib/' + Path(name).name
        libraries.append(name)
    expected[name] = sha
expected['sources.sv'] = digest(bundle)
library_script = run / 'candidate' / 'libraries.tcl'
expected['libraries.tcl'] = digest(library_script)
require(library_script.read_text().split() == ['set','target_libs','[list'] +
        ['{' + name + '}' + (']' if i == 6 else '') for i,name in enumerate(libraries)],
        'Library set or read order differs')
lines = provenance.read_text().splitlines()
wanted = ['input ' + name + ' ' + sha for name,sha in expected.items()]
wanted.append('checkpoint candidate_elaborated.db ' + checkpoint_digest)
require(len(expected) == 117 and sorted(lines) == sorted(wanted), 'Elaborated inputs differ from current inputs')
    } $checkpoint $manifest [file join $out sources.sv]
}

proc require_resolved {report} {
    check_design -unresolved > $report
    if {[check_design -unresolved -status]} {
        error "Unresolved instances; see $report"
    }
}

proc record_candidate {report} {
    set required_blocks {
        tri_oracle_retained_ff_handoff_v1
        tri_oracle_retained_POST_FF_frame_v4
        tri_oracle_compute_fabric
        tri_oracle_shared_metadata_store
    }
    set masters [get_db [get_db hinsts] .module.name]
    set stream [open $report w]
    foreach block $required_blocks {
        set found [lsearch -all -inline -glob $masters "${block}*"]
        if {![llength $found]} {
            close $stream
            error "Missing integrated hardware: $block"
        }
        puts $stream [list hierarchy $block [lsort -unique $found]]
    }
    foreach {block expected} {
        tri_oracle_sram_compute_cluster 5
        tri_oracle_sram_memory_compute 20
        tri_oracle_pe_array 20
        tri_oracle_core_head450 20
        tri_oracle_core_strip448 20
    } {
        set count [llength [get_db hinsts -if [list .module.name == ${block}*]]]
        puts $stream [list instances $block $count]
        if {$count != $expected} {
            close $stream
            error "Expected $expected instances of $block, found $count"
        }
    }
    foreach {macro expected} {
        TS5N28HPCPSVTA32X128M2FW 360   TS5N28HPCPSVTA512X64M4F 42   TS6N28HPCPSVTA16X128M2F 200
        TS5N28HPCPSVTA24X128M2FW 16    TS5N28HPCPSVTA16X80M2FW 4    TS5N28HPCPSVTA8X80M2FW 1
    } {
        set count [llength [get_db insts -if [list .base_cell.name == $macro]]]
        puts $stream [list memory $macro $count]
        if {$count != $expected} {
            close $stream
            error "Expected $expected bound $macro instances, found $count"
        }
    }
    close $stream
}

proc verify_clock {} {
    write_sdc > restored.sdc
    # The timing constraints belong to this checkpoint. Validate their native exported form
    # before running generic synthesis, using the clock period in nanoseconds.
    set restored [open restored.sdc r]
    set sdc [read $restored]
    close $restored
    foreach pattern {
        {(?m)^create_clock -name "?core_clock"? -period ([[:digit:].]+).*\[get_ports clk\]}
        {(?m)^set_clock_uncertainty [^\n]*0\.05[[:space:]]+\[get_clocks core_clock\]}
        {(?m)^set_input_delay [^\n]*0\.2[[:space:]]+\[get_ports}
        {(?m)^set_output_delay [^\n]*0\.2[[:space:]]+\[get_ports}
        {(?m)^set_input_transition[[:space:]]+0\.05[[:space:]]+\[get_ports}
        {(?m)^set_load [^\n]*0\.005[[:space:]]+\[get_ports}
        {(?m)^set_false_path -from \[get_ports rst_n\]}
    } {
        if {![regexp $pattern $sdc]} {error "Missing restored timing constraint: $pattern"}
    }
    if {![regexp {(?m)^set_units -time ([[:digit:].]+)(ps|ns)[[:space:]]*$} $sdc match magnitude unit]
        || ![regexp {(?m)^create_clock -name "?core_clock"? -period ([[:digit:].]+)} $sdc match period]} {
        error "Cannot resolve the restored clock period and its physical time unit"
    }
    set unit_ps [expr {$unit eq "ns" ? 1000.0 * $magnitude : $magnitude}]
    set restored_ps [expr {$period * $unit_ps}]
    set expected_ps [expr {1.0e6 / 580.0}]
    if {abs($restored_ps - $expected_ps) > 0.01} {
        error "Restored clock is ${restored_ps}ps; target is ${expected_ps}ps (580 MHz)"
    }
    set clock_report [open clock_restore.rpt w]
    puts $clock_report [list reported_period $period sdc_unit ${magnitude}${unit} restored_ps $restored_ps target_ps $expected_ps]
    close $clock_report
}

set logic_stages {generic syn_generic mapped syn_map optimized syn_opt}

proc write_pending_checkpoint {stage} {
    write_db $stage.pending.db
    if {![file isfile $stage.pending.db] || [file size $stage.pending.db] == 0} {
        error "No completed database from write_db for $stage"
    }
    file rename $stage.pending.db $stage.db
    set receipt [open $stage.db.pending {WRONLY CREAT EXCL}]
    puts $receipt [list $stage [digest $stage.db] [signature $stage]]
    close $receipt
}

proc qualify_checkpoint {stage} {
    file rename $stage.db.pending $stage.db.identity
}

proc transform_stage {stage command} {
    global logic_stages top
    if {![dict exists $logic_stages $stage] || [dict get $logic_stages $stage] ne $command} {
        error "Unexpected synthesis command $command for $stage"
    }
    # The supervisor copies the process's merged stdout and stderr to console.log.
    # Keep the transform outside Genus redirect; the previous run stalled after
    # the generic metrics banner without returning a qualified checkpoint.
    set offset [file size console.log]
    set begin_marker [list TRI_GENUS_STAGE_BEGIN $stage $top]
    set return_marker [list TRI_GENUS_STAGE_RETURN $stage]
    puts $begin_marker
    flush stdout
    $command
    puts $return_marker
    flush stdout
    write_pending_checkpoint $stage

    # Read only this invocation's bounded transcript. The two exact markers
    # distinguish native messages from Tcl command echoes and earlier stages.
    exec python3 -B -c {
import re, sys, time
from pathlib import Path
offset, begin_marker, return_marker, output = sys.argv[1:]
begin = begin_marker.encode()
end = return_marker.encode()
bad = re.compile(rb'\[(SYNTH-3|TIM-122|TIM-20)\]')
with open('console.log', 'rb') as log, Path(output).open('xb') as stage_log:
    log.seek(int(offset))
    started = False
    rows = 0
    first_error = None
    fragment = b''
    deadline = time.monotonic() + 30
    while True:
        chunk = log.readline()
        if not chunk:
            if time.monotonic() >= deadline:
                raise RuntimeError('Missing stage boundary in console.log: ' + begin_marker)
            time.sleep(0.05)
            continue
        fragment += chunk
        if not fragment.endswith(b'\n'):
            continue
        line, fragment = fragment, b''
        text = line.rstrip(b'\r\n')
        if text == begin:
            if started:
                raise RuntimeError('Duplicate start marker: ' + begin_marker)
            started = True
        elif text == end:
            if not started or not rows:
                raise RuntimeError('Missing native stage output: ' + begin_marker)
            break
        elif started:
            stage_log.write(line)
            if text.strip():
                rows += 1
            if first_error is None and bad.search(line):
                first_error = text.decode(errors='replace')
    if first_error is not None:
        raise RuntimeError(output + ': ' + first_error)
    } $offset $begin_marker $return_marker ${stage}.native.log
    verify_stage_feedback $stage
    qualify_checkpoint $stage
}

proc restore_checkpoint {checkpoint stage libraries} {
    global out top
    # Original verified databases predate .identity receipts. Each row pins
    # both the archived database and the transformation inputs at that stage.
    set historical {
        elaborated {5b5c5204dfd878461c2ff4443e6941ac4e0d2306cf32c9fad5d02653f7d70949 e76dbc6b040268a2dfedf0913227fc399c37da465dca731b1235f099bf063a83}
        generic    {51095f6789d823c2ea660b26f2c4bfe3e0cec929e3e3297095b847339692b474 742fe9233b450da6c79195f15e29f262077b5ca9a16fd3a8e0a3c28bdd9a608b}
        mapped     {ad8c15d32dcd38b420d71ea7b855fbaabd820e73d786bfa14469f0042a24e45e e534093b97739b823b0247943b250e45936179c5c0184444eae70a1e87dfe14e}
        optimized  {a598395f0742cc3484c5069831b5672942e8e644d275802e9c804a1b520546a5 91691a02a891d30d5cf3ca22847acfa31299baa73e431f74ea3d17cd6a54e4e9}
    }
    if {[file tail $checkpoint] eq "candidate_elaborated.db"} {
        qualified_elaboration $checkpoint
    } else {
        set actual [list $stage [digest $checkpoint] [signature $stage]]
        if {[file exists $checkpoint.pending]} {
            error "Checkpoint has not passed stage qualification: $checkpoint"
        } elseif {[file isfile $checkpoint.identity]} {
            set expected [string trim [file_text $checkpoint.identity]]
        } else {
            set expected [list $stage {*}[dict get $historical $stage]]
            if {$actual ne $expected} {error "Missing qualified checkpoint identity: $checkpoint"}
            foreach lib $libraries {
                set archived [file join [file dirname $checkpoint] lib [file tail $lib]]
                if {[digest $archived] ne [digest $lib]} {error "Archived library differs: $archived"}
            }
        }
        if {$actual ne $expected} {error "Checkpoint or synthesis input mismatch: $checkpoint"}
    }
    cd [file dirname $checkpoint]
    read_db $checkpoint
    cd $out
    if {[llength [get_db designs]] != 1 || [get_db [get_db designs] .name] ne $top} {
        error "Expected restored top $top"
    }
    current_design $top
    set_db fail_on_error_mesg true
}

# The pxie1 Docker container uses cgroup v2. /proc/uptime is monotonic.
proc counters {} {
    global cgroup
    set wall [lindex [file_text /proc/uptime] 0]
    if {![regexp -line {^usage_usec ([0-9]+)$} [file_text $cgroup/cpu.stat] -> cpu]} {
        error "Cannot read container processor counter"
    }
    return [list $wall $cpu [string trim [file_text $cgroup/memory.max]]]
}

proc measured {stage commands} {
    lassign [counters] start cpu_start memory_start
    if {$memory_start ne "max"} {error "Container memory limit is $memory_start"}
    # The external supervisor can collect a failed stage if Genus never returns.
    set entry [open stage_entries.tsv a]
    puts $entry [join [list $stage $start $cpu_start $memory_start] "\t"]
    close $entry
    set status [catch {uplevel 1 $commands} value options]
    lassign [counters] end cpu_end memory_end
    set elapsed [expr {$end - $start}]
    set busy [expr {$elapsed > 0 ? ($cpu_end - $cpu_start) / (1.0e6 * $elapsed) : "unavailable"}]
    set report [open resources.tsv a]
    puts $report [join [list $stage 80 $start $end $cpu_start $cpu_end $elapsed $busy $memory_start $memory_end $status] "\t"]
    close $report
    if {$status} {return -options $options $value}
    if {$memory_end ne "max"} {error "Container memory limit changed during $stage"}
}

proc run {} {
    global out root cgroup logic_stages
    if {![string match "[file join $root .cache]/*" $out]} {
        error "Run from a new directory under the project's .cache"
    }
    foreach pattern {*.db *.db.identity *.rpt *.tsv *.sdc *.v sources.sv} {
        if {[llength [glob -nocomplain -directory $out $pattern]]} {
            error "Preexisting synthesis outputs match $pattern in $out"
        }
    }
    if {[exec nproc] != 80} {error "Expected 80 available logical processors"}
    if {![regexp -line {^0::(.*)$} [file_text /proc/self/cgroup] -> group]} {
        error "Cannot identify the container control group"
    }
    set cgroup [file join /sys/fs/cgroup [string trimleft $group /]]
    set report [open resources.tsv {WRONLY CREAT EXCL}]
    puts $report "stage\trequested_processors\tstart_s\tend_s\tstart_cpu_us\tend_cpu_us\twall_s\taverage_busy_processors\tmemory_start\tmemory_end\ttcl_status"
    close $report
    set_db fail_on_error_mesg true
    set libraries [read_sources]
    synthesis_policy generic before_read
    set stage fresh
    if {[info exists ::env(TRI_GENUS_CHECKPOINT)]} {
        set checkpoint [file normalize $::env(TRI_GENUS_CHECKPOINT)]
        set stage [file rootname [file tail $checkpoint]]
        if {$stage eq "candidate_elaborated"} {set stage elaborated}
        if {$stage ni {elaborated generic mapped optimized} || [file extension $checkpoint] ne ".db"} {
            error "Unrecognized synthesis checkpoint: $checkpoint"
        }
        measured restore [list restore_checkpoint $checkpoint $stage $libraries]
    } else {
        measured elaborated {
            elaborate_candidate $libraries
            require_resolved elaboration.rpt
            record_candidate elaborated_hierarchy.rpt
            tri_oracle_check_cluster_topology elaborated_clusters.rpt
            verify_clock
            write_pending_checkpoint elaborated
            qualify_checkpoint elaborated
        }
    }
    if {$stage ne "fresh"} {
        require_resolved restored_check.rpt
        record_candidate restored_hierarchy.rpt
        if {$stage eq "elaborated"} {tri_oracle_check_cluster_topology restored_clusters.rpt}
        verify_clock
    }
    synthesis_policy generic after_read
    if {$stage ne "fresh"} {verify_stage_feedback restored}
    set order {fresh elaborated generic mapped optimized}
    set workers_checked 0
    foreach {target command} $logic_stages {
        if {[lsearch -exact $order $stage] >= [lsearch -exact $order $target]} {continue}
        measured $target {
            synthesis_policy $target $target
            if {!$workers_checked} {
                verify_workers $libraries
                set workers_checked 1
            }
            transform_stage $target $command
        }
    }
    measured reports {
        require_resolved mapped_check.rpt
        record_candidate mapped_hierarchy.rpt
        report_area > area.rpt
        report_timing -max_paths 10 > timing.rpt
        check_timing_intent -verbose > timing_intent.rpt
        write_hdl > mapped.v
        write_sdc > mapped.sdc
        foreach artifact {mapped.v mapped.sdc area.rpt timing.rpt timing_intent.rpt} {
            if {![file isfile $artifact] || [file size $artifact] == 0} {
                error "Missing mapped output: $artifact"
            }
        }
    }
    puts "SYNTHESIS_MAPPED_OK"
}

if {[info exists ::tri_oracle_load_genus_procs] && $::tri_oracle_load_genus_procs eq "1"} {return}
if {[catch {run} message options]} {
    puts stderr [dict get $options -errorinfo]
    exit 1
}
exit 0
