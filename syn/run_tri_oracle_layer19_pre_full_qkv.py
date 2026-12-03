"""Verify all layer-19 PRE-to-QKV batches and live committed-cache head prediction.

Register before running. The archived external input covers the five prefix
and 35 suffix text rows. The hardware normalizes every image activation and
reads each image shift from its actual retained descriptor. The original
run_tri_oracle_layer19_pre_first_qkv.py remains the short first-batch mode.
"""
import argparse
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import time

import run_tri_oracle_layer19_native_pre as pre
import run_tri_oracle_layer19_pre_first_qkv as first
from run_tri_oracle_retained_frame_attention import PREDICTOR_FILES
from run_tri_oracle_retained_output_query5 import PREDICTOR, admit_work, checked


ROOT = pre.ROOT
TOP = "tri_oracle_layer19_pre_full_qkv_tb"
PEER = "verilog/attention_post/layer19_pre_full_qkv.svh"
CHECKER = "verilog/attention_post/retained_frame_head_prediction.svh"
SLOTS = 281
TEXT = [*range(5), *range(246,SLOTS)]


def prepare(work, mixed=False):
    # Reuse the pinned PRE/QKV source bundle and trained inputs; switch the
    # new work directory's generated harness to full-frame mode before launch.
    pins, expected_pre, _, bundle = first.prepare(work)
    old = work / (first.TOP + ".sv")
    text = old.read_text()
    del pins[pre.relative(old)], pins[first.INCLUDE]
    old.unlink()
    checked(text.count(first.INCLUDE)==2 and text.count("PRE_FIRST_QKV_DECLARATIONS")==2,
            "Unexpected first-batch code include")
    text=text.replace(first.INCLUDE,PEER).replace("PRE_FIRST_QKV_DECLARATIONS","PRE_FULL_QKV_DECLARATIONS")
    pairs={
        f"module {first.TOP};":f"module {TOP};",
        "if(tick>16000000)":"if(tick>120000000)",
        ".cfg_slot('0),.cfg_tokens(5'd16)":".cfg_slot(10'(first)),.cfg_tokens(5'(tokens))",
        ".angle_last(angle_slot==15)":".angle_last(angle_slot==tokens-1)",
        ".angle_cos(cos_words[angle_slot]),.angle_sin(sin_words[angle_slot])":
            ".angle_cos(angles_valid ? cos_words[first+angle_slot] : 512'd0),"
            ".angle_sin(angles_valid ? sin_words[first+angle_slot] : 512'd0)",
        ".cfg_head_alphas('0)":".cfg_head_alphas(cfg_head_alphas)",
        ".memory_read_ready(1'b0)":".memory_read_ready(memory_read_ready)",
        ".memory_rsp_valid(1'b0)":".memory_rsp_valid(memory_rsp_valid)",
        ".memory_rsp_data('0)":".memory_rsp_data(memory_rsp_data)",
        ".memory_rsp_last(1'b0)":".memory_rsp_last(memory_rsp_last)",
        ".memory_rsp_ready()":".memory_rsp_ready(memory_rsp_ready)",
        ".memory_read_address()":".memory_read_address(memory_read_address)",
        ".memory_read_length()":".memory_read_length(memory_read_length)",
        "&& !cache_rd && !wr_req":"&& (!cache_rd || dut.attention.frame.prediction_busy) && !wr_req",
        "first_qkv_batch(); $finish;":"run_full_qkv(); $finish;",
    }
    if ".mixed_done_ready(" not in text:
        pairs[".image_cfg_valid(1'b0)"] = (".mixed_done_ready(1'b0),.mixed_done_valid(),.mixed_done_error(),"
            ".mixed_done_error_code(),.mixed_done_tag(),.mixed_done_generation(),.mixed_done_layer(),"
            ".mixed_done_epoch(),.mixed_done_image_rows(),.mixed_done_text_rows(),.mixed_done_target_base(),"
            ".image_cfg_valid(1'b0)")
    pairs["tri_oracle_retained_image_post_normalizer_v1 dut ("] = (
        "tri_oracle_retained_image_post_normalizer_v1 #(.PREDICT_HEADS(1),.SUPPORT_TEXT(1)) dut (")
    for before,after in pairs.items():
        text=first.replace(text,before,after)
    # This proven passive checker originally addressed the retained-frame
    # component as its top. In this composition the same component sits under
    # the PRE wrapper. Calibration is its only intervention in the real path.
    predictor=work/"full_qkv_classifier_checks.svh"
    predictor.write_text((ROOT/CHECKER).read_text().replace("dut.","dut.attention.frame."))
    hook='`include "'+PEER+'"\n    task automatic warm_layer;'
    text=first.replace(text,hook,'`include "'+pre.relative(predictor)+'"\n'+hook)
    bench=work/(TOP+".sv")
    bench.write_text(text)
    bundle.write_text(first.replace(bundle.read_text(),pre.relative(old),pre.relative(bench)))

    activations=(first.FRAME/"activation.hex").read_text().splitlines()
    shifts=(first.FRAME/"bias.hex").read_text().splitlines()
    checked(len(activations)==281*256 and len(shifts)==281, "Wrong text input source extent")
    (work/"text_only.hex").write_text("".join(word+"\n" for q in TEXT for word in activations[q*256:(q+1)*256]))
    (work/"text_bias_only.hex").write_text("".join(shifts[q]+"\n" for q in TEXT))
    for name,sha in PREDICTOR_FILES.items():
        pins[pre.relative(PREDICTOR/name)] = sha
    for path in [bundle,work/"text_only.hex",work/"text_bias_only.hex", predictor, bench, ROOT/CHECKER,
                 ROOT/PEER,Path(__file__).resolve()]:
        pins[pre.relative(path)] = pre.digest(path)
    if mixed:
        import tri_oracle_layer19_mixed_bench
        tri_oracle_layer19_mixed_bench.prepare(work, bench, bundle, pins)
    pre.source_check(pins)
    return pins,expected_pre,bundle


