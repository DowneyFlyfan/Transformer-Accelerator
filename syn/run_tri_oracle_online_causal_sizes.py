"""Check on-chip causal token sizes and their consumption in two trained softmax rows."""
import argparse
import json
from pathlib import Path

from tri_oracle_attention_xcelium import ROOT, fabric_sources, file_hash, run_xcelium


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work", required=True, type=Path)
    parser.add_argument("--fixture", required=True, type=Path, help="Directory containing causal_sizes.json")
    frame = ROOT / ".cache/late_clipping_20261121/frame_integration"
    parser.add_argument("--merge-source", type=Path, default=frame / "current_native_attention_v1/fixture")
    parser.add_argument("--keys", type=Path, default=frame / "all_query_attention_reference_v1/key.hex")
    args = parser.parse_args()
    fixture, merge, keys = (value.resolve(strict=True) for value in (args.fixture, args.merge_source, args.keys))
    manifest = fixture / "causal_sizes.json"
    reference = json.loads(manifest.read_bytes())
    expected = {keys: reference["key_sha256"]}
    expected.update({merge / name: value for name, value in reference["source_hex_sha256"].items()})
    expected.update({fixture / name: value for name, value in reference["artifact_sha256"].items()})
    for path, digest in expected.items():
        if file_hash(path) != digest:
            raise ValueError(f"Input checksum mismatch for {path}")
    lines = fabric_sources()
    for name in ("tri_oracle_grouped_token_sizes.sv", "attention_post/tri_oracle_broker_qkv_reader.sv",
                 "attention_post/online_causal_sizes_tb.sv"):
        lines.append(f'`include "verilog/{name}"')
    plusargs = [f"+MERGE_SOURCE={merge}", f"+CAUSAL_FIXTURE={fixture}", f"+TRAINED_KEYS={keys}"]
    status = run_xcelium(args.work, "tri_oracle_online_causal_sizes_tb", lines, plusargs,
                         {"fixture_manifest_sha256": file_hash(manifest)})
    marker = ("ONLINE_CAUSAL_SIZE_PASS layers=20 signs=5283 maps=11520 queries=281 lookups=39621 "
              "nonunit=16738 key_size_handshakes=432 probabilities=432")
    transcript = args.work / "xrun.log"
    status["verified"] = (status["exit"] == 0 and transcript.is_file()
                          and marker in transcript.read_text().splitlines())
    (args.work / "result.json").write_text(json.dumps(status) + "\n")
    return 0 if status["verified"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
