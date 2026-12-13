"""Check the repaired protected-library interface in isolation, before top elaboration."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess


LEAF = "tri_oracle_raw32_residual_commit_frame_v4"
TOP = "probe_mapped_residual_interface"
EXPECTED = {
    "original_mapped": "63aa69e5af23f03a4b4b42ee1e3ce306575d70cd330a87164acc5f4e310808a4",
    "bad_wrapper": "b75f0099785b8865ea505b72489deaf546e22c94cd5ad3cf788db95bf3ca6eb7",
    "leaf_cpp": "37ea470634e5cdf0c44522fd610b4a373c856b956f166265cade52b042dcf70f",
}
RANGE = r"(?:\[(\d+):(\d+)\]\s+)?"
IDENT = r"(?:\\[A-Za-z_]\w*(?:\[\w+\])+|[A-Za-z_]\w*)"


def require(ok, message):
    if not ok:
        raise ValueError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def port_shape(begin, end):
    return (int(begin), int(end)) if begin is not None else None


def original_ports(header):
    signature, declarations = header.split(");", 1)
    lead = "module " + LEAF + "("
    require(signature.startswith(lead), "Missing mapped signature")
    ordered = [word.strip() for word in signature[len(lead):].split(",")]
    ports = {}
    for statement in declarations.strip().rstrip(";").split(";"):
        m = re.fullmatch(r"(input|output)\s+" + RANGE + r"(.+)", statement.strip(), re.S)
        require(m, "Unrecognized mapped declaration: " + statement[:90])
        for word in m[4].split(","):
            name = word.strip()
            require(re.fullmatch(IDENT, name) and name not in ports, "Malformed or repeated mapped pin " + name)
            ports[name] = (m[1], port_shape(m[2], m[3]))
    require(set(ordered) == set(ports) and len(ordered) == len(ports), "Incomplete original declarations")
    return ordered, ports


def ansi_port(declaration):
    m = re.fullmatch(r"(input|output)\s+logic\s+" + RANGE + "(" + IDENT + ")", declaration.strip())
    require(m, "Malformed protected-library port " + declaration[:100])
    return m[4], (m[1], port_shape(m[2], m[3]))


def check_wrapper_header(fixed, ordered, ports):
    m = re.search(r"^module " + LEAF + r"\s*\((.*?)\);", fixed, re.M | re.S)
    require(m, "Missing fixed wrapper signature")
    actual = [ansi_port(word) for word in m[1].split(",")]
    require(actual == [(name, ports[name]) for name in ordered],
            "Protected interface differs from original mapped direction, packed range, name or order")


def check_dpi(fixed, cpp, ports):
    # In C linkage, names identify the signals during this independent check, but
    # the actual binary interface depends on argument order, direction and type.
    stem = LEAF + "_protectlib_"
    imports = re.findall(r'import "DPI-C" function (\w+) ' + stem + r"(\w+)\s*\((.*?)\);", fixed, re.S)
    exports = re.findall(r"^    (void\*?|long long) " + stem + r"(\w+)\s*\(([^()]+)\)\s*\{", cpp, re.M)
    parsed = {name: (rtype, args.split(",")) for rtype, name, args in exports}
    required = {"check_hash", "create", "final", "combo_update", "seq_update", "combo_ignore"}
    require(len(imports) == len(exports) == len(required) and set(parsed) == {v[1] for v in imports} == required,
            f"Incomplete C linkage: imports={[v[1] for v in imports]}, exports={[v[1] for v in exports]}")
    counts = {}
    scalar_parameter = {
        "int protectlib_hash__V": "int protectlib_hash__V",
        "string scope__V": "const char* scopep__V",
        "chandle handle__V": "void* vhandlep__V",
    }
    for ret, function, args in imports:
        cret, cargs = parsed[function]
        vargs = [s.strip() for s in args.split(",")]
        require({"void": "void", "chandle": "void*", "longint": "long long"}[ret] == cret and
                len(cargs) == len(vargs), "C/C++ return type or parameter count differs for " + function)
        for varg, carg in zip(vargs, cargs):
            if varg in scalar_parameter:
                expected = scalar_parameter[varg]
            else:
                name, shape = ansi_port(varg)
                require(shape == ports.get(name), "C import references an incompatible mapped pin " + name)
                direction, bounds = shape
                cname = name.lstrip("\\").replace("__", "___05F").replace("[", "__05b").replace("]", "__05d")
                if bounds is None:
                    ctype = "svLogic" if direction == "input" else "svLogic*"
                else:
                    ctype = "const svLogicVecVal*" if direction == "input" else "svLogicVecVal*"
                expected = ctype + " " + cname
            require(" ".join(carg.split()) == expected, "C parameter mismatch in " + function + ": " + expected)
        counts[function] = len(vargs)
    svhash = re.findall(r"localparam int protectlib_hash__V = 32'd(\d+);", fixed)
    chash = re.findall(r"const int expected_hash__V = (\d+)U;", cpp)
    require(svhash == chash and len(chash) == 1, "Wrapper and library compatibility hashes differ")
    return counts


def make_harness(ordered, ports):
    declarations, connections = [], []
    for index, name in enumerate(ordered):
        _, bounds = ports[name]
        packed = "[{}:{}] ".format(*bounds) if bounds else ""
        signal = "probe_pin_" + str(index)
        declarations.append("  wire " + packed + signal + ";")
        connections.append("    ." + name + " (" + signal + ")")
    return ("\x60timescale 1ns/1ps\nmodule " + TOP + ";\n" + "\n".join(declarations) +
            "\n  " + LEAF + " device (\n" + ",\n".join(connections) + "\n  );\nendmodule\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("original-mapped", "bad-wrapper", "fixed-wrapper", "leaf-cpp", "work", "evidence", "tool"):
        parser.add_argument("--" + name, type=Path, required=True)
    options = parser.parse_args()
    pinned = {}
    for name, expected in EXPECTED.items():
        raw = getattr(options, name).read_bytes()
        require(digest(raw) == expected, "Source from the earlier build differs: " + name)
        if name == "original_mapped":
            marker = raw.index(b"\n  wire ")
            raw = raw[:marker]
        pinned[name] = raw.decode("ascii")
    fixed_bytes = options.fixed_wrapper.read_bytes()
    fixed = fixed_bytes.decode("ascii")
    require(digest(fixed_bytes) != EXPECTED["bad_wrapper"], "Wrapper was not repaired")
    ordered, ports = original_ports(pinned["original_mapped"])
    check_wrapper_header(fixed, ordered, ports)
    dpi = check_dpi(fixed, pinned["leaf_cpp"], ports)
    require(options.evidence.is_dir(), "Missing phase evidence directory")
    options.work.mkdir()
    harness = options.work / (TOP + ".sv")
    harness.write_text(make_harness(ordered, ports))
    records = {}
    for tag, wrapper in (("negative", options.bad_wrapper), ("repaired", options.fixed_wrapper)):
        log = options.evidence / ("residual-wrapper-lint-" + tag + ".log")
        command = [str(options.tool), "--lint-only", "--timing", "--threads", "80",
                   "--top-module", TOP, "--Mdir", str(options.work / tag), "-Wno-fatal",
                   "-Werror-IMPLICIT", "-Werror-PINMISSING",
                   "-Werror-WIDTHEXPAND", "-Werror-WIDTHTRUNC", str(wrapper), str(harness)]
        with log.open("xb") as stream:
            outcome = subprocess.run(command, stdout=stream, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
        raw_log = log.read_bytes()
        output = raw_log.decode(errors="replace")
        if tag == "negative":
            require(outcome.returncode != 0 and re.search(r"%Error: .*:1331:\d+: syntax error", output)
                    and "held_frame[intermediate_bytes]_combo__V" in output, "Wrong negative-control failure")
        else:
            require(outcome.returncode == 0 and "%Error" not in output, "Repaired wrapper failed; see " + str(log))
        records[tag] = {"exit": outcome.returncode, "log": log.name, "sha256": digest(raw_log), "argv": command}
    result = {"passed": True, "verified_original_sha256": EXPECTED, "fixed_wrapper_sha256": digest(fixed_bytes),
              "named_pins": len(ordered), "escaped_pins": sum(name.startswith("\\") for name in ordered),
              "dpi_parameter_counts": dpi, "harness_sha256": digest(harness.read_bytes()), "native_lint": records}
    with (options.evidence / "residual-wrapper-probe.json").open("x") as stream:
        stream.write(json.dumps(result, indent=2, sort_keys=True) + "\n")
    print("RESIDUAL_WRAPPER_PROBE_PASS pins=" + str(len(ordered)))


if __name__ == "__main__":
    main()