def verify(work,expected_pre,log):
    maps,signs,codes,descriptors=expected_pre
    baseline=pre.read_json(first.FRAME/"fixture.json")["batches"]
    pre_result=pre.verify_journal(work/"pre.journal",maps,signs,codes,descriptors)
    checked(re.findall(r"^LAYER19_NATIVE_PRE_PASS cycles=(\d+)$",log,re.M)==
            [str(pre_result["cycles_to_public_done"])],"Missing matching physical PRE terminal")
    observed=[tuple(map(int,rec)) for rec in re.findall(
        r"^PRE_FULL_QKV_BATCH first=(\d+) tokens=(\d+) descriptors=(\d+) headers=(\d+) "
        r"beats=(\d+) commands=(\d+) dots=(\d+) acks=(\d+)$",log,re.M)]
    checked(len(observed)==len(baseline)==18,"Missing complete batch sequence")
    raw=(first.FRAME/"raw.hex").read_text().splitlines()
    replay=(first.FRAME/"expected.hex").read_text().splitlines()
    amounts=[]
    names=["headers","dots","cache","descriptors"]
    with ExitStack() as stack:
        files={n:stack.enter_context((work/f"all_qkv_{n}.bin").open("rb")) for n in names}
        for n, archived in enumerate(baseline):
            base=16*n
            tokens=min(16,SLOTS-base)
            images=[q-5 for q in range(base,base+tokens) if 5<=q<246]
            totals=archived["counts"]["total"]
            required=(base,tokens,len(images),totals["headers"],totals["beats"],1280*tokens,2560*tokens,40*tokens)
            checked(archived["first_slot"]==base and archived["tokens"]==tokens and observed[n]==required,
                    "Batch geometry or terminal mismatch at slot "+str(base))
            headers=files["headers"].read(9*totals["headers"])
            head_digest=hashlib.sha256(headers).hexdigest()
            checked(len(headers)==9*totals["headers"] and head_digest==archived["ordered_header_sha256"],
                    f"Operand header order differs in batch {n}")
            values=bytearray()
            writes=bytearray()
            for pair in range(20):
                for slot in range(base,base+tokens):
                    for head in (2*pair,2*pair+1):
                        idx=head*SLOTS+slot
                        values.extend(pre.hexword(raw[idx],512).to_bytes(256,"little"))
                        writes.extend((0x30000000+head*65536+slot*64).to_bytes(8,"little"))
                        writes.extend(pre.hexword(replay[idx],128).to_bytes(64,"little"))
            lookup=b"".join(descriptors[i].to_bytes(8,"little") for i in images)
            captures={"dots":values,"cache":writes,"descriptors":lookup}
            digests={"headers":head_digest}
            for label,wanted in captures.items():
                actual=files[label].read(len(wanted))
                checked(actual==wanted,f"Physical {label} bytes differ in batch {n} at slot {base}")
                digests[label]=hashlib.sha256(actual).hexdigest()
            amounts.append(dict(first=base,tokens=tokens,image_descriptors=len(images),dots=2560*tokens,
                                cache_acks=40*tokens,header_count=totals["headers"],sha256=digests))
        checked(all(not f.read(1) for f in files.values()),"Unexpected trailing physical projection transcript")
    summaries=re.findall(r"^RETAINED_HEAD_MASK heads=(\d+) rows=(\d+) beats=(\d+) values=(\d+) reads=(\d+) mask=([0-9a-fA-F]{8})$",log,re.M)
    checked(summaries==[("32","5920","71040","473760","157952","fd6c64bf")],
            "Live classifier counts, cache traffic or mask differ")
    done=re.findall(r"^PRE_FULL_QKV_PASS batches=18 descriptors=241 dots=719360 cache_acks=11240 compute_flushes=(\d+) mask=fd6c64bf$",log,re.M)
    checked(len(done)==1 and
            len(re.findall(r'^Simulation complete via \$finish\(1\) at time \d+ (PS|NS) \+ 0$',log,re.M))==1,
            "Missing stable final frame or normal completion")
    return dict(pre=pre_result,batches=amounts,frame_slots=SLOTS,external_text_slots=len(TEXT),
                physical_image_descriptors=pre.ROWS,physical_cache_acks=11240,compared_projection_dots=719360,
                observed_compute_flushes=int(done[0]),head_prediction=dict(heads=32,rows=5920,score_beats=71040,
                    checked_scores=473760,physical_cache_reads=157952,mask="fd6c64bf"),scope="One trained layer-19 frame through live head prediction. Cache held for a later attention row.")


