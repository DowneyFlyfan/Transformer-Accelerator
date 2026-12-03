"""Run the focused layer-19 POST-to-feed-forward batch in the single Cadence container.

Register the experiment before launch. --elaborate-only checks the hierarchy
without requiring the trained FF reference. Normal execution rebuilds physical
PRE, starts from the completed mixed producer's published residual bytes, and
continues until the first sixteen of 241 image rows have reached layer 20.
"""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import time

import run_tri_oracle_layer19_native_pre as pre
from run_tri_oracle_layer19_pre_first_qkv import replace
from run_tri_oracle_retained_output_query5 import admit_work, checked
from tri_oracle_retained_image_post_sources import image_post_sources

ROOT = pre.ROOT
TOP = "tri_oracle_layer19_ff_handoff_tb"
BASE = ROOT / "verilog/attention_post" / (pre.TOP + ".sv")
INCLUDE = "verilog/retained_frame_ff/layer19_mixed_post_ff_b16.svh"
PRODUCER = pre.CACHE / "layer19_trained_mixed_post_v1/simulation"
PRODUCER_SHA = "45d57c4afac6c7900a2b60ed459d28bbee72fadf9f28dcd97dcad175bbcbdc1e"
PRODUCER_COMMAND_SHA = "122487106ae3dfee6a31bb76c09d591ce0ac948c7f49f08515c4ff03ba285457"
MODEL_MANIFEST_SHA = "39b6e849c032871c0372211b5313f8983a0d91300591a2f29cfa2a264817d065"
IDENTITY_MANIFEST_SHA = "c5bf4aa051d5130113d15e6c6cb9dc8e5f5ae14a99a4c7fd6f0617fb08c8f750"
IDENTITY_OUTPUTS = {"next_units_i16le.bin":2, "next_tags_u32le.bin":4, "next_features.bin":768}
REFERENCE = pre.CACHE / "layer19_ff_reference_v1/fixture"
DUT_INPUTS = {
    "weights/gate_full_i8.bin": 11534336, "weights/up_full_i8.bin": 11534336, "weights/down_full_i8.bin": 11534336,
    "weights/gate_signs_group_major.bin": 1441792, "weights/up_signs_group_major.bin": 1441792,
    "row_fixture/row_units.bin": 4544, "row_fixture/down_scale_deltas.bin": 1024, "target_gamma_i24_le.bin": 6144,
}
ROW_OUTPUTS = {"keep":5632, "intermediate":5632, "correction":5632, "down":8192, "target_raw":8192,
               "target_metadata":16, "next_codes":2048}
POST = ("post_codes.bin", "post_features.bin", "post_descriptors.bin")


