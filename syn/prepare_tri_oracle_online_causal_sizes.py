"""Make comparison values for the online merge-to-key-size hardware test."""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path
import runpy
import struct
from tempfile import TemporaryDirectory

from prepare_tri_oracle_qkv_cache_path_fixture import FRAME, ROOT, closed

REFERENCE = FRAME/"all_query_attention_reference_v1"
SOURCE = FRAME/"current_native_attention_v1/fixture"
FIXED = FRAME/"current_integer_attention_fixed_scales_v2"
REF_HASH = "cc17c5bd4a58d208c23227608d9cd105d77b76bb4fcbf416dace1964cf1fd2dd"
TOKENS, WIDTH, HEAD = 281, 64, 6
USED_RANKS = (150,280)


def prepare(out):
    out=out.resolve()
    if out.exists() or not out.is_relative_to(ROOT/".cache"):
        raise ValueError("Select a new project cache directory")
    reference=json.loads(closed(REFERENCE/"fixture_v1.json", REF_HASH)[0])
    def raw(path):
        return closed(path,reference["source_sha256"][str(path)])[0]
    info=json.loads(raw(SOURCE/"source_metadata.json"))
    trace=json.loads(raw(FRAME/"current_merger_sign_capture_v2/merger_trace.json"))
    fixed=json.loads(raw(FIXED/"receipt.json"))
    positions=info["positions"]
    origins=trace[19]["origins"]
    start=info["image_start"]
    roots=sorted(set(origins))
    if positions!=[*range(start),*(start+r for r in roots),*range(start+576,positions[-1]+1)]:
        raise ValueError("Compact rank and original representative do not align")
    source_hex = {name:closed(SOURCE/name)[0] for name in ("signs.hex","map.hex","sign_counts.hex")}
    if (source_hex["signs.hex"].decode().splitlines()!=[v for row in trace for _,v in row["signs"]]
        or [int(v,16) for v in source_hex["map.hex"].splitlines()]!=[o for row in trace for o in row["origins"]]
        or [int(v,16) for v in source_hex["sign_counts.hex"].splitlines()]!=[len(row["signs"]) for row in trace]):
        raise ValueError("Sign stream or scoreboard differs from independently pinned merger trace")
    projected=memoryview(raw(FIXED/"data/projected.bin")).cast("b")
    probs=raw(FIXED/"data/attention_probabilities.bin")
    math_path=REFERENCE/"attention_math_v1.py"
    raw(math_path)
    math=runpy.run_path(str(math_path))
    ref_sizes=closed(REFERENCE/"sizes.hex",reference["output_sha256"]["sizes.hex"]["sha256"])[0].splitlines()
    key_path=REFERENCE/"key.hex"
    keys=closed(key_path,reference["output_sha256"]["key.hex"]["sha256"])[0].splitlines()
    if fixed["head_classifiers"][HEAD]["streaming"] or len(keys)!=4*TOKENS:
        raise ValueError("The exercised head must retrieve the full visible prefix")
    for slot in range(TOKENS):
        k_offset=((32+HEAD//8)*TOKENS+slot)*WIDTH
        if int(keys[(HEAD//8)*TOKENS+slot],16)!=int.from_bytes(projected[k_offset:k_offset+WIDTH].tobytes(),"little"):
            raise ValueError("Frozen key bytes changed")
    out.parent.mkdir(exist_ok=True,parents=True)
    with TemporaryDirectory(dir=out.parent) as temp:
        stage=Path(temp)
        (stage/"positions.hex").write_text("".join(f"{p:03x}\n" for p in positions))
        changed={}
        nonunit=0
        with (stage/"lookup_gold.hex").open("x") as size_gold, (stage/"softmax_gold.hex").open("x") as softmax_gold:
            for rank,position in enumerate(positions):
                end=max(0,min(576,position-start+1))
                counts=Counter(origins[:end])
                sizes=[counts[p-start] if start<=p<start+576 else 1 for p in positions[:rank+1]]
                if any(s<=0 or s!=int(ref_sizes[rank*TOKENS+k],16) for k,s in enumerate(sizes)):
                    raise ValueError("Original-axis prefix disagrees with frozen all-query fixture")
                size_gold.writelines(f"{v:03x}\n" for v in sizes)
                nonunit+=sum(n>1 for n in sizes)
                if rank not in USED_RANKS: continue
                q_offset=(HEAD*TOKENS+rank)*WIDTH
                q=projected[q_offset:q_offset+WIDTH]
                scores=[]
                for slot in range(rank+1):
                    k_offset=((32+HEAD//8)*TOKENS+slot)*WIDTH
                    dot=sum(a*b for a,b in zip(q,projected[k_offset:k_offset+WIDTH]))
                    scores.append(math["score_code"](dot,fixed["head_classifiers"][HEAD]["score_shift"]))
                expected=math["probability_codes"](scores,sizes)
                gold=struct.unpack_from(f"<{rank+1}H",probs,2*(HEAD*TOKENS+rank)*TOKENS)
                if expected!=list(gold): raise ValueError("Causal probabilities differ from saved trained head")
                full_counts=Counter(origins)
                global_sizes=[full_counts[p-start] if start<=p<start+576 else 1 for p in positions[:rank+1]]
                changed[rank]=dict(keys_changed_using_final_counts=sum(a!=b for a,b in zip(sizes,global_sizes)),
                                   probabilities_changed_using_final_counts=sum(a!=b for a,b in zip(expected,math["probability_codes"](scores,global_sizes))))
                softmax_gold.writelines(f"{s&65535:04x}{p:04x}\n" for s,p in zip(scores,expected))
        if not changed[150]["probabilities_changed_using_final_counts"] or changed[280]["keys_changed_using_final_counts"]:
            raise ValueError("Missing causal discriminator")
        manifest=dict(layer=19, head=HEAD, image_start=start, roots=len(roots), layers=20, image_signs=sum(len(r["signs"]) for r in trace[:20]),
                      map_entries=20*576, visible_key_checks=TOKENS*(TOKENS+1)//2, nonunit_visible_key_checks=nonunit,
                      softmax_queries=USED_RANKS, causal_control=changed, reference_sha256=REF_HASH,
                      source_hex_sha256={name:hashlib.sha256(value).hexdigest() for name,value in source_hex.items()},
                      key_sha256=reference["output_sha256"]["key.hex"]["sha256"], native_executed=False,
                      artifact_sha256={p.name:hashlib.sha256(p.read_bytes()).hexdigest() for p in stage.iterdir()})
        (stage/"causal_sizes.json").write_text(json.dumps(manifest,indent=2)+"\n")
        stage.rename(out)
    print(json.dumps(manifest["causal_control"]))


if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out",required=True,type=Path)
    prepare(parser.parse_args().out)
