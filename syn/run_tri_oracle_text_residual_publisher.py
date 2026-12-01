"""Replay two archived attention rows through the real O projector and text residual publisher.

Register the experiment before running. From the project host use
python3 -B syn/run_tri_oracle_text_residual_publisher.py --work .cache/FRESH
Add --fault-last-ack to reject the final suffix write after the healthy prefix.
Add --mixed-row to exercise the production shared image/text output row.
"""

import argparse
import json
import os
import re
import subprocess
import time
from pathlib import Path
from struct import iter_unpack

from prepare_tri_oracle_qkv_cache_path_fixture import FRAME, ROOT, SOURCE, RECEIPT_SHA, closed, packed
from run_tri_oracle_retained_output_query5 import admit_work
from tri_oracle_attention_xcelium import fabric_sources, file_hash


REFERENCE = ROOT / ".cache/retained_text_output_reference_v2/text"
NATIVE = ROOT / ".cache/owned_frame_gate_replay_v2/simulation/actual_codes.bin"
COEFFICIENTS = FRAME / "context_output_projection_fixture_v1"
REF_SHA = "218a1c9c1565a64e9dee11148be519339e985efea303ee38c7d1049bcdd330bf"
COEFF_SHA = "17bc89ab270fcf7fb208aeb5c95325330bd2e17f9bca01a9143b7daef098289f"
QUERIES = (0, 246)
TOP = "text_residual_publisher_tb"


def write_words(path, data):
    with path.open("x") as stream:
        for word, in iter_unpack("<Q", data):
            stream.write(f"{word:016x}\n")


def expected_lines(bypass, normalization):
    """The wire packet stores bypass lanes, two rounding-correction bits per lane and eight zeros."""
    lanes = [(b[0], n[0]) for b, n in zip(iter_unpack("<i", bypass), iter_unpack("<h", normalization))]
    if len(lanes) != 2048:
        raise ValueError("Truncated trained reference")
    packet = bytearray()
    for start in range(0, 2048, 8):
        group = lanes[start:start+8]
        corrections = []
        for value, norm in group:
            floor = (abs(value) + 4096) // 8192
            rounded = max(-32768, min(32767, -floor if value < 0 else floor))
            delta = norm - rounded
            if delta not in (-1, 0, 1) or not -(1 << 28) <= value < 1 << 28:
                raise ValueError("Trained strip is not representable in native paired replay format")
            corrections.append(delta)
        row = packed([value for value, _ in group], 29) | (packed(corrections, 2) << 232)
        packet.extend(row.to_bytes(32, "little"))
    return bytes(packet)


def prepare(work):
    pins = {}

    def read(path, sha):
        data, record = closed(path, sha)
        pins[str(path.relative_to(ROOT))] = record["sha256"]
        return data

    ref = json.loads(read(REFERENCE / "reference.json", REF_SHA))
    captured = json.loads(read(SOURCE / "receipt.json", RECEIPT_SHA))
    coeff = json.loads(read(COEFFICIENTS / "receipt.json", COEFF_SHA))
    weight = COEFFICIENTS / "output_weights.hex"
    read(weight, "4e5a28d23be95b5a6f68da20ee2b261678ec2e895fb108cc887b930a782d647b")
    native = read(NATIVE, ref["inputs"][str(NATIVE.relative_to(ROOT))])
    indices = [next(i for i, row in enumerate(ref["rows"]) if row["query"] == q) for q in QUERIES]
    if [ref["rows"][i]["position"] for i in indices] != [0, 581] or len(native) != 281*2048:
        raise ValueError("Wrong compact prompt layout or complete native archive")
    if coeff["output_exponents"] != captured["output_exponents"] or [
        unit-ref["residual_physical_unit"]-6 for unit in coeff["output_exponents"]
    ] != ref["projection_shifts"]:
        raise ValueError("Captured projection units do not establish the text store shifts")

    def text_slices(filename, width):
        blob = read(REFERENCE / filename, ref["sha256"][filename])
        size = width * 2048
        if len(blob) != 40*size:
            raise ValueError("Wrong complete text reference extent")
        return [blob[i*size:(i+1)*size] for i in indices]

    write_words(work / "context.hex", b"".join(native[q*2048:(q+1)*2048] for q in QUERIES))
    write_words(work / "source.hex", b"".join(text_slices("source_residual_s35.bin", 8)))
    units = [packed(coeff["weight_exponents"], 9), packed(coeff["output_exponents"], 9),
             *(captured["output_input_exponents"][q] & 1023 for q in QUERIES), ref["residual_physical_unit"] & 1023]
    (work / "units.hex").write_text("".join(f"{v:072x}\n" for v in units))
    expected = {"actual_dots.bin": text_slices("expected_O_raw.bin", 4),
                "actual_codes.bin": text_slices("expected_O_codes.bin", 1),
                "actual_lines.bin": [expected_lines(b, n) for b, n in zip(
                    text_slices("expected_bypass.bin", 4), text_slices("expected_normalization.bin", 2))]}
    for name in ("context.hex", "source.hex", "units.hex"):
        pins[str((work / name).relative_to(ROOT))] = file_hash(work / name)
    return weight, expected, pins


