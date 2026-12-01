"""Run the native layer-19 image PRE and one genuine sixteen-token QKV batch.

The five prefix text inputs are archived. All eleven image inputs come from
acknowledged PRE writes and the production descriptor reader supplies their
shifts. Register the experiment, then supply a fresh --work directory.
"""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import time

import run_tri_oracle_layer19_native_pre as pre
from run_tri_oracle_retained_frame_attention import FRAME_SHA
from run_tri_oracle_retained_output_query5 import admit_work, checked
from tri_oracle_retained_image_post_sources import image_post_sources

ROOT = pre.ROOT
FRAME = pre.CACHE / "full281_native_v1/fixture"
INCLUDE = "verilog/attention_post/layer19_pre_first_qkv.svh"
TOP = "tri_oracle_layer19_pre_first_qkv_tb"
BASE = ROOT / "verilog/attention_post" / (pre.TOP + ".sv")


def replace(source, old, new):
    checked(source.count(old) == 1, "Base PRE testbench changed near " + old[:60])
    return source.replace(old, new)


def bench_source():
    source = replace(BASE.read_text(), "module " + pre.TOP + ";", "module " + TOP + ";")
    checked(".pre_cfg_common_unit(" in source, "Use production PRE with the captured frame-common activation unit")
    source = replace(source, "    tri_oracle_retained_image_post_normalizer_v1 dut (",
                     f'`define PRE_FIRST_QKV_DECLARATIONS\n`include "{INCLUDE}"\n`undef PRE_FIRST_QKV_DECLARATIONS\n'
                     "    tri_oracle_retained_image_post_normalizer_v1 dut (")
    source = replace(source, "    task automatic warm_layer;", f'`include "{INCLUDE}"\n    task automatic warm_layer;')
    source = replace(source, "!op_req && !append_req && !cache_rd && !wr_req",
                     "(qkv_active || (!op_req && !append_req)) && !cache_rd && !wr_req")
    incoming = {
        "cfg_valid": ("1'b0", "command_valid"), "cfg_tag": ("'0", "TAG"),
        "cfg_generation": ("'0", "GENERATION"), "cfg_tokens": ("'0", "5'd16"),
        "cfg_weight_base": ("'0", "WBASE"), "cfg_weight_bytes": ("'0", "64'd5242880"),
        "cfg_cache_base": ("'0", "CBASE"), "cfg_cache_bytes": ("'0", "64'd2621440"),
        "cfg_shifts": ("'0", "constants[0][239:0]"), "cfg_head_units": ("'0", "constants[1]"),
        "cfg_shift_biases": ("'0", "incoming_bias"), "angle_valid": ("1'b0", "angles_valid"),
        "angle_last": ("1'b0", "angle_slot==15"), "angle_cos": ("'0", "cos_words[angle_slot]"),
        "angle_sin": ("'0", "sin_words[angle_slot]"), "operand_req_ready": ("1'b0", "operand_ready"),
        "operand_rsp_valid": ("1'b0", "operand_valid"), "operand_rsp_last": ("1'b0", "operand_left==1"),
        "operand_rsp_data": ("'0", "operand_data"), "cache_write_ready": ("1'b0", "cache_ready"),
        "cache_write_rsp_valid": ("1'b0", "cache_ack"), "batch_done_ready": ("1'b0", "batch_ready"),
    }
    outgoing = {
        "cfg_ready":"command_ready", "angle_ready":"angles_ready", "operand_req_address":"operand_address",
        "operand_req_length":"operand_len", "operand_rsp_ready":"operand_consumed", "cache_write_address":"cache_address",
        "cache_write_length":"cache_len", "cache_write_rsp_ready":"cache_consumed", "cache_write_data":"cache_value",
        "batch_done_valid":"complete_valid", "batch_done_error":"complete_error", "batch_done_tag":"complete_tag",
        "batch_done_generation":"complete_generation", "committed_valid":"committed", "committed_first_slot":"committed_base",
        "committed_tokens":"committed_count", "projection_owned":"projection_owner", "frame_ready":"qkv_frame_ready",
    }
    for port, (old, new) in incoming.items():
        source = replace(source, f".{port}({old})", f".{port}({new})")
    for port, new in outgoing.items():
        source = replace(source, f".{port}()", f".{port}({new})")
    return replace(source, '$display("LAYER19_NATIVE_PRE_PASS cycles=%0d",terminal_tick); $finish;',
                   '$display("LAYER19_NATIVE_PRE_PASS cycles=%0d",terminal_tick); first_qkv_batch(); $finish;')


