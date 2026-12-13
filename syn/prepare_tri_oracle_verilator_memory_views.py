"""Prepare private SRAM model views with an equivalent scalar high-impedance test.

A scalar case equality to Z is true exactly when the bit is unknown and differs
from X by case inequality. Some simulators infer a bidirectional interface from
the former spelling on an input port. Only the enumerated one-bit reads in the
six original, digest-bound models may change. All other bytes must round-trip.
"""

import argparse
import hashlib
import json
import os
from collections import Counter
from pathlib import Path
import re
import tempfile


INVENTORY_SHA256 = "faf6a3465cf73c0495e8ddd583378b8de5be6a913ccd7ea6c9824ac8bddc8ed7"
MODEL_SHA256 = {
    "ts5n28hpcpsvta16x80m2fw_130a_ssg0p9v125c.v": "09182b4b33cb690bc07ff492da516657fc83f47f7d8688c1584d416d19587bc4",
    "ts5n28hpcpsvta24x128m2fw_130a_ssg0p9v125c.v": "b61ca63d2905d2db2eaf76f8c5bb4f7f6de6f685e44aa8723a3ceca1a6e40b9f",
    "ts5n28hpcpsvta8x80m2fw_130a_ssg0p9v125c.v": "2dbfa254b4c83b4628e68d2543e118ab0fcc519603613800bb144498301fdb42",
    "ts5n28hpcpsvta512x64m4f_130a_ssg0p9v125c.v": "a259b839988408befc7daf328fea805d86ba0a3d482b8732754066e42b84241e",
    "ts6n28hpcpsvta16x128m2f_130a_ssg0p9v125c.v": "96f12d5a8d0aa0867940ee5b2e8429438961947168de64d0889291dfd0c10a8e",
    "ts5n28hpcpsvta32x128m2fw_130a_ssg0p9v125c.v": "899d9fc175509df34d32e84df004a2dd2b59360dfd2cc18a9564c8d23b3e71e5",
}
ALIAS_DRIVERS = {
    "CLK_i": b"buf (CLK_i, CLK);",
    **{name: f"assign {name}=1'b0;".encode() for name in ("SD_i", "DSLP_i", "SLP_i")},
}
# Explicit port widths and expected original predicate totals, also checked per bit.
SINGLE = {
    "TS5N28HPCPSVTA16X80M2FW": (4, 80, True, 672),
    "TS5N28HPCPSVTA24X128M2FW": (5, 128, True, 1060),
    "TS5N28HPCPSVTA8X80M2FW": (3, 80, True, 668),
    "TS5N28HPCPSVTA512X64M4F": (9, 64, False, 308),
    "TS5N28HPCPSVTA32X128M2FW": (5, 128, True, 1060),
}
DUAL = "TS6N28HPCPSVTA16X128M2F"
BIT = rb"(?P<bit>(?P<name>[A-Za-z_]\w*)(?:\[(?P<index>[0-9]+)\])?)"
PREDICATE = re.compile(rb"(?<![\w$.])" + BIT + rb" === 1'bz\b")
REPLACEMENT = re.compile(rb"\(\$isunknown\(" + BIT + rb"\) && \((?P=bit) !== 1'bx\)\)")
Z_LITERAL = re.compile(rb"(?i)(?<![\w$])(?:\d+)?'s?[bho][\da-f_x?]*z[\da-f_xz?]*\b")


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def scalar_proof():
    table = {}
    for bit in ("0", "1", "x", "z"):
        case_equal_z = bit == "z"
        is_unknown = bit in ("x", "z")
        case_unequal_x = bit != "x"
        replacement = is_unknown and case_unequal_x
        require(case_equal_z == replacement, f"Truth-table mismatch for {bit}")
        table[bit] = [int(case_equal_z), int(replacement)]
    return table


def check_sram(module, original):
    if module in SINGLE:
        address, data, mask, total = SINGLE[module]
        ports = {"D": data, "A": address, "CLK": 1, "CEB": 1, "WEB": 1}
        if mask:
            ports["BWEB"] = data
        for name, width in ports.items():
            shape = b"" if width == 1 else f"[{width-1}:0] ".encode()
            require(b"input " + shape + name.encode() + b";" in original, f"{module}.{name} declaration changed")
        for name, driver in ALIAS_DRIVERS.items():
            require(original.count(driver) == 1 and b"wire " + name.encode() + b";" in original,
                    f"{module}.{name} is not the expected scalar alias")
        repetitions = {name: 4 for name in ports}
        for name in ALIAS_DRIVERS:
            ports[name] = 1
            repetitions[name] = 1
    else:
        require(module == DUAL, "Unexpected foundry model")
        total = 688
        ports = {"AA": 4, "AB": 4, "D": 128, "CLKR": 1, "CLKW": 1}
        repetitions = {"AA": 5, "AB": 5, "D": 5, "CLKR": 4, "CLKW": 4}
        for name, width in ports.items():
            vector = {4: rb"\[M-1:0\]\s+", 128: rb"\[N-1:0\]\s+", 1: b""}[width]
            require(re.search(rb"(?m)^\s*input\s+" + vector + name.encode() + b";", original),
                    f"{module}.{name} declaration changed")
    expected = Counter()
    for name, width in ports.items():
        for index in range(width):
            term = name if width == 1 else f"{name}[{index}]"
            expected[term] = repetitions[name]
    matches = list(PREDICATE.finditer(original))
    observed = Counter(m["bit"].decode() for m in matches)
    require(observed == expected and len(matches) == total and len(Z_LITERAL.findall(original)) == total,
            f"{module} high-impedance checks disagree with the reviewed source")
    require(not REPLACEMENT.search(original), "Original contains a replacement marker")
    view = PREDICATE.sub(lambda m: b"($isunknown(" + m["bit"] + b") && (" + m["bit"] + b" !== 1'bx))", original)
    restored, n = REPLACEMENT.subn(lambda m: m["bit"] + b" === 1'bz", view)
    require(n == total and restored == original and not Z_LITERAL.search(view), "Non-predicate text changed")
    edits = b"".join(f"{m.start()}:{m.end()}:".encode() + m["bit"] + b"\n" for m in matches)
    info = {"module": module, "source_sha256": digest(original), "view_sha256": digest(view),
            "reverse_normalized_sha256": digest(restored), "edit_sites_sha256": digest(edits),
            "predicate_count": n, "sites_by_signal": dict(sorted(Counter(m["name"].decode() for m in matches).items()))}
    return view, info


