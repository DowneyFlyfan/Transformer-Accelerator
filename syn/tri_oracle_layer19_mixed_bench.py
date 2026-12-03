"""Extend only the optional public PRE-to-POST simulation with its live memory peer."""
from pathlib import Path
import json
import re

import run_tri_oracle_layer19_native_pre as pre
from run_tri_oracle_layer19_pre_first_qkv import replace
from run_tri_oracle_retained_output_query5 import ALL_ROWS_SHA, CAUSAL, CAUSAL_FILES, COMPARE, checked
from run_tri_oracle_text_residual_publisher import write_words
import tri_oracle_mixed_post_fixture as fixture
import tri_oracle_retained_frame_traffic as traffic


PEER = "verilog/attention_post/layer19_mixed_output.svh"
METER = "verilog/attention_post/retained_frame_traffic_meter.sv"


def prepare(work, bench, bundle, pins):
    directory = work / "mixed_fixture"
    manifest = fixture.prepare(directory)
    (work / "mixed_actual").mkdir()
    for source, native in [("source_image_raw.bin", "pre_image_raw32.bin"),
                           ("source_image_metadata.bin", "pre_metadata.bin")]:
        checked(pre.digest(pre.PRE / native) == manifest["inputs"][source],
                "Original residual is not the same physical input as native PRE: " + source)
    for name in ("source_o_weights", "post_gain24", "source_text_s35"):
        write_words(directory / (name + ".hex"), (directory / (name + ".bin")).read_bytes())
    checked(pre.digest(directory / "source_o_weights.hex")
            == "4e5a28d23be95b5a6f68da20ee2b261678ec2e895fb108cc887b930a782d647b",
            "Trained O weights differ from verified native addressing")
    fields = ("score_shifts", "value_exponents", "weight_units", "output_units")
    values = [int((directory / (name + ".hex")).read_text(), 16) for name in fields]
    (directory / "row_settings.hex").write_text("".join(f"{n:072x}\n" for n in values))

    source = bench.read_text()
    source = replace(source, '    tri_oracle_retained_image_post_normalizer_v1 #',
                     f'`define LAYER19_MIXED_DECLARATIONS\n`include "{PEER}"\n'
                     '`undef LAYER19_MIXED_DECLARATIONS\n    tri_oracle_retained_image_post_normalizer_v1 #')
    source = replace(source, "    task automatic warm_layer;", f'`include "{PEER}"\n    task automatic warm_layer;')
    ports = {
        "image_cfg_valid": "mx_offer", "image_cfg": "mx_cfg", "mixed_done_ready": "mx_done_ready",
        "post_done_ready": "mx_post_ready", "next_req_valid": "mx_desc_read", "next_req_word": "mx_desc_word",
        "next_rsp_ready": "mx_active", "next_release_valid": "mx_release",
        "wr_req_ready": "mx_req_ready", "wr_data_ready": "mx_data_ready", "wr_rsp_valid": "mx_write_ack",
        "feature_req_ready": "mx_feature_ready", "feature_data_ready": "mx_beat_ready", "feature_rsp_valid": "mx_feature_ack",
    }
    for port, signal in ports.items():
        old = "'0" if port in ("image_cfg", "next_req_word") else "1'b0"
        source = replace(source, f".{port}({old})", f".{port}({signal})")
    # Warmup, physical PRE and QKV keep the identical bus timing and monitors
    # through the held classifier result. Afterwards the same read responder
    # serves the live scalar store, and POST owns the vector/descriptor writes.
    for old, new in (
        ("if(tick>120000000)", "if(tick>1800000000)"),
        ("check((qkv_active || (!op_req && !append_req))", "check(mx_active || (qkv_active || (!op_req && !append_req))"),
        ("!real_size_back.error && !real_size.query_valid", "!real_size_back.error && (mx_active || !real_size.query_valid)"),
        ("rd_data<=read_word(current_address)", "rd_data<=mx_active ? mx_read(current_address) : read_word(current_address)"),
        ("if(v_req && v_ready)", "if(!mx_active && v_req && v_ready)"),
        ("if(v_ack && v_ack_ready)", "if(!mx_active && v_ack && v_ack_ready)"),
        ("if(st_req && st_ready && st_write && st_word>=256)", "if(!mx_active && st_req && st_ready && st_write && st_word>=256)"),
        ("run_full_qkv(); $finish;", "run_full_qkv(); run_mixed_post(); $finish;"),
    ):
        source = replace(source, old, new)
    bench.write_text(source)
    with bundle.open("a") as stream:
        stream.write(f'`include "{METER}"\n')

    pins.update(manifest["source_pins"])
    pins[pre.relative(CAUSAL/"lookup_gold.hex")] = CAUSAL_FILES["lookup_gold.hex"]
    pins[pre.relative(COMPARE/"reference.json")] = ALL_ROWS_SHA
    paths = [Path(__file__).resolve(), Path(fixture.__file__), Path(traffic.__file__),
             pre.ROOT / PEER, pre.ROOT / METER, pre.ROOT / "syn/run_tri_oracle_text_residual_publisher.py",
             pre.ROOT / "syn/tri_oracle_retained_image_rows.py", pre.ROOT / "syn/check_tri_oracle_layer19_pre_attention_binding.py",
             bundle, bench, *(p for p in directory.rglob("*") if p.is_file())]
    for path in paths:
        pins[pre.relative(path)] = pre.digest(path)


def verify(work, log):
    actual = work / "mixed_actual"
    directory = work / "mixed_fixture"
    rows = fixture.verify_rows(directory, actual / "rows.journal")
    receipt = fixture.verify_receipt(work / "console.log")
    outputs = fixture.verify(directory, actual)
    reference = json.loads((COMPARE/"reference.json").read_bytes())
    rows_ref = reference["rows_detail"]
    observed = [tuple(map(int,line.split()[1:])) for line in (actual/"rows.journal").read_text().splitlines()
                if line.startswith("CAUSAL ")]
    order = [*range(5,246),*fixture.TEXT_SLOTS]
    expected = [tuple(rows_ref[q][field] for field in ("rank","original_position","pairs","nonunit_sizes","cache_reads"))
                for q in order]
    checked(observed == expected, "Per-row causal sizes or committed-cache read counts differ")
    final = re.findall(r"^LAYER19_MIXED_POST_PASS images=241 text=40 rows=281 vectors=7712 features=2892 "
                       r"descriptors=241 cache_reads=(\d+) tag=19000000 generation=19000001 epoch=42f1 layer=19 "
                       r"target=0000000059000000$", log, re.M)
    checked(len(final)==1 and int(final[0])==reference["total_cache_reads"],"Incomplete mixed-frame cache traffic")
    return dict(mixed=outputs, mixed_post=dict(rows=rows, receipt=receipt, attention_cache_reads=int(final[0]),
                causal_size_responses=sum(row[2] for row in observed)),
                traffic=traffic.read_traffic(log), scope="One trained layer-19 frame through live mixed-row attention, "
                "output projection, residual publication, image POST normalization and terminal handoff.")