def bench_source():
    text = replace(BASE.read_text(), f"module {pre.TOP};", f"module {TOP};")
    text = replace(text, "    tri_oracle_retained_image_post_normalizer_v1 dut (",
                   f'`define LAYER19_FF_DECLARATIONS\n`include "{INCLUDE}"\n`undef LAYER19_FF_DECLARATIONS\n'
                   "    tri_oracle_retained_image_post_normalizer_v1 #(.PREDICT_HEADS(1),.SUPPORT_TEXT(1),.SUPPORT_FF(1)) dut (\n"
                   "        .ff_program_valid(fs_pvalid),.ff_program_frame(fs_program),.ff_program_ready(),.ff_owner(),.ff_epoch_fault(),\n"
                   "        .ff_row_done_valid(),.ff_row_done_ready(fs_row_ready),.ff_row_done_rank(),.ff_row_done_tag(),.ff_row_done_error(),\n"
                   "        .ff_frame_done_valid(),.ff_frame_done_error(),.ff_frame_done_ready(1'b0),.ff_completed_rows(),\n"
                   "        .ff_strip_request(fs_strip_req),.ff_strip_response(fs_strip_rsp),.wr_strobe(),")
    if ".mixed_done_ready(" not in text:
        text = replace(text,".image_cfg_valid(1'b0)",".mixed_done_ready(1'b0),.mixed_done_valid(),.mixed_done_error(),"
                       ".mixed_done_error_code(),.mixed_done_tag(),.mixed_done_generation(),.mixed_done_layer(),"
                       ".mixed_done_epoch(),.mixed_done_image_rows(),.mixed_done_text_rows(),.mixed_done_target_base(),.image_cfg_valid(1'b0)")
    ports = {"post_done_ready":"ff_started", "wr_req_ready":"fs_write_ready", "wr_data_ready":"fs_write_data_ready",
             "wr_rsp_valid":"fs_wack","feature_req_ready":"fs_feature_ready","feature_data_ready":"fs_feature_data_ready",
             "feature_rsp_valid":"fs_fack"}
    for port,value in ports.items():
        text=replace(text, f".{port}(1'b0)", f".{port}({value})")
    for old, new in (
        (".strip_request('0),.strip_response()", ".strip_request(fs_strip_req),.strip_response(fs_strip_rsp)"),
        ("if(tick>16000000)", "if(tick>480000000)"),
        ("check(!op_req && !append_req && !cache_rd", "check(ff_started || !op_req && !append_req && !cache_rd"),
        ("!real_size_back.error && !real_size.query_valid", "!real_size_back.error && (ff_started || !real_size.query_valid)"),
        ("rd_data<=read_word(current_address)", "rd_data<=ff_started ? fs_word(current_address) : read_word(current_address)"),
        ("if(v_req && v_ready)", "if(!ff_started && v_req && v_ready)"),
        ("if(v_ack && v_ack_ready)", "if(!ff_started && v_ack && v_ack_ready)"),
        ("if(st_req && st_ready && st_write && st_word>=256)", "if(!ff_started && st_req && st_ready && st_write && st_word>=256)"),
        ("    task automatic warm_layer;", f'`include "{INCLUDE}"\n    task automatic warm_layer;'),
        ('$display("LAYER19_NATIVE_PRE_PASS cycles=%0d",terminal_tick); $finish;',
         '$display("LAYER19_NATIVE_PRE_PASS cycles=%0d",terminal_tick); run_ff_continuation(); $finish;'),
    ):
        text=replace(text, old, new)
    return text


def source_bundle(work):
    bench=work/(TOP+".sv")
    bench.write_text(bench_source())
    lines=image_post_sources()
    for mod in ("27_tri_oracle_compute_fabric.sv","37_cluster.sv","42_wrappers.sv","43_cluster_adapter.sv"):
        shared=f'`include "verilog/native_shared_array/{mod}"'
        persistent=f'`include "verilog/native_persistent_reset/{mod}"'
        if persistent not in lines:
            checked(lines.count(shared)==1, "Missing physical persistent fabric: "+mod)
            lines[lines.index(shared)]=persistent
    lines.append(f'`include "{pre.relative(bench)}"')
    checked(len(lines)==len(set(lines)), "Duplicate source in physical hierarchy")
    bundle=work/"sources.sv";bundle.write_text("\n".join(lines)+"\n")
    paths=[ROOT/p for p in re.findall(r'^`include "([^"]+)"$',bundle.read_text(),re.M)]
    paths.extend([bundle, BASE, ROOT/INCLUDE, Path(__file__).resolve(), Path(pre.__file__),
                  ROOT/"syn/tri_oracle_retained_ff_sources.py",ROOT/"syn/tri_oracle_retained_image_post_sources.py",
                  ROOT/"syn/run_tri_oracle_retained_frame_attention.py",ROOT/"verilog/live_native_all_query_attention_frame/shared_sources.sv"])
    return bundle,{pre.relative(p):pre.digest(p) for p in paths}


