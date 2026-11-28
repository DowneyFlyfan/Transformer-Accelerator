"""Shared Xcelium source list and run-directory handling for attention tests."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import time

ROOT = Path(__file__).resolve().parents[1]


def fabric_sources():
    source = ROOT / "verilog/live_native_all_query_attention_frame/shared_sources.sv"
    lines = source.read_text().splitlines()
    last = lines.index('`include "verilog/tri_oracle_attention_projection_scale_quotient_first.sv"')
    return lines[:last + 1]


def file_hash(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def run_xcelium(output, top, lines, plusargs, metadata):
    output = output.resolve()
    if output.exists() or not output.is_relative_to(ROOT / ".cache"):
        raise ValueError("Use a fresh run directory under the project cache")
    bundle = "\n".join(lines) + "\n"
    names = re.findall(r'^`include "([^"]+)"$', bundle, re.M)
    sources = {name: file_hash(ROOT / name) for name in names}
    if len(sources) != len(names):
        raise ValueError("Duplicate source in Xcelium compile list")
    output.mkdir(parents=True)
    scratch = output / "scratch"
    scratch.mkdir()
    source = output / "sources.sv"
    source.write_text(bundle)
    argv = ["/opt/cadence/bin/xrun", "-64bit", "-sv", "-notimingchecks", "-xmerror", "RECOME",
            "-incdir", str(ROOT), "-top", top, str(source), *plusargs]
    (output / "command.json").write_text(json.dumps(dict(argv=argv, sources=sources, **metadata), indent=2) + "\n")
    env = os.environ.copy()
    for key in ("TMPDIR", "TMP", "TEMP", "CDS_TMP_DIR", "XDG_CACHE_HOME"):
        env[key] = str(scratch)
    start = time.monotonic()
    with (output / "console.log").open("x") as log:
        completed = subprocess.run(argv, cwd=output, env=env, stdout=log, stderr=subprocess.STDOUT)
    return {"exit": completed.returncode, "seconds": time.monotonic() - start}
