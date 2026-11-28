"""Replay 22 trained layers from the placed chip and query every layer-19 causal size."""

import argparse
from collections import Counter
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

from extract_tri_oracle_placed_merge_fabric import extract
import run_tri_oracle_placed_merge_tables as tables
from tri_oracle_attention_xcelium import ROOT, run_xcelium

BENCH = ROOT / "verilog/attention_post/placed_frame_token_sizes_tb.sv"
DEFAULT_FRAME = tables.CACHE / "placed_causal_cluster_v1/genus_01/netlist.v"
FRAME_HASH = "6b8efe873861be13fe998d6c74c6980f51e341e7f33399c75e536d8a792f0a94"
CUT_HASH = "9736004757f745a2b7e0f695939ffb74b87e0f60f9d14ea3ff432b78f965b0af"
PINS_HASH = "7d990c422ba38f2b7f32b3bd6d083fede4d8de0478815ef0038d5a9792a4f16d"
GOLD_TRACE = "373194de3fa77ae89dec3f1144e0a347aefe7a2f52772a00f8472a83f61d24d6"
SIGNS = tables.MAP.with_name("signs.hex")
COUNTS = tables.MAP.with_name("sign_counts.hex")
SIGN_HASHES = {
    SIGNS: "65c1f84dbf101dc8039fbdafbc93466d05fc6315836b00001bc71e42455916ca",
    COUNTS: "2898a20e7c0613e7b096c7481667c4828bf7329cb84b6c45c2ecf860f8172d79",
}


def expected_outputs(output):
    """From the origin map, count only the image tokens visible at each query."""
    if tables.sha(tables.MAP) != tables.HASHES[tables.MAP]:
        raise ValueError("Wrong trained fixture")
    maps = [int(line, 16) for line in tables.MAP.read_text().splitlines()]
    if len(maps) != 22 * 576:
        raise ValueError("Expected 22 complete image maps")
    with (
        (output / "reference.txt").open("x") as trace,
        (output / "lookup_gold.hex").open("x") as sizes,
        (output / "positions.hex").open("x") as positions_file,
    ):
        for layer in range(22):
            origins = maps[576 * layer : 576 * (layer + 1)]
            for index, origin in enumerate(origins):
                trace.write(f"M {layer} {index} {origin}\n")
            if layer != 19:
                continue
            retained = [i for i, origin in enumerate(origins) if i == origin]
            positions = (
                list(range(5)) + [5 + i for i in retained] + list(range(581, 616))
            )
            if len(positions) != 281:
                raise ValueError("Unexpected retained sequence length")
            for rank, position in enumerate(positions):
                trace.write(f"R {rank} {position}\n")
                positions_file.write(f"{position:x}\n")
                histogram = Counter(origins[: max(0, min(576, position - 4))])
                for slot in range(rank + 1):
                    count = (
                        histogram[retained[slot - 5]]
                        if 5 <= slot < 5 + len(retained)
                        else 1
                    )
                    sizes.write(f"{count:x}\n")
                    trace.write(f"K {rank} {slot} {count} 0\n")
                if rank in (0, 150, 280):
                    trace.write(f"K {rank} {rank} 0 1\n")
    if tables.sha(output / "reference.txt") != GOLD_TRACE:
        raise ValueError(
            "Independent reference differs from the original qualified trace"
        )


def simulate(output, frame):
    if not Path("/.dockerenv").is_file() or not __debug__:
        raise ValueError(
            "Run Xcelium inside the Cadence container with assertions enabled"
        )
    inputs = {
        **SIGN_HASHES,
        tables.MAP: tables.HASHES[tables.MAP],
        frame: FRAME_HASH,
        output / "candidate.v": CUT_HASH,
        output / "instance.svh": PINS_HASH,
    }
    for path, digest in inputs.items():
        if tables.sha(path) != digest:
            raise ValueError(f"Input changed: {path}")
    models = [
        line
        for line in tables.MODEL_LIST.read_text().splitlines()
        if line.startswith("`include")
        and any(
            s in line
            for s in ("/16x80m2f/", "/8x80m2f/", "/24x128m2f/", "core_outputs_01/")
        )
    ]
    if len(models) != 4:
        raise ValueError("Changed compiled memory model list")
    sources = [
        "`define UNIT_DELAY",
        *models,
        *(
            f'`include "{p.relative_to(ROOT)}"'
            for p in (tables.STDCELLS, output / "candidate.v", frame, BENCH)
        ),
    ]
    status = run_xcelium(
        output / "native",
        "placed_causal_cluster_tb",
        sources,
        [
            "-nolog",
            "-incdir",
            str(output),
            f"+SOURCE={tables.MAP.parent}",
            f"+TRACE={output / 'actual.txt'}",
            "+LAYERS=22",
            f"+CAUSAL={output}",
        ],
        {"input_sha256": {str(p.relative_to(ROOT)): h for p, h in inputs.items()}},
    )
    tables.write_json(output / "terminal.json", status)
    return status["exit"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="Fresh directory under .cache")
    parser.add_argument(
        "--frame",
        type=Path,
        default=DEFAULT_FRAME,
        help="Original mapped 16,823-cell frame interface",
    )
    parser.add_argument("--simulate", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    output, frame = args.output.resolve(), args.frame.resolve()
    if (
        not output.is_relative_to(tables.CACHE)
        or not frame.is_relative_to(ROOT)
        or not __debug__
    ):
        raise ValueError(
            "Use project-local inputs and an output under .cache, with assertions enabled"
        )
    if args.simulate:
        return simulate(output, frame)
    if Path("/.dockerenv").exists():
        raise ValueError("Launch the replay from the project host")
    if tables.sha(frame) != FRAME_HASH:
        raise ValueError("Wrong mapped frame interface")
    available_kib = int(
        next(
            line.split()[1]
            for line in Path("/proc/meminfo").read_text().splitlines()
            if line.startswith("MemAvailable:")
        )
    )
    if (
        available_kib < 8 * 1024**2
        or shutil.disk_usage(tables.CACHE).free < 3 * 1024**3
    ):
        raise RuntimeError(
            "The replay needs eight GiB of available memory and three GiB of free disk"
        )
    output.mkdir(parents=True, exist_ok=False)
    expected_outputs(output)
    extract(output)
    subprocess.run(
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
            str(output),
            "--frame",
            str(frame),
            "--simulate",
        ],
        check=True,
    )
    log = (output / "native/console.log").read_text()
    marker = (
        "PLACED_CAUSAL_PASS layers=22 signs=5764 maps=12672 queries=281 counts=39621"
    )
    if log.splitlines().count(marker) != 1 or re.search(
        r"\*[EFW],|^Warning .*unknown", log, re.M
    ):
        raise ValueError("Missing clean Xcelium completion")
    actual = tables.sha(output / "actual.txt")
    if actual != tables.sha(output / "reference.txt") or actual != GOLD_TRACE:
        raise ValueError(
            "Gate-level trace differs from the independently generated reference"
        )
    tables.write_json(
        output / "result.json",
        dict(
            layers=22,
            sign_vectors=5764,
            origins=12672,
            queries=281,
            visible_key_sizes=39621,
            nonunit_sizes=16738,
            stale_requests_rejected=3,
            expected_sha256=GOLD_TRACE,
            actual_sha256=actual,
            native=json.loads((output / "terminal.json").read_text()),
        ),
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
