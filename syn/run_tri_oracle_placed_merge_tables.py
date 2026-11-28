"""Replay the trained origin maps through five actual memory cuts from the saved placement."""

import argparse
import hashlib
import json
import mmap
import os
from pathlib import Path
import re
import subprocess
import sys

from tri_oracle_attention_xcelium import ROOT, run_xcelium

CACHE = ROOT / ".cache"
NATIVE = (
    CACHE
    / "late_clipping_20261121/frame_integration/paper300_placed_export_recovery_v1/native"
)
NETLIST = NATIVE / "recovered.v"
INVENTORY = NATIVE / "memory_instances.tsv"
GRAPH = CACHE / "paper300_placed_attention_architecture_v1/connectivity_graph_v1.json"
MAP = (
    CACHE
    / "late_clipping_20261121/frame_integration/current_native_attention_v1/fixture/map.hex"
)
HASHES = {
    NETLIST: "17cc71bc844943ccd609e7f82b2c2e7e5a136d3374f34b8af884bcab62525994",
    INVENTORY: "6b0f1923917e10b3cbea6dea9009e1943a8970ae943e565a654d1a1d0752d704",
    GRAPH: "1846854fc7b3f850eeb4e9546b52fca1fb0ab09e9bad94359c65c1c2e81e4518",
    MAP: "d585553241cd1bb93cd484d877b6711fa06c180a35743fde4c6a8cee499ab2ad",
}
TB = ROOT / "verilog/attention_post/placed_merge_tables_tb.sv"
MODEL_LIST = ROOT / "verilog/live_native_all_query_attention_frame/shared_sources.sv"
STDCELLS = CACHE / "physical/library/tcbn28hpcplusbwp12t40p140.v"
TOP = "placed_merge_tables_tb"