def prepare_run(work, model):
    pins, maps, signs, codes, descriptors = pre.trained_data()
    old=PRODUCER/"verification.json"
    checked(pre.digest(old)==PRODUCER_SHA, "Archived producer verdict changed")
    prior=pre.read_json(old)
    checked(prior["passed"] and prior["mixed_post"]["receipt"]["image_rows"]==241 and
            prior["mixed_post"]["receipt"]["text_rows"]==40 and prior["mixed_post"]["receipt"]["epoch"]==pre.EPOCH,
            "Incomplete predecessor frame")
    pins[pre.relative(old)]=PRODUCER_SHA
    for name in ("image_raw.bin","image_metadata.bin",*POST):
        pins[pre.relative(PRODUCER/"mixed_actual"/name)]=prior["mixed"][name]["sha256"]
    command=PRODUCER/"command.json"
    checked(pre.digest(command)==PRODUCER_COMMAND_SHA,"Archived producer command changed")
    old_pins=pre.read_json(command)["sources_and_inputs"]
    for name in ("post_gain24.bin","row_settings.hex"):
        key=pre.relative(PRODUCER/"mixed_fixture"/name);pins[key]=old_pins[key]
    pins[pre.relative(command)]=pre.digest(command)
    manifest_path=model/"manifest.json"
    checked(pre.digest(manifest_path)==MODEL_MANIFEST_SHA,"Trained layer-19 reference manifest changed")
    manifest=pre.read_json(manifest_path)
    checked((manifest["layer"],manifest["image_rows"],manifest["batch16_skips"],manifest["batch16_corrections"])==(19,241,7307,25),
            "Wrong trained feed-forward workload")
    reference_files=manifest["files"]
    pins[pre.relative(manifest_path)]=MODEL_MANIFEST_SHA
    identity_dir=model.parent/"next_identity"
    identity_manifest=identity_dir/"manifest.json"
    checked(pre.digest(identity_manifest)==IDENTITY_MANIFEST_SHA,"Wrong next-layer identity manifest")
    pins[pre.relative(identity_manifest)]=IDENTITY_MANIFEST_SHA
    identity_files=pre.read_json(identity_manifest)["files"]
    for name,width in IDENTITY_OUTPUTS.items():
        key="first16/"+name
        path=identity_dir/key
        checked(path.stat().st_size==16*width,"Wrong normalizer target extent: "+name)
        pins[pre.relative(path)]=identity_files[key]
    settings=model/"settings.json"
    values=pre.read_json(settings)
    fields=("gate_weight_unit","up_weight_unit","down_weight_unit","target_gamma_exponent")
    checked(all(type(values[k]) is int and -128<=values[k]<=127 for k in fields),"Invalid trained exponents")
    unitfile=work/"ff_units.hex";unitfile.write_text("".join(f"{values[k]&511:03x}\n" for k in fields))
    for k,n in DUT_INPUTS.items():
        p=model/k;checked(p.stat().st_size==n,"Wrong physical size: "+k);pins[pre.relative(p)]=reference_files[k]
    for name,width in ROW_OUTPUTS.items():
        p=model/("expected_"+name+".bin")
        checked(p.stat().st_size in (16*width,241*width),"Wrong trained expectation extent: "+name)
        pins[pre.relative(p)]=reference_files[p.name]
    pins[pre.relative(settings)]=reference_files[settings.name]
    pins[pre.relative(unitfile)]=pre.digest(unitfile)
    return pins,(maps,signs,codes,descriptors)


def verify(work, model, expected_pre, log):
    pre_result=pre.verify_journal(work/"pre.journal",*expected_pre)
    checked(re.findall(r"^LAYER19_NATIVE_PRE_PASS cycles=(\d+)$",log,re.M)==[str(pre_result["cycles_to_public_done"])],
            "Physical warmup/PRE terminal differs")
    checkline="LAYER19_FF_B16_PASS post_rows=241 batch_rows=16 masks=71 down_packets=208 next_strips=4096 released=0 correction=1"
    checked(log.splitlines().count(checkline)==1 and len(re.findall(r'^Simulation complete via \$finish\(1\)',log,re.M))==1,
            "Missing physical batch-completion evidence")
    actual=work/"actual"
    journal=(actual/"rows.journal").read_text().splitlines()
    checked(journal==[f"ROW {i} {0x50520000+i:08x} {(i+1)*256}" for i in range(16)], "Wrong public downstream row completions")
    comparisons={}
    for name in POST:
        p=actual/name
        checked(p.read_bytes()==(PRODUCER/"mixed_actual"/name).read_bytes(),"Regenerated POST differs: "+name)
        comparisons[name]=dict(bytes=p.stat().st_size,sha256=pre.digest(p))
    for name,width in ROW_OUTPUTS.items():
        p=actual/(name+".bin");expected=(model/("expected_"+name+".bin")).read_bytes()[:16*width]
        data=p.read_bytes()
        checked(len(data)==16*width,"Wrong captured size: "+name)
        if data!=expected:
            i=next(i for i,(a,b) in enumerate(zip(data,expected)) if a!=b)
            raise ValueError(f"{name} differs at row {i//width}, byte {i%width}: {data[i]:02x} != {expected[i]:02x}")
        comparisons[p.name]=dict(bytes=len(data),sha256=pre.digest(p))
    for name in IDENTITY_OUTPUTS:
        path=actual/name
        checked(path.read_bytes()==(model.parent/"next_identity/first16"/name).read_bytes(),"Wrong next-layer normalized identity/features: "+name)
        comparisons[name]=dict(bytes=path.stat().st_size,sha256=pre.digest(path))
    return dict(pre=pre_result,comparisons=comparisons,source_layer=19,target_layer=20,regenerated_post_rows=241,
                first_rank=0,ff_rows=16,down_lanes=32768,clipping_planes=2,normalized_next_strips=4096,
                physical_lease_releases=0,remaining_image_rows=225,frame_completed=False,
                archived_attention=True,scheduler_cutpoint="PostOffer after all mixed residual publications")


