"""Pack the same-delay bit updates in the qualified TS6 native read process.

This optional private view changes only the two read-output loops in one pinned
model. Its contract covers the 1R/1W memory's functional pins after the native
output delay. Source is restored byte-for-byte to verify every edit.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import tempfile


NAME = "ts6n28hpcpsvta16x128m2f_130a_ssg0p9v125c.v"
PREVIOUS = "981daadb64d521167c850d7e7ab7754312b4db7fd9335d922851a7c84c775c97"
# Same six full source and reverse-reconstruction proofs, keyed by model basename.
MODEL_ROOT_CERTIFICATE = "dff968229a96cdc8e0390c71dc49a2530144b62552374c3757f76cd58e5a4c48"
SOURCE = "d24e055702ec23b24075af58f4c0571099aef24798191b1e5470a1a194666293"
ORIGINAL = "96f12d5a8d0aa0867940ee5b2e8429438961947168de64d0889291dfd0c10a8e"
SECTIONS = (
    (13715, 13724, "8445dc5192618ab0d180adfcf1bb13fb446ed7789b53b456d6593bd0962ba88f", b"dbuf"),
    (13745, 13746, "8214d4d26b89de1705b26edf0fe8c210af239995c9ca739e625c90b05fcb3034", b"{Ndata{1'bx}}"),
)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def prepare(views):
    before = (views / "certificate.json").read_bytes()
    parent_sha = sha(before)
    require(parent_sha in (PREVIOUS, MODEL_ROOT_CERTIFICATE), "Wrong native high-impedance predicate certificate")
    models = json.loads(before)["models"]
    if parent_sha == MODEL_ROOT_CERTIFICATE:
        for name, record in models.items():
            require(sha((views / name).read_bytes()) == record["view_sha256"], f"Missing or modified staged view: {name}")
    records = [p for p in models.values() if p["view"] == NAME]
    require(len(records) == 1 and records[0]["source_sha256"] == ORIGINAL and records[0]["view_sha256"] == SOURCE,
            "Unexpected dual-port source binding")
    source = (views / NAME).read_bytes()
    require(sha(source) == SOURCE, "Wrong dual-port input view")
    active = re.sub(rb"//[^\n]*|/\*.*?\*/", b"", source, flags=re.S)
    parent, sep, child = active.partition(b"module TS6N28HPCPSVTA16X128M2F_Int_Array (")
    require(sep and b"Int_Array #(1,1,W,N,M,MES_ALL) MX" in parent and
            all(re.search(rb"parameter\s+" + k + rb"\s*=\s*" + n + b";", parent)
                for k, n in ((b"W", b"16"), (b"N", b"128"), (b"M", b"4"))), "Changed macro specialization")
    require(b"parameter dly = 0.000;" in child and b"reg [Ndata-1:0] dbuf;" in child and
            b"iw_r = ip_r * Ndata;" in child and b"always @(RDB or AR)" in child, "Changed read geometry")
    # Outside the three assignments Q appears only in the submodule port list, declarations and the redundant test.
    references = [line.strip() for line in child.splitlines() if re.search(rb"\bQ\b", line)]
    require(len(references) == 7 and references.count(b"Q[iw_r+ib_r] <= #(dly) dbuf[ib_r];") == 2 and
            references.count(b"Q[iw_r+ib_r] <= #(dly) 1'bx;") == 1 and
            b"if (Q[iw_r+ib_r] == dbuf[ib_r])" in references, "Different Q readers or drivers")
    observed_port = [line.strip() for line in parent.splitlines() if re.search(rb"\bQL\b", line)]
    require(len(observed_port) == 4 and b"bQ = QL;" in observed_port and b"always @(RDB or QL)" in observed_port
            and b"#(SRAM_DELAY);" in parent.partition(b"always @(RDB or QL)")[2].partition(b"bQ = QL;")[0] and
            b"SRAM_DELAY = 0.0010;" in parent, "Unexpected consumer or output sampling delay")
    original_lines = source.splitlines(keepends=True)
    view = source
    edits = []
    for first, last, section_digest, data in SECTIONS:
        old = b"".join(original_lines[first-1:last])
        new = b"         Q[iw_r +: Ndata] <= #(dly) " + data + b";\n         ib_r = Ndata;\n"
        require(sha(old) == section_digest and view.count(old) == 1 and new not in view, "Unexpected read loop text")
        view = view.replace(old, new, 1)
        edits.append((old, new))
    reversed_source = view
    for old, new in reversed(edits):
        require(reversed_source.count(new) == 1, "Ambiguous replacement section")
        reversed_source = reversed_source.replace(new, old, 1)
    require(reversed_source == source, "Bytes outside the read loops changed")
    # One read port selects base zero. Indexed part-select maps src[j] to destination[base+j] for a +: slice.
    indices = [(j, 0 + j) for j in range(128)]
    require([dst for _, dst in indices] == list(range(128)) and len(set(indices)) == 128, "Overlapping read lanes")
    certificate = {
        "schema": "tri_oracle_ts6_packed_native_read_v1", "prior_certificate_sha256": parent_sha,
        "original_foundry_sha256": ORIGINAL, "source_sha256": SOURCE, "view": NAME, "view_sha256": sha(view),
        "reverse_source_sha256": sha(reversed_source), "source_ranges": [[s,e] for s,e,_,_ in SECTIONS],
        "original_section_sha256": [sha(old) for old,_ in edits], "replacement_section_sha256": [sha(new) for _,new in edits],
        "read_ports": 1, "write_ports": 1, "words": 16, "data_bits": 128, "address_bits": 4,
        "output_assignment_processes": 1, "inner_nba_delay_ns": 0, "outer_sample_delay_ns": 0.001,
        "assignment": "nonblocking in both forms", "final_loop_counter": 128,
        "lane_correspondence": "For j in [0,127], destination j gets the sampled dbuf[j], including X or Z. Invalid reads schedule X on each of the same 128 lanes.",
        "port_scope": "At macro pins after its UNIT_DELAY output sampling. No observer of internal per-bit delta events is claimed.",
    }
    return {NAME: view, "certificate.json": (json.dumps(certificate, sort_keys=True, indent=2)+"\n").encode()}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--views", required=True, type=Path, help="Existing first-stage memory views and certificate")
    parser.add_argument("--project-root", type=Path, default=Path(__file__).resolve().parents[1])
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--output", type=Path, help="New private directory for TS6 model and certificate")
    group.add_argument("--check-only", action="store_true")
    args = parser.parse_args()
    files = prepare(args.views)
    if args.output:
        dest = args.output.parent.resolve() / args.output.name
        require(dest.is_relative_to((args.project_root / ".cache").resolve()) and not dest.is_symlink(),
                "Use the private project cache")
        if dest.exists():
            require(dest.is_dir() and {p.name for p in dest.iterdir()} == set(files)
                    and all(not (dest / n).is_symlink() and (dest / n).read_bytes() == d for n,d in files.items()),
                    "Existing view directory differs")
        else:
            dest.parent.mkdir(parents=True, exist_ok=True)
            with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
                stage = Path(tmp)/"views"
                stage.mkdir(mode=0o700)
                for n, d in files.items():
                    (stage/n).write_bytes(d)
                os.rename(stage, dest)
    print(json.dumps({"view_sha256": sha(files[NAME]), "certificate_sha256": sha(files["certificate.json"])}, sort_keys=True))


if __name__ == "__main__":
    main()