def prepare(work):
    pins, maps, signs, codes, descriptors = pre.trained_data()
    checked(pre.digest(FRAME/"fixture.json") == FRAME_SHA, "Wrong trained projection reference")
    manifest = pre.read_json(FRAME/"fixture.json")
    for name, sha in manifest["files"].items():
        pins[pre.relative(FRAME/name)] = sha
    pins[pre.relative(FRAME/"fixture.json")] = FRAME_SHA
    pre.source_check(pins)
    text = (FRAME/"activation.hex").read_text().splitlines()[:5*256]
    biases = (FRAME/"bias.hex").read_text().splitlines()[:5]
    checked(len(text)==1280 and len(biases)==5, "Truncated text prefix")
    (work/"text_only.hex").write_text("\n".join(text)+"\n")
    (work/"text_bias_only.hex").write_text("\n".join(biases)+"\n")
    bench = work/(TOP+".sv")
    bench.write_text(bench_source())
    lines = image_post_sources()
    for mod in ("27_tri_oracle_compute_fabric.sv", "37_cluster.sv", "42_wrappers.sv", "43_cluster_adapter.sv"):
        old = f'`include "verilog/native_shared_array/{mod}"'
        new = f'`include "verilog/native_persistent_reset/{mod}"'
        if new not in lines:
            checked(lines.count(old)==1, "Missing persistent fabric variant")
            lines[lines.index(old)] = new
    lines.append(f'`include "{pre.relative(bench)}"')
    bundle = work/"sources.sv"
    bundle.write_text("\n".join(lines)+"\n")
    names = re.findall(r'^`include "([^"]+)"$', bundle.read_text(), re.M)
    checked(len(names)==len(set(names)), "Duplicate simulator source")
    for path in [*[ROOT/n for n in names], bundle, BASE, ROOT/INCLUDE, Path(__file__).resolve(), Path(pre.__file__),
                 work/"text_only.hex", work/"text_bias_only.hex", ROOT/"syn/tri_oracle_retained_image_post_sources.py",
                 ROOT/"syn/run_tri_oracle_retained_frame_attention.py", ROOT/"verilog/live_native_all_query_attention_frame/shared_sources.sv"]:
        pins[pre.relative(path)] = pre.digest(path)
    return pins, (maps,signs,codes,descriptors), manifest["batches"][0], bundle


def verify_projection(work, desc, batch):
    raw = (FRAME/"raw.hex").read_text().splitlines()
    expected = (FRAME/"expected.hex").read_text().splitlines()
    dots = bytearray()
    packets = bytearray()
    for group in range(20):
        for slot in range(16):
            for half in range(2):
                head = group*2+half
                index = head*281 + slot
                dots.extend(pre.hexword(raw[index],512).to_bytes(256,"little"))
                packets.extend((0x30000000 + head*65536+slot*64).to_bytes(8,"little"))
                packets.extend(pre.hexword(expected[index],128).to_bytes(64,"little"))
    results = {}
    comparisons = {"first_qkv_dots.bin":dots, "first_qkv_cache.bin":packets,
                   "first_qkv_descriptors.bin":b"".join(w.to_bytes(8,"little") for w in desc[:11])}
    for name, wanted in comparisons.items():
        path = work/name
        checked(path.read_bytes()==wanted, "Native transcript differs: " + name)
        results[name] = dict(bytes=len(wanted), sha256=pre.digest(path))
    headers = work/"first_qkv_headers.bin"
    checked(headers.stat().st_size == batch["counts"]["total"]["headers"]*9 and
            pre.digest(headers) == batch["ordered_header_sha256"], "Ordered trained operand headers differ")
    results[headers.name] = dict(bytes=headers.stat().st_size,sha256=pre.digest(headers))
    return results


