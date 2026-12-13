#!/usr/bin/env python3
"""Build simulation-only, fault-free views from the six qualified memory models.

The five single-port models expose a fault-slot count. Setting it to zero
makes the six table scans execute zero iterations, including the two lookup
functions that start from false. The dual-port view has no fault table.
"""
import argparse
import hashlib
import json
import mmap
import re
from pathlib import Path
from tempfile import TemporaryDirectory


CANDIDATE_SHA256 = "e4cefe18d970aac0438ac17f3619b96e652a07904ded48858e6d66a4b413264e"
SUFFIX = "_130a_ssg0p9v125c.v"
VIEW_HASHES = {
    "ts5n28hpcpsvta8x80m2fw": "2c5bf97b4a0f8d650ccea53186a4ad69ff17104660cecb5c94c48fa05061cbb4",
    "ts5n28hpcpsvta16x80m2fw": "028d469113eef1eb1a9da1ac3b1f29bf1a3c332f8e8be6713eb3215bc8bf25fb",
    "ts5n28hpcpsvta24x128m2fw": "9a07aaf29581e7cd251e2f2ad06789e7374524349935765e1c06361918f344af",
    "ts5n28hpcpsvta32x128m2fw": "7766be755fe81c32f4e6c8883cb2d3c9becf85968e92b427d34257deffd81876",
    "ts5n28hpcpsvta512x64m4f": "4651bce20c72876da544a512c1fc75c1fa53c618c179dce33e6ddee5b01be865",
    "ts6n28hpcpsvta16x128m2f": "04737e3200eb07c6ee106240db70ca8da64916b47c18e059808c37262550895d",
}
ORIGINAL = b"parameter numStuckAt = 20;"
QUALIFIED = b"parameter numStuckAt = 0;"
LOOP = b"for (i = 0; i < numStuckAt; i = i + 1)"
GUARD = b"if ( isStuckAt0(iA) || isStuckAt1(iA) ) begin"
# Reject token construction and implicit source imports in consumers. The
# scanner can only certify the supplied HDL. It ignores comments and strings.
CONSUMER_TOKENS = (b"injectSA", b"numStuckAt", b"`include", b"``", b"TSMC_INITIALIZE_FAULT")
VERILOG_NONCODE = re.compile(rb'//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\])*"', re.S)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def require(condition, message):
    if not condition:
        raise ValueError(message)


def qualify_model(name, source):
    stem = name.removesuffix(SUFFIX)
    require(name == stem + SUFFIX and stem in VIEW_HASHES, f"unknown model {name}")
    digest = sha(source)
    require(digest == VIEW_HASHES[stem], f"{name}: input view digest mismatch")
    code = VERILOG_NONCODE.sub(b" ", source)
    module = stem.upper().encode()
    expected_modules = [module, module + b"_Int_Array"] if stem.startswith("ts6") else [module]
    require(re.findall(rb"(?m)^\s*module\s+(\w+)", code) == expected_modules,
            f"{name}: module identity mismatch")
    proof = {"module": stem.upper(), "source_sha256": digest}
    if stem.startswith("ts6"):
        require(not re.search(rb"numStuckAt|injectSA|stuckAt|isStuckAt|getStuckAt|combineErrors", code),
                f"{name}: unexpected dual-port fault mechanism")
        return source, dict(proof, view_sha256=digest, changed_defaults=0, bounded_table_scans=0)

    require(source.count(ORIGINAL) == 1 and code.count(ORIGINAL) == 1
            and source.count(QUALIFIED) == 0, f"{name}: ambiguous declaration")
    require(code.count(b"numStuckAt") == 26 and code.count(LOOP) == 6
            and code.count(b"task injectSA;") == 1 and code.count(GUARD) == 1,
            f"{name}: different fault-table structure")
    for bit in (b"0", b"1"):
        predicate = b"isStuckAt" + bit
        lookup = b"getStuckAt" + bit + b"Index"
        require(b"stuckAt" + bit + b"Addr [numStuckAt:0];" in code
                and b"stuckAt" + bit + b"Bit [numStuckAt:0];" in code
                and code.count(b"function [numStuckAt-1:0] " + lookup + b";") == 1
                and code.count(lookup) == 3,
                f"{name}: unexpected fault-index use")
        body = code.split(b"function " + predicate + b";", 1)[1].split(b"endfunction", 1)[0]
        expected = [b"flag = 0;", LOOP, b"if (stuckAt" + bit + b"Addr[i] === addr)",
                    b"flag = 1;", predicate + b" = flag;"]
        for part in expected:
            require(body.count(part) == 1, f"{name}: different fault lookup")
            body = body.split(part, 1)[1]
    start = source.index(ORIGINAL)
    view = source[:start] + QUALIFIED + source[start + len(ORIGINAL):]
    require(view.replace(QUALIFIED, ORIGINAL, 1) == source, f"{name}: reverse edit failed")
    return view, dict(proof, view_sha256=sha(view), changed_defaults=1, bounded_table_scans=6,
                      source_default=20, view_default=0, declaration_byte_offset=start)


