"""Replay trained layer 19 image query 5 on one real attention/projector/residual fabric.

Register the run before invoking this program on the host. Prefix mode computes
the six causal inputs, using the recorded mask and sizes. Full mode computes all
281 input projections and the frame's mask and sizes in hardware, then executes
the same query. Only Xcelium runs inside cadence-ddi.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import time

from run_tri_oracle_retained_frame_attention import (
    ALL_ROWS_SHA, CAUSAL_FILES, MERGE_FILES, PREDICTOR_FILES, TOP,
    planned_batches, selected_inputs, source_lines,
)
from tri_oracle_attention_xcelium import ROOT, file_hash

CACHE = ROOT / ".cache"
RTL = ROOT / "verilog/attention_post"
FRAME = CACHE / "full281_native_v1/fixture"
LATE = CACHE / "broker_context_integration/late_v1"
BOUNDARY = CACHE / "attention_post_output_v1/image_raw_boundary_v2"
COMPARE = CACHE / "causal_all_rows_v1/fixture"
CAUSAL = CACHE / "attention_post_online_causal_sizes_v1"
MODEL = CACHE / "late_clipping_20261121/frame_integration"
O_WEIGHTS = MODEL / "context_output_projection_fixture_v1/output_weights.hex"
MERGE = MODEL / "current_native_attention_v1/fixture"
PREDICTOR = MODEL / "head_prediction_array_connection_v1/reference"
POST_INCLUDE = "verilog/attention_post/retained_frame_output_query5.svh"
TARGET = "RETAINED_POST_PASS query=5 rank=0 root=0 O_jobs=16 O_dots=2048 O_writes=32 residual_lines=128 metadata=1"


def checked(condition, message):
    if not condition:
        raise ValueError(message)


def replace_one(source, before, after):
    checked(source.count(before) == 1, "Unexpected bench structure: " + before[:100])
    return source.replace(before, after, 1)


def write_bench(work, full):
    # Derive the existing upstream scoreboard verbatim except for hierarchy,
    # the shared memory peer, the new completion event and the chosen workload.
    bench = (RTL / (TOP + ".sv")).read_text().replace("dut.", "dut.frame.")
    bench = replace_one(bench, "tri_oracle_retained_frame_attention #(",
                        '`include "' + POST_INCLUDE + '"\n    tri_oracle_retained_frame_output #(')
    bench = replace_one(bench, "EPOCH=16'h03e2", "EPOCH=16'h42f1")
    start = bench.index("    assign wr_req_ready=!writing")
    end = bench.index("    always @(posedge clk)", start)
    bench = bench[:start] + """    assign wr_req_ready=post_owned ? !post_writing&&!post_reply&&cycles%5!=1 : !writing&&!write_reply;
    assign wr_data_ready=post_owned ? post_writing&&cycles%7!=2 : writing&&cycles%4!=0;
    assign wr_rsp_valid=post_owned ? post_reply&&ack_delay==0 : write_reply;
    assign wr_error=0;
    assign rd_req_ready=post_owned ? !post_reading&&cycles%6!=2 : !reading;
    assign rd_rsp_valid=post_owned ? post_reading : reading;
    assign rd_data=post_owned ? (post_reading ? post_read_word(post_rbase+64'(post_rbeat)*8):0) :
                   scratch_memory[scratch_read_base+scratch_read_beat];
    assign rd_last=post_owned ? post_rbeat==post_rlen-1 : scratch_read_beat==scratch_read_len-1;
    assign rd_error=0;

""" + bench[end:]
    for channel in ["wr_req_valid && wr_req_ready", "wr_data_valid && wr_data_ready",
                    "wr_rsp_valid && wr_rsp_ready", "rd_req_valid && rd_req_ready",
                    "rd_rsp_valid && rd_rsp_ready"]:
        bench = replace_one(bench, f"if({channel})begin", f"if(!post_owned && {channel})begin")
    start = bench.index("    task automatic finish_row;")
    end = bench.index("    endtask", start) + len("    endtask")
    bench = bench[:start] + bench[end:]
    bench = replace_one(bench, "            finish_row();", "            finish_post_row();")
    bench = replace_one(bench, "        repeat(5)@(negedge clk);rst_n=1;",
                        "        load_post_vectors();\n        repeat(5)@(negedge clk);rst_n=1;")
    if full:
        name = "retained_frame_head_prediction.svh"
        predictor = work / name
        predictor.write_text((RTL / name).read_text().replace("dut.", "dut.frame."))
        bench = replace_one(bench, '"verilog/attention_post/' + name + '"',
                            '"' + str(predictor.relative_to(ROOT)) + '"')
    else:
        bench = replace_one(bench, "(total_tokens==2 && batch_limit==1 && query_position==1)",
                            "(total_tokens==6 && batch_limit==6 && query_position==5)")
        bench = replace_one(bench, 'else for(int k=0;k<SLOTS;k++)sizes[k]=1;',
                            'else $readmemh({row_dir,"/sizes.hex"},sizes,0,total_tokens-1);')
    path = work / (TOP + ".sv")
    path.write_text(bench)
    return path


def pinned(path, digest):
    checked(file_hash(path) == digest, "Input digest differs: " + str(path))


def as_bytes(path, width):
    return b"".join(int(x, 16).to_bytes(width, "little") for x in path.read_text().splitlines())


def prepare(work, full):
    selected_inputs(FRAME, LATE, 281)
    pinned(COMPARE / "reference.json", ALL_ROWS_SHA)
    reference = json.loads((COMPARE / "reference.json").read_bytes())
    for name in ("codes.hex", "raw.hex", "units.hex"):
        pinned(COMPARE / name, reference["artifact_sha256"][name])
    pinned(BOUNDARY / "boundary.json", "5646ad9b97a77acac236e88830f3e236f7d1ec8ccbb3dda869af5aa88794d105")
    for name, record in json.loads((BOUNDARY / "boundary.json").read_bytes())["artifacts"].items():
        pinned(BOUNDARY / name, record["sha256"])
    pinned(O_WEIGHTS, "4e5a28d23be95b5a6f68da20ee2b261678ec2e895fb108cc887b930a782d647b")
    for directory, files in [(CAUSAL, CAUSAL_FILES)] + ([(MERGE, MERGE_FILES), (PREDICTOR, PREDICTOR_FILES)] if full else []):
        for name, digest in files.items():
            pinned(directory / name, digest)
    refrow = reference["rows_detail"][5]
    checked((refrow["original_position"], refrow["pairs"], refrow["cache_reads"], refrow["nonunit_sizes"]) ==
            (5, 192, 416, 0), "Trained query coordinates changed")
    row = work / "query5"
    row.mkdir()
    heads = (COMPARE / "raw.hex").read_text().splitlines()[5*32:6*32]
    checked(heads == (BOUNDARY / "head_context.hex").read_text().splitlines(), "Independent trained row heads differ")
    (row / "trained32_gold.hex").write_text("\n".join(heads) + "\n")
    packed = (COMPARE / "codes.hex").read_text().splitlines()[5*32:6*32]
    codes = b"".join(bytes.fromhex(head)[::-1] for head in packed)
    (row / "codes.hex").write_text("".join(f"{b:02x}\n" for b in codes))
    cfg = (LATE / "cfg.hex").read_text().splitlines()
    unit = (COMPARE / "units.hex").read_text().splitlines()[5]
    checked(int(cfg[0], 16)==0xfd6c64bf and int(unit,16)==0x3f8 and
            cfg[3:5] == (BOUNDARY / "config.hex").read_text().splitlines()[1:3], "Trained units/mask differ")
    (row / "cfg.hex").write_text("\n".join(cfg[:5]+[unit])+"\n")
    sizes = (CAUSAL / "lookup_gold.hex").read_text().splitlines()[15:21]
    checked(len(sizes)==6 and all(int(x,16)==1 for x in sizes), "Causal prefix sizes differ")
    (row / "sizes.hex").write_text("\n".join(sizes)+"\n")
    lines = source_lines(online=full, predict=full)
    bench = write_bench(work, full)
    paths = ["verilog/attention_post/tri_oracle_spool_output_projection_v1.sv",
             "verilog/retained_frame_ff/raw32_residual_packages_v1.sv",
             "verilog/attention_post/tri_oracle_attention_raw_row_publisher_v1.sv",
             "verilog/attention_post/tri_oracle_attention_output_row_v1.sv",
             "verilog/attention_post/tri_oracle_retained_frame_output.sv", str(bench.relative_to(ROOT))]
    lines[-1:] = ['`include "' + path + '"' for path in paths]
    bundle = work / "sources.sv"
    bundle.write_text("\n".join(lines)+"\n")
    sources = re.findall(r'^`include "([^"]+)"$',bundle.read_text(), re.M) + [POST_INCLUDE]
    if full:
        sources += [str((work/"retained_frame_head_prediction.svh").relative_to(ROOT)),
                    "verilog/attention_post/retained_frame_attention_online_sizes.svh"]
    source_hashes = {name:file_hash(ROOT/name) for name in sources}
    checked(len(source_hashes)==len(sources), "Duplicate compile source")
    tokens,batch = (281,16) if full else (6,6)
    args = [f"+FRAME={FRAME}", f"+ROW={row}", f"+TRACE={work/'accepted_headers.bin'}",
            f"+OUTPUT={work/'actual_codes.bin'}", f"+TOKENS={tokens}", f"+BATCH={batch}", "+POSITION=5",
            f"+POST_FIXTURE={BOUNDARY}", f"+O_WEIGHTS={O_WEIGHTS}"]
    if full:
        args += [f"+MERGE_SOURCE={MERGE}", f"+COMPARISONS={COMPARE}", f"+CAUSAL={CAUSAL}",
                 "+QUERY_RANK=5",f"+PREDICTOR={PREDICTOR}"]
    return bundle,args,source_hashes,planned_batches(FRAME,tokens,batch)


def verify(work, native, plans, full):
    log = (work / "console.log").read_text(errors="replace")
    errors = []
    if native or log.splitlines().count(TARGET)!=1 or re.search(r"^\w+: \*[EF],",log,re.M):
        errors.append("Xcelium exit, error or projected-row terminal")
    warnings=sorted(set(re.findall(r'\*W,(\w+)',log)))
    if set(warnings)-{"NODNTW"}:
        errors.append("Unexpected simulator warning")
    total,batch = (281,16) if full else (6,6)
    match = re.findall(r'^RETAINED_FRAME_E2E_PASS tokens=(\d+) batch=(\d+) query=(\d+) raw_dots=(\d+) cache_acks=(\d+) cache_reads=(\d+) sizes=(\d+) contexts=(\d+) codes=(\d+) cycles=(\d+)$',log,re.M)
    if len(match)!=1 or tuple(map(int,match[0][:-1])) != (total,batch,5,total*2560,total*40,416,192,2048,2048):
        errors.append("Upstream retained frame coverage")
    if full:
        if len(re.findall(r'^RETAINED_HEAD_MASK heads=32 rows=5920 beats=71040 values=473760 reads=[1-9]\d* mask=fd6c64bf$', log, re.M))!=1 or log.splitlines().count("RETAINED_HEAD_MASK_RETIRED rows=1")!=1 or log.splitlines().count("LIVE_SIZE_ROW rank=5 position=5 maps=576 sizes=192 nonunit=0")!=1:
            errors.append("Full trained classifier, merge size or retirement coverage")
    source = work / "accepted_headers.bin"
    if source.is_file():
        with source.open("rb") as stream:
            for p in plans:
                n = 9*p["traffic"]["counts"]["total"]["headers"]
                blob = stream.read(n)
                if len(blob)!=n or hashlib.sha256(blob).hexdigest()!=p["traffic"]["ordered_header_sha256"]:
                    errors.append(f"Operand trace for batch {p['first']}")
            if stream.read(1):
                errors.append("Surplus operand headers")
    else:
        errors.append("Missing operand trace")
    captures={}
    for name,path,width in [("actual_codes.bin",work/"query5/codes.hex",1),
                            ("actual_O_codes.bin",BOUNDARY/"expected_O_codes.hex",1),
                            ("actual_O_dots.bin",BOUNDARY/"expected_O_raw.hex",4),
                            ("actual_POST_raw.bin",BOUNDARY/"expected_POST_raw.hex",4),
                            ("actual_POST_metadata.bin",BOUNDARY/"expected_POST_metadata.hex",16)]:
        expected=as_bytes(path,width)
        observed=(work/name).read_bytes() if (work/name).is_file() else b""
        captures[name]={"bytes":len(observed),"sha256":hashlib.sha256(observed).hexdigest()}
        if expected!=observed: errors.append(name)
    return {"passed":not errors,"errors":errors,"native_exit":native,"full_frame_prediction":full,
            "query":5,"raw_rank":0,"original_root":0,"outputs":captures,"warning_codes":warnings,
            "paper_matching":False,"physical_advancement_allowed":False}


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work",type=Path,required=True)
    parser.add_argument("--full",action="store_true",help="Project all 281 tokens and compute head prediction and sizes before processing query 5")
    args=parser.parse_args()
    work=args.work.resolve()
    checked(work.is_relative_to(CACHE) and not work.exists(), "Use a fresh directory under the project cache")
    available=int(re.search(r'^MemAvailable:\s+(\d+)',Path('/proc/meminfo').read_text(),re.M)[1])*1024
    checked(available >= 8<<30 and shutil.disk_usage(CACHE).free>=2<<30,"Insufficient free RAM or disk for a new simulation")
    state=json.loads(subprocess.check_output(["docker","inspect","--format","{{json .}}","cadence-ddi"]))
    checked(state['State']['Running'] and not state['State']['Paused'] and state['Config']['Image']=='cadence-ddi:25.10.000-patched',"Project Cadence container unavailable")
    work.mkdir(parents=True)
    bundle, args_sim, sources, plans=prepare(work,args.full)
    scratch=work/"scratch";scratch.mkdir()
    cmd=["docker","exec","-u",f"{os.getuid()}:{os.getgid()}","-w",str(work)]
    for key in ("TMP","TMPDIR","TEMP","CDS_TMP_DIR","XDG_CACHE_HOME"):
        cmd+=["-e",f"{key}={scratch}"]
    cmd+=["cadence-ddi","timeout","-k","30","172800","prlimit","--as=15032385536","--",
          "/opt/cadence/bin/xrun","-64bit","-sv","-notimingchecks","-xmerror","RECOME","-xmerror","CUVDSI",
          "-xmerror","CUVDSO","-incdir",str(ROOT),"-top",TOP,str(bundle),*args_sim]
    (work/"command.json").write_text(json.dumps({"argv":cmd,"sources":sources,"planned_batches":plans},indent=2)+"\n")
    start=time.monotonic()
    with (work/"console.log").open("x") as out:
        code=subprocess.run(cmd,cwd=ROOT,stdout=out,stderr=subprocess.STDOUT).returncode
    wall=time.monotonic()-start
    result=verify(work,code,plans,args.full)
    result["wall_seconds"]=wall
    (work/"verification.json").write_text(json.dumps(result,indent=2)+"\n")
    print(json.dumps(result),flush=True)
    return 0 if result["passed"] else 1


if __name__=="__main__":
    raise SystemExit(main())