def run(work):
    pins, expected_pre, batch, bundle = prepare(work)
    scratch=work/"scratch"; scratch.mkdir()
    cmd=["docker","exec","-u",f"{os.getuid()}:{os.getgid()}","-w",str(work)]
    for key in ("TMP","TMPDIR","TEMP","CDS_TMP_DIR","XDG_CACHE_HOME"):
        cmd += ["-e", f"{key}={scratch}"]
    cmd += ["cadence-ddi","timeout","-k","30","86400","prlimit",f"--as={14<<30}","--",
            "/opt/cadence/bin/xrun","-64bit","-sv","-notimingchecks","-xmerror","RECOME","-xmerror","CUVDSI",
            "-xmerror","CUVDSO","-incdir",str(ROOT),"-top",TOP,str(bundle),f"+PRE={pre.PRE}",
            f"+MERGE={pre.MERGE}",f"+JOURNAL={work/'pre.journal'}",f"+QKV={FRAME}",f"+PREFIX={work}"]
    pre.save(work/"command.json",{"argv":cmd,"sources_and_inputs":pins})
    start=time.monotonic()
    with (work/"console.log").open("x") as stream:
        code=subprocess.run(cmd,cwd=ROOT,stdin=subprocess.DEVNULL,stdout=stream,stderr=subprocess.STDOUT).returncode
    elapsed=time.monotonic()-start
    pre.save(work/"terminal.json",{"native_exit":code,"wall_seconds":elapsed})
    pre.source_check(pins)
    log=(work/"console.log").read_text(errors="replace")
    checked(code==0 and not re.search(r'^\w+: \*[EF],',log,re.M),"Native simulation failed")
    warnings=sorted(set(re.findall(r'\*W,(\w+)',log)))
    checked(not set(warnings)-{"NODNTW"},f"Unexpected native warnings: {warnings}")
    result=pre.verify_journal(work/"pre.journal",*expected_pre)
    checked(re.findall(r'^LAYER19_NATIVE_PRE_PASS cycles=(\d+)$',log,re.M)==[str(result["cycles_to_public_done"])] and
            re.findall(r'^PRE_FIRST_QKV_PASS .+$',log,re.M)==[
                "PRE_FIRST_QKV_PASS tokens=16 text=5 image=11 descriptors=11 headers=46080 beats=737280 dots=40960 cache_acks=640"
            ] and len(re.findall(r'^Simulation complete via \$finish\(1\) at time \d+ (PS|NS) \+ 0$',log,re.M))==1,
            "Missing exact PRE or QKV terminal")
    return dict(passed=True,native_exit=code,wall_seconds=elapsed,warnings=warnings,pre=result,qkv=verify_projection(work,expected_pre[3],batch),
                scope="Layer 19 PRE followed by compact slots 0-15. Five archived text rows and eleven hardware-normalized image rows.",
                paper_matching=False,physical_advancement_allowed=False)


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work",required=True,type=Path)
    work=parser.parse_args().work.resolve()
    checked(not (pre.CACHE/"pxie1_placement_timing_v1/active_eda_owner.json").exists(),"A remote chip tool owns the slot")
    jobs=subprocess.check_output(["docker","top","cadence-ddi","-eo","pid,stat,comm"],text=True)
    checked(not any(r.split()[-1] in {"xrun","xmsim","xmelab","genus","innovus"} and not r.split()[1].startswith("Z")
                    for r in jobs.splitlines()[1:]),"Cadence is busy")
    admit_work(work)
    try:
        result=run(work)
    except (ValueError,OSError,KeyError,subprocess.SubprocessError) as error:
        result=dict(passed=False,error=str(error),paper_matching=False,physical_advancement_allowed=False)
    pre.save(work/"verification.json",result)
    print(json.dumps(result),flush=True)
    return int(not result["passed"])


if __name__=="__main__":
    raise SystemExit(main())