def run(work,model,elaborate):
    bundle,pins=source_bundle(work)
    if not elaborate:
        data_pins,expected_pre=prepare_run(work,model);pins.update(data_pins)
        (work/"actual").mkdir()
    pre.source_check(pins)
    scratch=work/"scratch";scratch.mkdir()
    cmd=["docker","exec","-u",f"{os.getuid()}:{os.getgid()}","-w",str(work)]
    for k in ("TMP","TMPDIR","TEMP","CDS_TMP_DIR","XDG_CACHE_HOME"):
        cmd+=["-e",k+"="+str(scratch)]
    cmd+=["cadence-ddi","timeout","-k","30","172800","prlimit",f"--as={16<<30}","--","/opt/cadence/bin/xrun",
          "-64bit","-sv","-notimingchecks","-xmerror","RECOME","-xmerror","CUVDSI","-xmerror","CUVDSO",
          "-incdir",str(ROOT),"-top",TOP]
    if elaborate:
        cmd+=["-elaborate"]
    cmd += [str(bundle)]
    if not elaborate:
        cmd += [f"+PRE={pre.PRE}",f"+MERGE={pre.MERGE}",f"+JOURNAL={work/'pre.journal'}",
                f"+FF_OUTPUT={work/'actual'}",f"+ACTUAL_POST={PRODUCER/'mixed_actual'}",
                f"+OLD_INPUTS={PRODUCER/'mixed_fixture'}",f"+FF_MODEL={model}"]
    pre.save(work/"command.json",dict(argv=cmd,sources_and_inputs=pins,elaboration_only=elaborate))
    start=time.monotonic()
    with (work/"console.log").open("x") as stream:
        rc=subprocess.run(cmd,cwd=ROOT,stdin=subprocess.DEVNULL,stdout=stream,stderr=subprocess.STDOUT).returncode
    elapsed=time.monotonic()-start
    pre.save(work/"terminal.json",dict(native_exit=rc,wall_seconds=elapsed))
    pre.source_check(pins)
    log=(work/"console.log").read_text(errors="replace")
    checked(rc==0 and not re.search(r'^\w+: \*[EF],',log,re.M),"Native run failed; see console.log")
    warnings=sorted(set(re.findall(r'\*W,(\w+)',log)))
    checked(not set(warnings)-{"NODNTW"},f"Unexpected native warnings: {warnings}")
    evidence={} if elaborate else verify(work,model,expected_pre,log)
    return dict(passed=True,elaboration_only=elaborate,native_exit=rc,wall_seconds=elapsed,warnings=warnings,
                **evidence,paper_matching=False,physical_advancement_allowed=False)


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work",required=True,type=Path);parser.add_argument("--fixture",default=REFERENCE,type=Path)
    parser.add_argument("--elaborate-only",action="store_true")
    args=parser.parse_args();work=args.work.resolve()
    checked(not (pre.CACHE/"pxie1_placement_timing_v1/active_eda_owner.json").exists(),"A remote chip job owns the slot")
    ps=subprocess.check_output(["docker","top","cadence-ddi","-eo","pid,stat,comm"],text=True)
    checked(not any(r.split()[-1] in {"xrun","xmsim","xmelab","genus","innovus"} and
                    not r.split()[1].startswith("Z") for r in ps.splitlines()[1:]),"Cadence slot is busy")
    admit_work(work)
    try:
        result=run(work,args.fixture.resolve(),args.elaborate_only)
    except (ValueError,OSError,KeyError,subprocess.SubprocessError) as exc:
        result=dict(passed=False,error=str(exc),elaboration_only=args.elaborate_only,
                    paper_matching=False,physical_advancement_allowed=False)
    pre.save(work/"verification.json",result);print(json.dumps(result),flush=True)
    return int(not result["passed"])


if __name__=="__main__":
    raise SystemExit(main())
