"""Run the trained layer-19 image PRE path in Xcelium; check each accepted memory result.

Register the experiment before running this host program. Large receipts stay
under the specified fresh project .cache directory. An isolated passing PRE
run establishes only the 241 trained image rows at this layer.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import time

from run_tri_oracle_retained_frame_attention import MERGE_FILES
from run_tri_oracle_retained_output_query5 import CACHE, MERGE, ROOT, admit_work, checked
from tri_oracle_retained_image_post_sources import image_post_sources

TOP = "tri_oracle_layer19_native_pre_tb"
PRE = CACHE / "layer19_pre_attention_binding_v1/fixture"
PRE_SHA = "f9b3434a785d16c8e60060207a3f5900d5eb3f92d311ed8e8612aae89594330d"
NATIVE_INFO_SHA = "08682291450cf44341456344632c25489d5ed83f53fc03308e6c5f6653bd7c7e"
TRACE = MERGE.parents[1] / "current_merger_sign_capture_v2/merger_trace.json"
TAG = 0x19000000
EPOCH = 0x42f1
COMPACT = 0x10002800
ROWS, CHANNELS, GRID, LAYER = 241, 2048, 576, 19


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream,"sha256").hexdigest()


def relative(path):
    return str(path.relative_to(ROOT))


def read_json(path):
    return json.loads(path.read_bytes())


def save(path, record):
    with path.open("x") as stream:
        json.dump(record,stream,indent=2)
        stream.write("\n")


def source_check(pins):
    for path, expected in pins.items():
        checked(digest(ROOT/path) == expected, "Changed source or fixture: " + path)


def trained_data():
    checked(digest(PRE/"result.json") == PRE_SHA, "Layer-19 PRE fixture changed")
    info = read_json(PRE/"result.json")
    checked((info["layer"],info["epoch"],info["image_start"],info["prior_roots"],
             info["checked_image_lanes"]) == (LAYER,EPOCH,5,ROWS,ROWS*CHANNELS) and
            info["compatible_image_qkv_and_map"] and info["all_signs_match"] and not info["data_differences"],
            "Unqualified input fixture")
    pins = dict(info["sources"])
    pins[relative(PRE/"result.json")] = PRE_SHA
    pins.update({relative(PRE/n):h for n,h in info["artifacts"].items()})
    pins.update({relative(MERGE/n):h for n,h in MERGE_FILES.items()})
    pins[relative(MERGE/"source_metadata.json")] = NATIVE_INFO_SHA
    source_check(pins)
    native = read_json(MERGE/"source_metadata.json")
    histories = read_json(TRACE)
    checked(pins[relative(TRACE)] == native["merger_trace_sha256"] and
            (len(histories),native["sign_vectors"],native["map_entries"]) == (22,5764,22*GRID),
            "Unexpected identity or extent of the trained merger history")
    flat_maps = [int(x,16) for x in (MERGE/"map.hex").read_text().split()]
    flat_signs = (MERGE/"signs.hex").read_text().lower().split()
    counts = [int(x,16) for x in (MERGE/"sign_counts.hex").read_text().split()]
    retained = list(range(GRID))
    sign_offset = 0
    checked(len(flat_maps) == 22*GRID and len(flat_signs) == sum(counts) == 5764 and len(counts) == 22,
            "Wrong merger memory extents")
    for layer, history in enumerate(histories):
        maps = history["origins"]
        ordered = history["signs"]
        checked(history["layer"] == layer and maps == flat_maps[layer*GRID:(layer+1)*GRID],
                f"Trained merger map disagrees at layer {layer}")
        checked(len(ordered) == counts[layer] == len(retained) and [p[0] for p in ordered] == retained and
                [p[1] for p in ordered] == flat_signs[sign_offset:sign_offset+counts[layer]],
                f"Trained sign values, indices or ordering disagree at layer {layer}")
        sign_offset += counts[layer]
        retained = [index for index,value in enumerate(maps) if index == value]
    for layer, filename in [(18,"prior_origin_map_u16.bin"),(19,"expected_pre_origin_map_u16.bin")]:
        captured = struct.unpack("<576H",(PRE/filename).read_bytes())
        checked(tuple(histories[layer]["origins"]) == captured, f"PRE fixture map does not match layer {layer}")
    roots = [i for i,x in enumerate(histories[LAYER]["origins"]) if i == x]
    units = struct.unpack("<241h",(PRE/"expected_pre_input_order_units_i16.bin").read_bytes())
    codes = (PRE/"expected_pre_input_order_codes_i8.bin").read_bytes()
    checked(len(roots) == ROWS and len(codes) == ROWS*CHANNELS, "Wrong PRE reference geometry")
    descriptors = [(2<<61) | ((unit&511)<<52) | (i<<42) | (root<<32) | (TAG+i)
                   for i,(unit,root) in enumerate(zip(units,roots))]
    sign_layers = [layer for layer,n in enumerate(counts[:LAYER+1]) for _ in range(n)]
    return pins,flat_maps[:(LAYER+1)*GRID],sign_layers,codes,descriptors


def hexword(token, digits):
    checked(re.fullmatch(r"[0-9a-fA-F]{"+str(digits)+"}",token) is not None,
            f"Invalid {digits}-digit hexadecimal word: {token[:30]}")
    return int(token,16)


def verify_journal(path, maps, signs, codes, descriptors):
    observed = bytearray(len(codes))
    vector_lines, written, readback = set(),{},{}
    map_count = sign_count = 0
    done = None
    with path.open() as stream:
        for line_no,line in enumerate(stream,1):
            fields = line.split()
            try:
                checked(fields and done is None,"Journal data after final receipt or empty record")
                event, *parts = fields
                if event == "MAP":
                    layer,index,origin = map(int,parts)
                    checked(map_count < len(maps) and (layer,index) == divmod(map_count,GRID) and
                            origin == maps[map_count],"Accepted map entry differs")
                    map_count += 1
                elif event == "SIGN":
                    layer,flat_index = map(int,parts)
                    checked(sign_count < len(signs) and (layer,flat_index) == (signs[sign_count],sign_count),
                            "Unexpected trained sign handshake")
                    sign_count += 1
                elif event == "VECTOR":
                    address,word = parts
                    offset = hexword(address,16)-COMPACT
                    data = hexword(word,128).to_bytes(64,"little")
                    checked(0<=offset<=len(codes)-64 and offset%64 == 0 and offset not in vector_lines and
                            data == codes[offset:offset+64],"Duplicate, misplaced or incorrect compact vector line")
                    observed[offset:offset+64] = data
                    vector_lines.add(offset)
                elif event in ("DESC","READBACK"):
                    rank,word = parts
                    rank = int(rank)
                    value = hexword(word,16)
                    dest = written if event == "DESC" else readback
                    checked(0<=rank<ROWS and rank not in dest and value == descriptors[rank],
                            "Duplicate or incorrect physical row descriptor")
                    if event == "READBACK":
                        checked(len(vector_lines) == len(codes)//64 and len(written) == ROWS and written[rank] == value,
                                "Readback did not follow every committed row")
                    dest[rank] = value
                elif event == "DONE":
                    tag,layer,epoch,inputs,kept,cycles,vector_acks,descriptor_acks = parts
                    done = int(cycles)
                    checked(done>0 and (int(tag,16),int(layer),int(epoch,16),int(inputs),int(kept),
                            int(vector_acks),int(descriptor_acks)) == (TAG,LAYER,EPOCH,ROWS,ROWS,len(codes)//64,ROWS),
                            "Public PRE completion identity or acknowledgment counts differ")
                else:
                    raise ValueError("Unknown event " + event)
            except (IndexError,ValueError,OverflowError) as error:
                raise ValueError(f"Journal line {line_no}: {error}") from error
    checked(done is not None and map_count == len(maps) and sign_count == len(signs) and
            len(vector_lines) == len(codes)//64 and observed == codes and
            len(written) == len(readback) == ROWS,"Incomplete physical PRE execution")
    raw_desc = b"".join(readback[i].to_bytes(8,"little") for i in range(ROWS))
    return {"cycles_to_public_done":done,"map_events":map_count,"sign_events":sign_count,
            "vector_acknowledgments":len(vector_lines),"matched_image_lanes":len(observed),
            "matched_descriptor_writes":len(written),"matched_physical_descriptor_readbacks":len(readback),
            "compact_sha256":hashlib.sha256(observed).hexdigest(),
            "descriptor_readback_sha256":hashlib.sha256(raw_desc).hexdigest(),"journal_sha256":digest(path)}


def run(work):
    pins,maps,signs,codes,descriptors = trained_data()
    lines = image_post_sources()+['`include "verilog/attention_post/'+TOP+'.sv"']
    for module in ("27_tri_oracle_compute_fabric.sv","37_cluster.sv","42_wrappers.sv","43_cluster_adapter.sv"):
        original = '`include "verilog/native_shared_array/'+module+'"'
        persistent = '`include "verilog/native_persistent_reset/'+module+'"'
        checked(lines.count(original)==1 and persistent not in lines,"Unexpected persistent fabric source: "+module)
        lines[lines.index(original)] = persistent
    source = work/"sources.sv"
    source.write_text("\n".join(lines)+"\n")
    names = re.findall(r'^`include "([^"]+)"$',source.read_text(),re.M)
    checked(len(names) == len(set(names)), "Duplicate simulator source")
    for path in [*(ROOT/n for n in names),source,Path(__file__).resolve(),
                 ROOT/"syn/tri_oracle_retained_image_post_sources.py",ROOT/"syn/run_tri_oracle_retained_frame_attention.py",
                 ROOT/"verilog/live_native_all_query_attention_frame/shared_sources.sv"]:
        pins[relative(path)] = digest(path)
    scratch = work/"scratch"
    scratch.mkdir()
    journal = work/"pre.journal"
    cmd = ["docker","exec","-u",f"{os.getuid()}:{os.getgid()}","-w",str(work)]
    for key in ("TMP","TMPDIR","TEMP","CDS_TMP_DIR","XDG_CACHE_HOME"):
        cmd += ["-e",key+"="+str(scratch)]
    cmd += ["cadence-ddi","timeout","-k","30","86400","prlimit","--as="+str(14<<30),"--","/opt/cadence/bin/xrun",
            "-64bit","-sv","-notimingchecks","-xmerror","RECOME","-xmerror","CUVDSI","-xmerror","CUVDSO",
            "-incdir",str(ROOT),"-top",TOP,str(source),"+PRE="+str(PRE),"+MERGE="+str(MERGE),"+JOURNAL="+str(journal)]
    save(work/"command.json",{"argv":cmd,"sources_and_inputs":pins})
    start = time.monotonic()
    with (work/"console.log").open("x") as stream:
        native = subprocess.run(cmd,cwd=ROOT,stdin=subprocess.DEVNULL,stdout=stream,stderr=subprocess.STDOUT).returncode
    wall = time.monotonic()-start
    save(work/"terminal.json",{"native_exit":native,"wall_seconds":wall})
    source_check(pins)
    log = (work/"console.log").read_text(errors="replace")
    warnings = sorted(set(re.findall(r'\*W,(\w+)',log)))
    checked(native == 0 and not re.search(r'^\w+: \*[EF],',log,re.M),"Xcelium failed; see console.log")
    checked(not set(warnings)-{"NODNTW"},f"Unexpected Xcelium warnings: {warnings}")
    result = verify_journal(journal,maps,signs,codes,descriptors)
    markers = re.findall(r"^LAYER19_NATIVE_PRE_PASS cycles=(\d+)$",log,re.M)
    checked(markers == [str(result["cycles_to_public_done"])],"Missing, duplicate or incorrect public PRE terminal")
    return {**result,"passed":True,"layer":LAYER,"epoch":EPOCH,"scope":"layer19_trained_images_pre",
            "native_exit":native,"wall_seconds":wall,"warning_codes":warnings,"paper_matching":False,
            "physical_advancement_allowed":False}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work",required=True,type=Path)
    work = parser.parse_args().work.resolve()
    checked(not (CACHE/"pxie1_placement_timing_v1/active_eda_owner.json").exists(),"A remote chip-tool job owns the EDA slot")
    jobs = subprocess.check_output(["docker","top","cadence-ddi","-eo","pid,stat,comm"],text=True)
    checked(not any(r.split()[-1] in {"xrun","xmsim","xmelab","genus","innovus"} and
                    not r.split()[1].startswith("Z") for r in jobs.splitlines()[1:]),"Cadence container is busy")
    admit_work(work)
    try:
        result = run(work)
    except (ValueError,OSError,KeyError,subprocess.SubprocessError) as error:
        result = {"passed":False,"error":str(error),"paper_matching":False,"physical_advancement_allowed":False}
    save(work/"verification.json",result)
    print(json.dumps(result),flush=True)
    return int(not result["passed"])


if __name__ == "__main__":
    raise SystemExit(main())