def run(work, fault_mode, weight, pins, mixed_row=False):
    lines = fabric_sources()
    names = ["tri_oracle_fabric_owner_types", "tri_oracle_external_tensor390", "tri_oracle_attention_residual_precision",
             "tri_oracle_attention_residual_store", "tri_oracle_residual_replay_row", "tri_oracle_residual_external_writer",
             "attention_post/tri_oracle_spool_output_projection_v1", "attention_post/tri_oracle_text_residual_publisher_v1",
             "attention_post/" + TOP]
    if mixed_row:
        lines.insert(0,"`define TRI_ORACLE_TEST_MIXED_OUTPUT_ROW")
        names[-1:-1] = ["retained_frame_ff/raw32_residual_packages_v1",
                        "attention_post/tri_oracle_attention_raw_row_publisher_v1",
                        "attention_post/tri_oracle_attention_output_row_v1"]
        probe = "verilog/attention_post/text_shared_output_row_checks.svh"
        pins[probe] = file_hash(ROOT/probe)
    lines += [f'`include "verilog/{name}.sv"' for name in names]
    source = work / "sources.sv"
    source.write_text("\n".join(lines) + "\n")
    for name in re.findall(r'^`include "([^"]+)"$', source.read_text(), re.M):
        pins[name] = file_hash(ROOT / name)
    for name in [source, Path(__file__).resolve(), ROOT/"syn/tri_oracle_attention_xcelium.py",
                 ROOT/"syn/prepare_tri_oracle_qkv_cache_path_fixture.py", ROOT/"syn/run_tri_oracle_retained_output_query5.py"]:
        pins[str(name.relative_to(ROOT))] = file_hash(name)
    scratch = work / "scratch"
    scratch.mkdir()
    command = ["docker", "exec", "-u", f"{os.getuid()}:{os.getgid()}", "-w", str(work)]
    for key in ("TMPDIR", "TMP", "TEMP", "CDS_TMP_DIR", "XDG_CACHE_HOME"):
        command += ["-e", f"{key}={scratch}"]
    command += ["cadence-ddi", "timeout", "-k", "30", "10800", "prlimit", "--as=15032385536", "--",
                "/opt/cadence/bin/xrun", "-64bit", "-sv", "-notimingchecks", "-xmerror", "RECOME",
                "-xmerror", "CUVDSI", "-xmerror", "CUVDSO",
                "-incdir", str(ROOT), "-top", TOP, str(source),
                f"+FIXTURE={work}", f"+WEIGHTS={weight}", f"+FAULT={int(fault_mode)}"]
    (work / "command.json").write_text(json.dumps({"argv": command, "sha256": pins}, indent=2) + "\n")
    start = time.monotonic()
    with (work / "console.log").open("x") as console:
        code = subprocess.run(command, stdout=console, stderr=subprocess.STDOUT).returncode
    return code, time.monotonic()-start


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work", required=True, type=Path)
    parser.add_argument("--fault-last-ack", action="store_true")
    parser.add_argument("--mixed-row", action="store_true",help="Run the production shared output row with text enabled")
    args = parser.parse_args()
    work = args.work.resolve()
    admit_work(work)
    weight, expected, pins = prepare(work)
    code, wall = run(work, args.fault_last_ack, weight, pins,args.mixed_row)
    failures = []
    if args.fault_last_ack:
        expected["actual_lines.bin"][1] = expected["actual_lines.bin"][1][:-64]
    transcripts = {}
    for name, chunks in expected.items():
        path = work / name
        if not path.is_file() or path.read_bytes() != b"".join(chunks):
            failures.append("Independent byte comparison failed for " + name)
        if path.is_file():
            transcripts[name] = {"bytes": path.stat().st_size, "sha256": file_hash(path)}
    log = (work / "console.log").read_text()
    mode = int(args.fault_last_ack)
    markers = [f"TEXT_ROW query={q} projection_acks=32 reads=512 writes={128-int(bool(i and mode))} "
               f"jobs=16 packets=16 error={int(bool(i and mode))}" for i, q in enumerate(QUERIES)]
    mixed_markers = [f"MIXED_OUTPUT_ROW query={q} root={root} tag={0x50540000+index:08x} epoch=42f2 "
                     f"acks={128-int(bool(i and mode))} error={int(bool(i and mode))}"
                     for i,(q,root,index) in enumerate(((0,0,241),(246,581,246)))] if args.mixed_row else []
    if (code or re.search(r"\*[EF],|Assertion failed", log, re.I) or
        re.findall(r"^MIXED_OUTPUT_ROW .+$",log,re.M) != mixed_markers or
        re.findall(r"^TEXT_ROW .+$", log, re.M) != markers or
        re.findall(r"^TEXT_DONE .+$", log, re.M) != [f"TEXT_DONE mode={mode}"] or
        len(re.findall(r"^Simulation complete via \$finish\(1\) at time \d+ (?:PS|NS) \+ 0$", log, re.M)) != 1):
        failures.append("Native simulator status, assertions, ordered terminals, or final completion")
    for name, sha in pins.items():
        if file_hash(ROOT / name) != sha:
            failures.append("Input or source changed during replay: " + name)
    result = dict(passed=not failures, errors=failures, native_exit=code, wall_seconds=wall, query=list(QUERIES),
                  original_positions=[0, 581], fault_on_last_suffix_ack=bool(mode), production_mixed_row=args.mixed_row, transcripts=transcripts,
                  input_boundary="Confirmed archived context codes and units for two rows from one layer-19 frame")
    (work / "verification.json").write_text(json.dumps(result, indent=2) + "\n")
    print(json.dumps(result), flush=True)
    return int(bool(failures))


if __name__ == "__main__":
    raise SystemExit(main())