MACRO_PARAMETER = re.compile(rb"\bTS[56]N28HPCPSVTA\w*\s*#", re.I)


def check_tokens(path, data):
    present = [token for token in CONSUMER_TOKENS if data.find(token) >= 0]
    has_parameter_list = data.find(b"#") >= 0 and MACRO_PARAMETER.search(data) is not None
    if not present and not has_parameter_list:
        return
    code = VERILOG_NONCODE.sub(b" ", data)
    require(not MACRO_PARAMETER.search(code), f"{path}: memory parameter overrides are unsupported")
    for token in present:
        if token == b"numStuckAt":
            # A consumer may print or compare the selected default.
            reads = re.sub(rb"\b[\w$]+\s*\.\s*numStuckAt\s*(?=[,)]|===?|!==?)",
                           b"READ_ONLY_PARAM", code)
            require(token not in reads, f"{path}: possible fault-count override")
        else:
            require(token not in code, f"{path}: disallowed HDL token {token.decode()}")


def scan_consumer(path):
    path = Path(path)
    with path.open("rb") as f:
        require(f.seek(0, 2) > 0, f"{path}: empty consumer")
        with mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as data:
            digest = sha(data)
            check_tokens(path, data)
    return {"path": str(path), "sha256": digest}


def qualify(memory_views, candidate, consumers, output=None):
    """Validate input identities and consumer HDL. Optionally publish six views."""
    paths = [Path(path) for path in memory_views]
    require(sorted(p.name for p in paths) == sorted(stem + SUFFIX for stem in VIEW_HASHES),
            "expected exactly six distinct qualified memory views")
    require(consumers, "supply the consuming testbench")
    candidate_proof = scan_consumer(candidate)
    require(candidate_proof["sha256"] == CANDIDATE_SHA256, "mapped candidate digest mismatch")
    consumer_proofs = [scan_consumer(path) for path in consumers]
    models, outputs = {}, {}
    for path in sorted(paths, key=lambda p: p.name):
        outputs[path.name], models[path.name] = qualify_model(path.name, path.read_bytes())
    report = {"schema": "tri_oracle_fault_free_simulation_views_v1",
              "scope": "Unit-delay functional simulation with fault injection inactive",
              "candidate": candidate_proof, "consumers": consumer_proofs, "models": models,
              "changed_defaults": sum(m["changed_defaults"] for m in models.values()),
              "bounded_table_scans": sum(m["bounded_table_scans"] for m in models.values())}
    if output is not None:
        output = Path(output)
        require(not output.exists() and not output.is_symlink(), f"output already exists: {output}")
        with TemporaryDirectory(dir=output.parent) as tmp:
            staged = Path(tmp) / "views"
            staged.mkdir()
            for filename, data in outputs.items():
                (staged / filename).write_bytes(data)
            (staged / "certificate.json").write_text(json.dumps(report, indent=2) + "\n")
            staged.rename(output)
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--memory-view", action="append", required=True, type=Path)
    parser.add_argument("--candidate", required=True, type=Path)
    parser.add_argument("--consumer", action="append", required=True, type=Path)
    destination = parser.add_mutually_exclusive_group(required=True)
    destination.add_argument("--output", type=Path)
    destination.add_argument("--check-only", action="store_true")
    args = parser.parse_args()
    report = qualify(args.memory_view, args.candidate, args.consumer, args.output)
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
