"""Replay trained layer 19 image query 5 on one real attention/projector/residual fabric.

Register the run before invoking this program on the host. Prefix mode computes
the six causal inputs, using the recorded mask and sizes. Full mode computes all
281 input projections and the frame's mask and sizes in hardware, then executes
the same query. Select a contiguous image interval or all 241 retained image
queries to exercise scratch reuse and row identity without restarting the frame.
Only Xcelium runs inside cadence-ddi.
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
from tri_oracle_retained_image_rows import read_image_rows, write_attention_row, write_image_hex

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


def checked(condition, message):
    if not condition:
        raise ValueError(message)


def replace_one(source, before, after):
    checked(source.count(before) == 1, "Unexpected bench structure: " + before[:100])
    return source.replace(before, after, 1)


def write_bench(work, full, first=0, count=1):
    # Derive the existing upstream scoreboard verbatim except for hierarchy,
    # the shared memory peer, the new completion event and the chosen workload.
    bench = (RTL / (TOP + ".sv")).read_text().replace("dut.", "dut.frame.")
    bench = replace_one(bench, "tri_oracle_retained_frame_attention #(",
                        '`include "' + POST_INCLUDE + '"\n    tri_oracle_retained_frame_output #(')
    bench = replace_one(bench, '    `include "' + POST_INCLUDE + '"',
                        f"    localparam int FIRST_IMAGE_RANK={first}, IMAGE_ROW_COUNT={count};\n" +
                        '    `include "' + POST_INCLUDE + '"')
    # One observed output projection is about 900,000 clocks plus its attention work.
    bench = replace_one(bench, "cycles<200000000", "cycles<200000000+1500000*IMAGE_ROW_COUNT")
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
    bench = replace_one(bench, "        if ($test$plusargs(\"ALL_QUERIES\")) requested_rows=total_tokens;",
                        "        requested_rows=IMAGE_ROW_COUNT;")
    bench = replace_one(bench, "        repeat(requested_rows) begin",
                        "        requested_rows=IMAGE_ROW_COUNT;\n        repeat(requested_rows) begin\n"
                        "            active_rank=5+FIRST_IMAGE_RANK+rows_checked;\n"
                        "            start_post_row();")
    bench = replace_one(bench, "            if(requested_rows>1) active_rank=rows_checked;\n", "")
    bench = replace_one(bench, "            @(negedge clk);row_valid=1;\n`endif",
                        "            @(negedge clk);row_valid=1;\n`else\n"
                        "            prepare_prefix_row();\n            @(negedge clk);row_valid=1;\n`endif")
    bench = replace_one(bench, "        $fclose(trace_fd);$fclose(code_fd);",
                        "        $fclose(post_o_fd);$fclose(post_dot_fd);$fclose(post_raw_fd);$fclose(post_meta_fd);\n"
                        "        $fclose(trace_fd);$fclose(code_fd);")
    if full:
        name = "retained_frame_head_prediction.svh"
        predictor = work / name
        predictor.write_text((RTL / name).read_text().replace("dut.", "dut.frame."))
        bench = replace_one(bench, '"verilog/attention_post/' + name + '"',
                            '"' + str(predictor.relative_to(ROOT)) + '"')
    else:
        bench = replace_one(bench, "(total_tokens==2 && batch_limit==1 && query_position==1)",
                            "(total_tokens==5+FIRST_IMAGE_RANK+IMAGE_ROW_COUNT && batch_limit<=16)")
        start = bench.index('        if(total_tokens==281)$readmemh({row_dir,"/sizes.hex"},sizes);')
        end = bench.index("`endif", start)
        bench = bench[:start] + bench[end:]
        bench = replace_one(bench, "        row_valid=1;\n`endif", "        row_valid=0;\n`endif")
    path = work / (TOP + ".sv")
    path.write_text(bench)
    return path


def pinned(path, digest):
    checked(file_hash(path) == digest, "Input digest differs: " + str(path))


def prepare(work, full, first=0, count=1):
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
    rows, payloads = read_image_rows(first, count, reference)
    first_query = rows[0]["query"]
    row = work / f"query{first_query}"
    heads = (COMPARE / "raw.hex").read_text().splitlines()
    codes = (COMPARE / "codes.hex").read_text().splitlines()
    units = (COMPARE / "units.hex").read_text().splitlines()
    sizes = (CAUSAL / "lookup_gold.hex").read_text().splitlines()
    cfg = (LATE / "cfg.hex").read_text().splitlines()
    checked(heads[5*32:6*32] == (BOUNDARY / "head_context.hex").read_text().splitlines() and
            int(cfg[0], 16) == 0xfd6c64bf and int(units[5],16) == 0x3f8 and
            cfg[3:5] == (BOUNDARY / "config.hex").read_text().splitlines()[1:3], "Trained units/mask differ")
    for info in (rows[:1] if full else rows):
        rank=info["query"]
        write_attention_row(work/f"query{rank}",rank,cfg,heads,codes,units,sizes)
    post_dir=BOUNDARY
    if (first,count)!=(0,1):
        post_dir=work/"image_vectors"
        write_image_hex(post_dir,payloads)
    lines = source_lines(online=full, predict=full)
    bench = write_bench(work, full, first, count)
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
    tokens,batch = (281,16) if full else (5+first+count,min(16,5+first+count))
    args = [f"+FRAME={FRAME}", f"+ROW={row}", f"+TRACE={work/'accepted_headers.bin'}",
            f"+OUTPUT={work/'actual_codes.bin'}", f"+TOKENS={tokens}", f"+BATCH={batch}", "+POSITION=5",
            f"+POST_FIXTURE={post_dir}", f"+O_WEIGHTS={O_WEIGHTS}", f"+PREFIX_FIXTURES={work}"]
    if full:
        args += [f"+MERGE_SOURCE={MERGE}", f"+COMPARISONS={COMPARE}", f"+CAUSAL={CAUSAL}",
                 f"+QUERY_RANK={first_query}",f"+PREDICTOR={PREDICTOR}"]
    return bundle,args,source_hashes,planned_batches(FRAME,tokens,batch)


def verify(work, native, plans, full, first=0, count=1):
    log = (work / "console.log").read_text(errors="replace")
    errors = []
    reference=json.loads((COMPARE/"reference.json").read_bytes())
    rows,payloads=read_image_rows(first,count,reference)
    attention=[reference["rows_detail"][r["query"]] for r in rows]
    completed_rows=re.findall(r'^RETAINED_POST_PASS query=(\d+) rank=(\d+) root=(\d+) O_jobs=(\d+) O_dots=(\d+) O_writes=(\d+) residual_lines=(\d+) metadata=(\d+)$',log,re.M)
    wanted=[(r["query"],r["rank"],r["root"],16,2048,32,128,1) for r in rows]
    if [tuple(map(int,row)) for row in completed_rows]!=wanted:
        errors.append("Ordered POST query/rank/root and projection/residual acknowledgments")
    if native or re.search(r"^\w+: \*[EF],",log,re.M):
        errors.append("Xcelium exit, error or projected-row terminal")
    warnings=sorted(set(re.findall(r'\*W,(\w+)',log)))
    if set(warnings)-{"NODNTW"}:
        errors.append("Unexpected simulator warning")
    total,batch = (281,16) if full else (5+first+count,min(16,5+first+count))
    match = re.findall(r'^RETAINED_FRAME_E2E_PASS tokens=(\d+) batch=(\d+) query=(\d+) raw_dots=(\d+) cache_acks=(\d+) cache_reads=(\d+) sizes=(\d+) contexts=(\d+) codes=(\d+) cycles=(\d+)$',log,re.M)
    if len(match)!=1 or tuple(map(int,match[0][:-1])) != (total,batch,rows[-1]["query"],total*2560,total*40,
                sum(r["cache_reads"] for r in attention),sum(r["pairs"] for r in attention),2048*count,2048*count):
        errors.append("Upstream retained frame coverage")
    if full:
        sized=re.findall(r'^LIVE_SIZE_ROW rank=(\d+) position=(\d+) maps=(\d+) sizes=(\d+) nonunit=(\d+)$', log, re.M)
        wanted_sizes=[(r["rank"],r["original_position"],576,r["pairs"],r["nonunit_sizes"]) for r in attention]
        if [tuple(map(int,item)) for item in sized]!=wanted_sizes:
            errors.append("Per-query live causal size coverage")
        if len(re.findall(r'^RETAINED_HEAD_MASK heads=32 rows=5920 beats=71040 values=473760 reads=[1-9]\d* mask=fd6c64bf$', log, re.M))!=1 or log.splitlines().count(f"RETAINED_HEAD_MASK_RETIRED rows={count}")!=1:
            errors.append("Full trained classifier, merge size or retirement coverage")
    else:
        sized=re.findall(r'^PREFIX_SIZE_ROW rank=(\d+) position=(\d+) sizes=(\d+) nonunit=(\d+)$',log,re.M)
        wanted_sizes=[(r["rank"],r["original_position"],r["pairs"],r["nonunit_sizes"]) for r in attention]
        if [tuple(map(int,item)) for item in sized]!=wanted_sizes:
            errors.append("Per-query supplied causal size responses")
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
    packed=(COMPARE/"codes.hex").read_text().splitlines()[32*rows[0]["query"]:32*(rows[-1]["query"]+1)]
    expected_outputs={"actual_codes.bin":b"".join(bytes.fromhex(word)[::-1] for word in packed),
                      "actual_O_codes.bin":payloads["expected_O_codes"],
                      "actual_O_dots.bin":payloads["expected_O_raw"],
                      "actual_POST_raw.bin":payloads["expected_POST_raw"],
                      "actual_POST_metadata.bin":payloads["expected_POST_metadata"]}
    captures={}
    for name,expected in expected_outputs.items():
        observed=(work/name).read_bytes() if (work/name).is_file() else b""
        captures[name]={"bytes":len(observed),"sha256":hashlib.sha256(observed).hexdigest()}
        if expected!=observed: errors.append(name)
    return {"passed":not errors,"errors":errors,"native_exit":native,"full_frame_prediction":full,
            "query":rows[0]["query"] if count==1 else None,"raw_rank":first if count==1 else None,
            "original_root":rows[0]["root"] if count==1 else None,"first_image_rank":first,"image_rows":count,
            "matched_image_channels":count*2048 if not errors else None,"outputs":captures,"warning_codes":warnings,
            "paper_matching":False,"physical_advancement_allowed":False}


def admit_work(work):
    checked(work.is_relative_to(CACHE) and not work.exists(), "Use a fresh directory under the project cache")
    available=int(re.search(r'^MemAvailable:\s+(\d+)',Path('/proc/meminfo').read_text(),re.M)[1])*1024
    checked(available >= 8<<30 and shutil.disk_usage(CACHE).free>=2<<30,"Insufficient free RAM or disk for a new simulation")
    state=json.loads(subprocess.check_output(["docker","inspect","--format","{{json .}}","cadence-ddi"]))
    checked(state['State']['Running'] and not state['State']['Paused'] and state['Config']['Image']=='cadence-ddi:25.10.000-patched',"Project Cadence container unavailable")
    work.mkdir(parents=True)


def execute(work, bundle, args_sim, sources, plans):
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
    return code, wall


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work",type=Path,required=True)
    mode=parser.add_mutually_exclusive_group()
    mode.add_argument("--full",action="store_true",help="Project all 281 tokens and compute head prediction and sizes before processing query 5")
    mode.add_argument("--all-images",action="store_true",help="Compute all 241 image rows after projecting and classifying one full frame")
    mode.add_argument("--image-rows",type=int,nargs=2,metavar=("FIRST","COUNT"),help="Compute consecutive zero-based image ranks on one full frame")
    mode.add_argument("--prefix-image-rows",type=int,nargs=2,metavar=("FIRST","COUNT"),
                      help="Compute consecutive image ranks on the causal input prefix using recorded head mask and sizes")
    args=parser.parse_args()
    first,count=(0,241) if args.all_images else (args.image_rows or args.prefix_image_rows or (0,1))
    if not 0 <= first < first+count <= 241:
        parser.error("Select one or more consecutive image ranks within 0..240")
    full=bool(args.full or args.image_rows or args.all_images)
    work=args.work.resolve()
    admit_work(work)
    bundle, args_sim, sources, plans=prepare(work,full,first,count)
    code,wall=execute(work,bundle,args_sim,sources,plans)
    result=verify(work,code,plans,full,first,count)
    result["wall_seconds"]=wall
    (work/"verification.json").write_text(json.dumps(result,indent=2)+"\n")
    print(json.dumps(result),flush=True)
    return 0 if result["passed"] else 1


if __name__=="__main__":
    raise SystemExit(main())
