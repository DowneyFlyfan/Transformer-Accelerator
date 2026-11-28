"""Check on-chip causal token sizes and their consumption in two trained softmax rows."""
import argparse
import json
from pathlib import Path

from tri_oracle_attention_xcelium import ROOT, fabric_sources, file_hash, run_xcelium


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work", required=True, type=Path)
    parser.add_argument("--fixture", type=Path, help="Directory containing causal_sizes.json")
    scope = parser.add_mutually_exclusive_group()
    scope.add_argument("--size-boundaries", action="store_true", help="Check malformed bank replies and full-width lookup slots")
    scope.add_argument("--position-boundaries", action="store_true", help="Check malformed maps and full-width ranks")
    netlists = parser.add_mutually_exclusive_group()
    netlists.add_argument("--mapped-position", type=Path, help="Use the Genus position-map netlist with the 28 nm cell models")
    netlists.add_argument("--mapped-sizes", type=Path, help="Use the full mapped size service including its position resolver")
    frame = ROOT / ".cache/late_clipping_20261121/frame_integration"
    parser.add_argument("--merge-source", type=Path, default=frame / "current_native_attention_v1/fixture")
    parser.add_argument("--keys", type=Path, default=frame / "all_query_attention_reference_v1/key.hex")
    args = parser.parse_args()
    selected_netlist = args.mapped_sizes or args.mapped_position
    if selected_netlist:
        netlist = selected_netlist.resolve(strict=True).relative_to(ROOT)
        position_sources = ['`include ".cache/physical/library/tcbn28hpcplusbwp12t40p140.v"',
                            f'`include "{netlist.as_posix()}"']
    else:
        position_sources = ['`include "verilog/attention_post/tri_oracle_retained_position_map.sv"']
    if not args.mapped_sizes and not args.position_boundaries:
        position_sources.append('`include "verilog/attention_post/tri_oracle_retained_row_sizes.sv"')
    if args.position_boundaries or args.size_boundaries:
        top = "retained_row_size_boundaries_tb" if args.size_boundaries else "retained_position_boundaries_tb"
        lines = ['`define UNIT_DELAY', *position_sources, f'`include "verilog/attention_post/{top}.sv"']
        status = run_xcelium(args.work, top, lines, [], {})
        marker = "POSITION_BOUNDARIES_PASS accepted=10 rejected=11 last_rank=1023 max_original=1598"
        if args.size_boundaries:
            marker = "ROW_SIZE_BOUNDARIES_PASS healthy=3 rejected=5 lookups=7 roots=576 max_key=1023"
        messages = (args.work / "xrun.log").read_text().splitlines()
        status["verified"] = status["exit"] == 0 and messages.count(marker) == 1
        (args.work / "result.json").write_text(json.dumps(status) + "\n")
        return 0 if status["verified"] else 1
    if not args.fixture:
        parser.error("Trained simulation requires --fixture")
    fixture, merge, keys = (value.resolve(strict=True) for value in (args.fixture, args.merge_source, args.keys))
    manifest = fixture / "causal_sizes.json"
    if file_hash(manifest) != "18534e2e7f4cd2e41e69bff9edc344368dd74297a56abfe452ab160ae741f901":
        raise ValueError("Expected the independently verified layer-19 causal size fixture")
    reference = json.loads(manifest.read_bytes())
    expected = {keys: reference["key_sha256"]}
    expected.update({merge / name: value for name, value in reference["source_hex_sha256"].items()})
    expected.update({fixture / name: value for name, value in reference["artifact_sha256"].items()})
    for path, digest in expected.items():
        if file_hash(path) != digest:
            raise ValueError(f"Input checksum mismatch for {path}")
    lines = fabric_sources() + position_sources
    for name in ("tri_oracle_grouped_token_sizes.sv", "attention_post/tri_oracle_broker_qkv_reader.sv",
                 "attention_post/online_causal_sizes_tb.sv"):
        lines.append(f'`include "verilog/{name}"')
    plusargs = [f"+MERGE_SOURCE={merge}", f"+CAUSAL_FIXTURE={fixture}", f"+TRAINED_KEYS={keys}"]
    status = run_xcelium(args.work, "tri_oracle_online_causal_sizes_tb", lines, plusargs,
                         {"fixture_manifest_sha256": file_hash(manifest)})
    marker = ("ONLINE_CAUSAL_SIZE_PASS layers=20 signs=5283 maps=11520 queries=281 lookups=39621 "
              "nonunit=16738 key_size_handshakes=432 probabilities=432")
    transcript = args.work / "xrun.log"
    messages = transcript.read_text().splitlines() if transcript.is_file() else []
    positions = "RETAINED_POSITIONS_PASS maps=576 positions=281 rejected=2"
    bound_sizes = "RETAINED_ROW_SIZES_PASS lookups=39621 rejected=3 normalized=432"
    status["verified"] = (status["exit"] == 0 and messages.count(marker) == 1 and messages.count(positions) == 1
                          and messages.count(bound_sizes) == 1)
    (args.work / "result.json").write_text(json.dumps(status) + "\n")
    return 0 if status["verified"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