def locate_models(model_root):
    """Return only exact licensed inputs; certificate names are independent of the user's layout."""
    require(model_root.is_dir(), f"Model directory does not exist: {model_root}")
    found = {}
    for path in model_root.rglob("*.v"):
        name = path.name
        if name in MODEL_SHA256 and name not in found and path.is_file() and digest(path.read_bytes()) == MODEL_SHA256[name]:
            found[name] = (path, MODEL_SHA256[name])
            if len(found) == len(MODEL_SHA256):
                break
    require(found.keys() == MODEL_SHA256.keys(),
            "Missing exact native models: " + ", ".join(sorted(MODEL_SHA256.keys() - found.keys())))
    return found


def prepare(root, inventory=None, *, model_root=None):
    require((inventory is None) != (model_root is None), "Choose an inventory or a licensed model directory")
    if inventory is not None:
        raw = inventory.read_bytes()
        require(digest(raw) == INVENTORY_SHA256, "Memory model inventory identity mismatch")
        refs = json.loads(raw)["evidence_sha256"]
        models = {p: (root / p, h) for p, h in refs.items() if "/VERILOG/" in p and p.endswith(".v")}
        binding = {"inventory_sha256": INVENTORY_SHA256}
    else:
        models = locate_models(model_root)
        binding = {"source_binding": "pinned_foundry_model_sha256"}
    require(len(models) == 6, "Expected all six native SRAM models")
    output = {}
    certificate = {"schema": "tri_oracle_verilator_memory_views_v1", **binding,
                   "original_test": "bit === 1'bz", "equivalent_test": "($isunknown(bit) && (bit !== 1'bx))",
                   "truth_table_original_then_equivalent": scalar_proof(), "models": {}}
    for rel, (path, expected) in sorted(models.items()):
        contents = path.read_bytes()
        require(digest(contents) == expected, f"Original foundry file differs: {rel}")
        module = re.search(rb"(?m)^module\s+(\w+)\s*\(", contents)
        require(module, f"Missing top module in {rel}")
        view, info = check_sram(module[1].decode(), contents)
        require(path.name not in output, "Duplicate generated name")
        output[path.name] = view
        certificate["models"][rel] = {**info, "view": path.name}
    require({v["module"] for v in certificate["models"].values()} == set(SINGLE) | {DUAL},
            "Foundry model coverage differs")
    output["certificate.json"] = (json.dumps(certificate, indent=2, sort_keys=True) + "\n").encode()
    return output


def publish(target, files):
    if target.exists():
        require(target.is_dir() and not target.is_symlink() and {x.name for x in target.iterdir()} == set(files),
                "Existing memory view directory differs")
        for name, data in files.items():
            p = target / name
            require(not p.is_symlink() and p.is_file() and p.read_bytes() == data,
                    f"Existing memory view differs: {name}")
        return
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=target.parent) as temporary:
        stage = Path(temporary) / "views"
        stage.mkdir(mode=0o700)
        for name, data in files.items():
            (stage / name).write_bytes(data)
        os.rename(stage, target)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", type=Path, default=Path(__file__).resolve().parents[1])
    sources = parser.add_mutually_exclusive_group(required=True)
    sources.add_argument("--inventory", type=Path, help="Original experiment's digest-bound native model inventory")
    sources.add_argument("--model-root", type=Path, help="Directory containing the six licensed native models (searched recursively)")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check-only", action="store_true")
    mode.add_argument("--output", type=Path, help="Private generated models and certificate")
    args = parser.parse_args()
    root = args.project_root.resolve()
    files = prepare(root, args.inventory, model_root=args.model_root)
    if args.output:
        # Resolve the parent but keep the final component available for symlink checks.
        target = args.output.parent.resolve() / args.output.name
        require(target.is_relative_to((root / ".cache").resolve()) and not target.is_symlink(),
                "Write foundry views only inside the private project cache")
        publish(target, files)
    info = json.loads(files["certificate.json"])
    print(json.dumps({"models": len(info["models"]), "predicates": sum(x["predicate_count"] for x in info["models"].values()),
                      "certificate_sha256": digest(files["certificate.json"])}, sort_keys=True))


if __name__ == "__main__":
    main()
