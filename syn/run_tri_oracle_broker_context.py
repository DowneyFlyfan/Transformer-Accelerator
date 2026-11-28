"""Run the trained and boundary broker-to-context testbench inside cadence-ddi."""
import argparse
import hashlib
import json
from pathlib import Path

from tri_oracle_attention_xcelium import fabric_sources, run_xcelium

TOP = "tri_oracle_broker_context_spool_tb"


def verified_files(directory, expected):
    for name, digest in expected.items():
        if hashlib.sha256((directory / name).read_bytes()).hexdigest() != digest:
            raise ValueError(f"Fixture checksum mismatch for {directory / name}")
    return expected


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work", type=Path, required=True, help="New run directory under .cache")
    parser.add_argument("--fixture", type=Path, required=True)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--late", type=Path, help="Additional 281-key trained query fixture")
    mode.add_argument("--qkv-fixture", type=Path, help="Two-slot trained projection and committed cache inputs")
    parser.add_argument("--sizes", type=Path, help="Retained token sizes for the committed cache test")
    parser.add_argument("--tensor-operands", type=Path, help="Run the actual projection tensor engine with encoded activations and weights")
    args = parser.parse_args()
    if bool(args.qkv_fixture) != bool(args.sizes):
        parser.error("--qkv-fixture and --sizes must be used together")
    if args.tensor_operands and not args.qkv_fixture:
        parser.error("--tensor-operands requires --qkv-fixture and --sizes")
    run = args.work.resolve()
    fixture = args.fixture.resolve(strict=True)
    def verify_fixture(directory):
        reference = json.loads((directory / "reference.json").read_text())
        return verified_files(directory, reference["artifact_sha256"])

    fixture_digests = verify_fixture(fixture)
    late = args.late.resolve(strict=True) if args.late else None
    late_digests = verify_fixture(late) if late else None
    top = TOP
    extra_sources = []
    extra_args = []
    cache_inputs = {}
    if args.qkv_fixture:
        qkv = args.qkv_fixture.resolve(strict=True)
        sizes = args.sizes.resolve(strict=True)
        manifest = qkv / "fixture.json"
        projection = json.loads(manifest.read_bytes())
        required = {"raw32.hex", "expected.hex", "cos.hex", "sin.hex", "config.hex"}
        if (projection["schema"] != "trained_two_slot_qkv_cache_fixture_v1"
                or set(projection["artifact_records"]) != required):
            raise ValueError(f"Invalid two-slot fixture at {manifest}")
        projection_digests = {name: row["sha256"] for name, row in projection["artifact_records"].items()}
        size_reference = json.loads((sizes.parent / "reference.json").read_bytes())
        size_digest = size_reference["artifact_sha256"][sizes.name]
        verified_files(sizes.parent, {sizes.name: size_digest})
        cache_inputs = dict(qkv_sha256=verified_files(qkv, projection_digests),
                            qkv_manifest_sha256=hashlib.sha256(manifest.read_bytes()).hexdigest(),
                            sizes_sha256=size_digest)
        extra_sources = ["tri_oracle_committed_qkv_cache_v1.sv", "tri_oracle_attention_post_qkv_path_v1.sv",
                         "tri_oracle_broker_qkv_reader.sv", "qkv_cache_path_tb.sv", "trained_cache_broker_peer.sv"]
        extra_args = [f"+QKV_FIXTURE_DIR={qkv}", f"+SIZES={sizes}"]
        top = "tri_oracle_joined_qkv_broker_tb"
    if args.tensor_operands:
        operand_dir = args.tensor_operands.resolve(strict=True)
        operand_manifest = operand_dir / "operands.json"
        operands = json.loads(operand_manifest.read_bytes())
        if (operands["schema"] != "trained_two_slot_qkv_tensor_operands_v1"
                or operands["source_fixture_sha256"] != cache_inputs["qkv_manifest_sha256"]
                or set(operands["artifact_records"]) != {"activation.hex", "weights.hex"}):
            raise ValueError("Tensor operands and two-slot reference must describe the same trained projection")
        digests = {name: row["sha256"] for name, row in operands["artifact_records"].items()}
        cache_inputs["tensor_operands_sha256"] = verified_files(operand_dir, digests)
        cache_inputs["tensor_manifest_sha256"] = hashlib.sha256(operand_manifest.read_bytes()).hexdigest()
        traffic_file = run / "accepted_operand_headers.bin"
        extra_args.extend([f"+QKV_TENSOR_OPERANDS={operand_dir}", f"+TRAFFIC={traffic_file}"])
        extra_sources.extend(["tri_oracle_qkv_attention_owner.sv", "tri_oracle_qkv_attention_fabric.sv",
                              "qkv_real_tensor_provider_tb.sv"])
        top = "tri_oracle_joined_real_tensor_qkv_broker_tb"

    lines = fabric_sources()
    lines.append('`include "verilog/tri_oracle_fabric_owner_types.sv"')
    if args.tensor_operands:
        for name in ("tri_oracle_fabric_owner_mux.sv", "tri_oracle_external_tensor390.sv"):
            lines.append(f'`include "verilog/{name}"')
    base_sources = ["tri_oracle_context_spool.sv", "tri_oracle_broker_context_spool.sv", "broker_context_spool_tb.sv"]
    lines.extend(f'`include "verilog/attention_post/{name}"' for name in base_sources + extra_sources)
    plusargs = [f"+TRAINED={fixture}", *extra_args]
    metadata = dict(fixture_sha256=fixture_digests, **cache_inputs)
    if late:
        plusargs.append(f"+LATE={late}")
        metadata["late_fixture_sha256"] = late_digests
    status = run_xcelium(run, top, lines, plusargs, metadata)
    if args.tensor_operands:
        required_markers = ["COMMITTED_BROKER_READS_PASS Q=32 K=64 V=64 cache_reads=160 size_reads=64",
                            "REAL_QKV_TENSOR_TRAFFIC_PASS headers=41600 beats=665600 activation_headers=640 activation_beats=10240 weight_headers=40960 weight_beats=655360 raw_values=5120 backend_commands=2560",
                            "JOINED_REAL_TENSOR_QKV_BROKER_SPOOL_PASS checked_codes=2048 raw_lanes=2048"]
    elif args.qkv_fixture:
        required_markers = ["COMMITTED_BROKER_READS_PASS Q=32 K=64 V=64 cache_reads=160 size_reads=64",
                            "JOINED_QKV_BROKER_SPOOL_PASS checked_codes=2048 raw_lanes=2048"]
    elif late:
        required_markers = ["BROKER_CONTEXT_SPOOL_PASS cases=5 trained_rows=2 alias_rows=2 rejected=1 late_rows=1"]
    else:
        required_markers = ["BROKER_CONTEXT_SPOOL_PASS cases=4 trained_rows=1 alias_rows=2 rejected=1"]
    # External process diagnostics may interleave with stdout mid-transaction.
    transcript = run / "xrun.log"
    log_lines = set(transcript.read_text().splitlines()) if transcript.is_file() else set()
    missing = [marker for marker in required_markers if marker not in log_lines]
    status["missing_markers"] = missing
    if args.tensor_operands:
        expected_traffic = operands["traffic"]
        trace = traffic_file.read_bytes() if traffic_file.is_file() else b""
        status["traffic_sha256"] = hashlib.sha256(trace).hexdigest()
        status["traffic_matches"] = (len(trace) == 9 * expected_traffic["counts"]["total"]["headers"]
                                     and status["traffic_sha256"] == expected_traffic["ordered_header_sha256"])
    (run / "result.json").write_text(json.dumps(status)+"\n")
    return status["exit"] or int(bool(missing) or not status.get("traffic_matches", True))


if __name__ == "__main__":
    raise SystemExit(main())