def sha(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def write_json(path, record):
    with path.open("x") as stream:
        json.dump(record, stream, indent=2, sort_keys=True)
        stream.write("\n")


def extract(output):
    for path, expected in HASHES.items():
        if sha(path) != expected:
            raise ValueError(f"Placement or trained fixture changed: {path}")
    graph = json.loads(GRAPH.read_bytes())
    if graph["netlist_sha256"] != HASHES[NETLIST]:
        raise ValueError("Connectivity graph is for a different placement")
    banks = {}
    for line in INVENTORY.read_text().splitlines():
        path, macro = line.split("\t")
        if "/sizes/local_sizes/table_bank/" not in path:
            continue
        bank = int(re.search(r"/clusters\[(\d+)\]\.unit/", path)[1])
        if bank in banks or not 0 <= bank < 5:
            raise ValueError(f"Duplicate or invalid bank in {path}")
        segments = path.split("/")
        master = graph["top"]
        for segment in segments[:-1]:
            master = graph["graph"][master][segment]
        banks[bank] = {"hierarchy": path, "master": master, "macro": macro}
    if set(banks) != set(range(5)):
        raise ValueError("Missing mapped bank")
    definitions, instances = [], []
    with (
        NETLIST.open("rb") as stream,
        mmap.mmap(stream.fileno(), 0, access=mmap.ACCESS_READ) as raw,
    ):
        for bank, record in sorted(banks.items()):
            master = record["master"]
            header = b"module " + master.encode() + b" ("
            start = raw.find(header)
            stop = raw.find(b"endmodule", start)
            if start < 0 or stop < start or raw.find(header, stop) >= 0:
                raise ValueError(f"Missing or ambiguous mapped cut {master}")
            body = raw[start : stop + len(b"endmodule")]
            macro, instance = re.findall(
                rb"(?m)^\s+(TS[56]N28\w+)\s+\\(\S+)\s+\(", body
            )[0]
            if (
                macro.decode() != record["macro"]
                or instance.decode() != record["hierarchy"].split("/")[-1]
            ):
                raise ValueError(f"Selected SRAM differs from placed bank {bank}")
            record.update(
                offset=start, bytes=len(body), sha256=hashlib.sha256(body).hexdigest()
            )
            definitions.append(body + b"\n")
            instances.append(
                f"{master} bank{bank} (.clk(clk), .request(request[{bank}]), .word(word[{bank}]));"
            )
    (output / "placed_tables.v").write_bytes(b"\n".join(definitions))
    (output / "placed_merge_table_instances.svh").write_text(
        "\n".join(instances) + "\n"
    )
    write_json(
        output / "binding.json",
        {
            "banks": banks,
            "sources": {str(k.relative_to(ROOT)): v for k, v in HASHES.items()},
        },
    )


def simulate(output):
    if not Path("/.dockerenv").exists():
        raise ValueError("Xcelium runs inside the Cadence container")
    model_lines = [
        line
        for line in MODEL_LIST.read_text().splitlines()
        if line.startswith("`include")
        and any(x in line for x in ("/16x80m2f/", "/8x80m2f/"))
    ]
    if len(model_lines) != 2:
        raise ValueError("Two unique compiler models are required")
    sources = [
        "`define UNIT_DELAY",
        *model_lines,
        f'`include "{STDCELLS.relative_to(ROOT)}"',
        f'`include "{(output / "placed_tables.v").relative_to(ROOT)}"',
        f'`include "{TB.relative_to(ROOT)}"',
    ]
    result = run_xcelium(
        output / "native",
        TOP,
        sources,
        ["-incdir", str(output), f"+MAP={MAP}", f"+TRACE={output / 'observed.txt'}"],
        {
            "instance_binding_sha256": sha(output / "placed_merge_table_instances.svh"),
            "testbench_sha256": sha(TB),
        },
    )
    write_json(output / "terminal.json", result)
    return result["exit"]


def verify_trace(output):
    maps = [int(line, 16) for line in MAP.read_text().splitlines()]
    if len(maps) != 576 * 22 or any(value > 575 for value in maps):
        raise ValueError("Invalid trained maps")
    table = [(i * 347 + 161) % 1024 for i in range(576)]
    checked = 0

    def check(stream, i):
        nonlocal checked
        word = sum(
            value << (10 * lane)
            for lane, value in enumerate(table[i // 8 * 8 : i // 8 * 8 + 8])
        )
        if stream.readline() != f"{i} {word:020x}\n":
            raise ValueError(f"Gate-level read {checked} differs at entry {i}")
        checked += 1

    with (output / "observed.txt").open() as trace:
        for i in range(0, 576, 8):
            check(trace, i)
        for i in reversed(range(576)):
            table[i] ^= 1023
            check(trace, i)
            check(trace, i)
        for layer in range(22):
            for i in range(576):
                table[i] = maps[layer * 576 + i]
                check(trace, i)
            for i in range(575, -1, -8):
                check(trace, i)
        if trace.readline():
            raise ValueError("Unexpected additional memory read")
    return checked


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--simulate", action="store_true")
    args = parser.parse_args()
    out = args.output.resolve()
    if not out.is_relative_to(CACHE):
        raise ValueError("Use a fresh project cache directory")
    if args.simulate:
        return simulate(out)
    if Path("/.dockerenv").exists():
        raise ValueError("Run extraction and reference comparison on the host")
    out.mkdir(parents=True, exist_ok=False)
    extract(out)
    run = subprocess.run(
        [
            "docker",
            "exec",
            "-u",
            f"{os.getuid()}:{os.getgid()}",
            "-w",
            str(ROOT),
            "cadence-ddi",
            "python3",
            "-B",
            str(Path(__file__).resolve()),
            str(out),
            "--simulate",
        ]
    )
    if run.returncode:
        return run.returncode
    native = json.loads((out / "terminal.json").read_bytes())
    count = verify_trace(out)
    marker = f"PLACED_MERGE_TABLES_PASS banks=5 entries=576 layers=22 writes=13824 ignored=576 reads={count}"
    log = (out / "native/xrun.log").read_text()
    if (
        native["exit"] != 0
        or log.splitlines().count(marker) != 1
        or re.search(r"\*[EF],", log)
    ):
        raise ValueError("Missing clean terminal evidence")
    if any(sha(path) != checksum for path, checksum in HASHES.items()):
        raise ValueError("An input changed during the replay")
    write_json(
        out / "result.json",
        {
            "observed_reads": count,
            "observed_read_fields": 8 * count,
            "accepted_single_entry_writes": 13824,
            "disabled_writes": 576,
            "trained_layers": 22,
            "banks": 5,
            "capacity_bytes": 720,
            "native": native,
            "warning_codes": sorted(set(re.findall(r"\*W,(\w+)", log))),
            "trace_sha256": sha(out / "observed.txt"),
            "binding_sha256": sha(out / "binding.json"),
            "scope": "Exact five placed table cuts at their request pins using compiled SRAM simulation models.",
        },
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