def run(work, mixed=False):
    pins,expected,bundle=prepare(work, mixed)
    scratch=work/"scratch"; scratch.mkdir()
    cmd=["docker","exec","-u",f"{os.getuid()}:{os.getgid()}","-w",str(work)]
    for key in ("TMP","TMPDIR","TEMP","CDS_TMP_DIR","XDG_CACHE_HOME"):
        cmd+=["-e",f"{key}={scratch}"]
    cmd+=["cadence-ddi","timeout","-k","30","432000" if mixed else "86400","prlimit",f"--as={14<<30}","--",
          "/opt/cadence/bin/xrun","-64bit","-sv","-notimingchecks","-xmerror","RECOME","-xmerror","CUVDSI",
          "-xmerror","CUVDSO","-incdir",str(ROOT),"-top",TOP,str(bundle),f"+PRE={pre.PRE}",f"+MERGE={pre.MERGE}",
          f"+JOURNAL={work/'pre.journal'}",f"+QKV={first.FRAME}",f"+TEXT={work}",f"+PREDICTOR={PREDICTOR}"]
    if mixed:
        from tri_oracle_layer19_mixed_bench import CAUSAL
        cmd += [f"+MIXED_FIXTURE={work/'mixed_fixture'}", f"+MIXED_ACTUAL={work/'mixed_actual'}", f"+MIXED_CAUSAL={CAUSAL}"]
    pre.save(work/"command.json",{"argv":cmd,"sources_and_inputs":pins})
    start=time.monotonic()
    with (work/"console.log").open("x") as console:
        rc=subprocess.run(cmd,cwd=ROOT,stdin=subprocess.DEVNULL,stdout=console,stderr=subprocess.STDOUT).returncode
    elapsed=time.monotonic()-start
    pre.save(work/"terminal.json",dict(native_exit=rc,wall_seconds=elapsed))
    pre.source_check(pins)
    log=(work/"console.log").read_text(errors="replace")
    checked(rc==0 and not re.search(r'^\w+: \*[EF],',log,re.M),"Native projection or prediction failed")
    warnings=sorted(set(re.findall(r'\*W,(\w+)',log)))
    checked(not set(warnings)-{"NODNTW"},f"Unexpected Xcelium warnings: {warnings}")
    results = verify(work,expected,log)
    if mixed:
        import tri_oracle_layer19_mixed_bench
        results.update(tri_oracle_layer19_mixed_bench.verify(work,log))
    return dict(passed=True,native_exit=rc,wall_seconds=elapsed,warnings=warnings,**results,
                paper_matching=False,physical_advancement_allowed=False)


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work",required=True,type=Path)
    parser.add_argument("--mixed-output",action="store_true",
                        help="Continue through 281 live attention and output rows, image POST and public retirement")
    args=parser.parse_args()
    work=args.work.resolve()
    checked(not (pre.CACHE/"pxie1_placement_timing_v1/active_eda_owner.json").exists(),"A remote chip tool owns the slot")
    processes=subprocess.check_output(["docker","top","cadence-ddi","-eo","pid,stat,comm"],text=True)
    checked(not any(r.split()[-1] in {"xrun","xmsim","xmelab","genus","innovus"} and
                    not r.split()[1].startswith("Z") for r in processes.splitlines()[1:]),"Cadence is busy")
    admit_work(work)
    try:
        result=run(work,args.mixed_output)
    except (ValueError,OSError,KeyError,subprocess.SubprocessError) as exc:
        result=dict(passed=False,error=str(exc),paper_matching=False,physical_advancement_allowed=False)
    pre.save(work/"verification.json",result)
    print(json.dumps(result),flush=True)
    return int(not result["passed"])


if __name__=="__main__":
    raise SystemExit(main())
