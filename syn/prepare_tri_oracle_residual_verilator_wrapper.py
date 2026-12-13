"""Restore escaped port identifiers in Verilator 5.048's residual-block wrapper.

Only the generated SystemVerilog wrapper changes. The synthesized module and its
generated C++ library are inputs. Write the result to a fresh path.
"""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path
import re


RESIDUAL = "tri_oracle_raw32_residual_commit_frame_v4"
# Original split Genus module, native wrapper and native C++ from run 05.
RESIDUAL_SHA256 = (
    "63aa69e5af23f03a4b4b42ee1e3ce306575d70cd330a87164acc5f4e310808a4",
    "b75f0099785b8865ea505b72489deaf546e22c94cd5ad3cf788db95bf3ca6eb7",
    "37ea470634e5cdf0c44522fd610b4a373c856b956f166265cade52b042dcf70f",
)
NAME = r"[A-Za-z_][A-Za-z_0-9$]*"
FIELD = NAME + r"(?:\[(?:[0-9]+|" + NAME + r")\])+"
SUFFIXES = ("_combo__V", "_seq__V", "_tmp__V")
RANGE = r"(?:\[(\d+):0\]\s*)?"
NATIVE_DECL = re.compile(r"(input|output)\s+logic\s+" + RANGE + r"(" + NAME + r"|" + FIELD + r")")
# Match comments and quoted text as opaque tokens. Consume the complete suffix
# so an unexpected suffix cannot be confused with a known base port.
TOKEN = re.compile(r'//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\])*"|(?<![\w$\\])' + FIELD + r"(?:[\w$]+)?", re.S)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def single(pattern, text):
    hits = list(re.finditer(pattern, text, re.S | re.M))
    require(len(hits) == 1, f"Expected one occurrence of {pattern}, found {len(hits)}")
    return hits[0]


def mapped_interface(module, name):
    signature = re.match(r"\s*module\s+" + name + r"\s*\(([^;]+)\);", module)
    require(signature, "Expected a mapped non-ANSI module declaration")
    names = [item.strip() for item in signature[1].split(",")]
    ports = {}
    declaration = re.compile(r"\s*(input|output)\s+" + RANGE + r"([^;]+);")
    offset = signature.end()
    while match := declaration.match(module, offset):
        direction, most_significant, group = match.groups()
        for port in group.split(","):
            token = port.strip()
            require(re.fullmatch(NAME, token) or
                    (token.startswith("\\") and re.fullmatch(FIELD, token[1:])),
                    f"Unexpected source port {token!r}")
            require(token not in ports, f"Duplicate source port {token}")
            ports[token] = (direction, int(most_significant or 0) + 1)
        offset = match.end()
    require(len(ports) == len(names) and ports.keys() == set(names), "Mapped declarations differ from signature")
    return {n.removeprefix("\\"): ports[n] for n in names}


def native_decl(text):
    parsed = NATIVE_DECL.fullmatch(text.strip())
    require(parsed, f"Unexpected wrapper port declaration {text!r}")
    direction, most_significant, name = parsed.groups()
    return name, direction, int(most_significant or 0) + 1


def check_dpi(module_name, wrapper, cpp, ports):
    """Verify all three positional interfaces, including each C++ parameter type."""
    sv_hash = single(r"localparam int protectlib_hash__V = 32'd(\d+);", wrapper)[1]
    cpp_hash = single(r"const int expected_hash__V = (\d+)U;", cpp)[1]
    require(sv_hash == cpp_hash, "Protected-library hashes disagree")
    functions = {}
    for mode in ("combo_update", "seq_update", "combo_ignore"):
        fn = module_name + "_protectlib_" + mode
        sv_return, c_return = ("void", "void") if mode == "combo_ignore" else ("longint", "long long")
        sv_params = single(r'import "DPI-C" function ' + sv_return + r" " + fn + r"\((.*?)\);", wrapper)[1]
        c_params = single(r"^\s*" + c_return + r" " + fn + r"\((.*?)\)\s*\{", cpp)[1]
        sv_items = [s.strip() for s in sv_params.split(",")]
        c_items = [s.strip() for s in c_params.split(",")]
        require(sv_items[0] == "chandle handle__V" and c_items[0] == "void* vhandlep__V"
                and len(sv_items) == len(c_items), f"Changed handle or argument count for {fn}")
        declared = set()
        for sv, c in zip(sv_items[1:], c_items[1:]):
            name, direction, width = native_decl(sv)
            require(ports.get(name) == (direction, width) and name not in declared, f"Bad {fn} port {name}")
            declared.add(name)
            if width == 1:
                c_type = "svLogic" if direction == "input" else "svLogic*"
            else:
                c_type = "const svLogicVecVal*" if direction == "input" else "svLogicVecVal*"
            # Verilator escapes a literal doubled underscore in its C++ mangling.
            encoded = name.replace("__", "___05F").replace("[", "__05b").replace("]", "__05d")
            require(c == f"{c_type} {encoded}", f"Mismatched C++ argument {c!r} for {fn} {name}")
        functions[mode] = len(declared)
    return {"protectlib_hash": int(sv_hash), "checked_function_arguments": functions}


def prepare(module: bytes, wrapper: bytes, cpp: bytes, module_name: str = RESIDUAL):
    require(re.fullmatch(NAME, module_name), "Invalid module name")
    digests = tuple(map(sha, (module, wrapper, cpp)))
    if module_name == RESIDUAL:
        require(digests == RESIDUAL_SHA256, "Residual source or original protected library has changed")
    text = wrapper.decode("ascii")
    ports = mapped_interface(module.decode("ascii"), module_name)
    header = single(r"^module " + module_name + r"\s*\((.*?)\);", text)
    declared = [native_decl(item) for item in header[1].split(",")]
    require(declared == [(name, *kind) for name, kind in ports.items()],
            "Generated module port name, direction, width or order differs from the synthesized module")
    record = check_dpi(module_name, text, cpp.decode("ascii"), ports)
    # Each output has three private signals. An input/output name that equals
    # any private name would make a name-based repair ambiguous.
    names = set(ports)
    accepted = {}
    for name, (direction, _) in ports.items():
        if "[" in name:
            accepted[name] = ""
        if direction == "output":
            for suffix in SUFFIXES:
                key = name + suffix
                require(key not in names, f"Private-name collision at {key}")
                names.add(key)
                if "[" in name:
                    accepted[key] = suffix
    require(accepted and "\\" not in text, "Expected a native wrapper with unescaped bracketed ports")
    counts = Counter()

    def escape(match):
        token = match[0]
        if token.startswith(("/", '"')):
            return token
        require(token in accepted, f"Unexpected bracketed expression {token!r}")
        counts[token] += 1
        return "\\" + token + " "

    repaired = TOKEN.sub(escape, text)
    require(counts.keys() == accepted.keys(), "Missing required bracketed ports or private signal names")
    require(all(counts[k] == 3 for k, suffix in accepted.items() if suffix),
            "Expected one declaration and two references for each private clocked output")
    restored = re.sub(r"\\([^\s]+) ", lambda m: m[1] if m[1] in accepted else m[0], repaired)
    require(restored == text, "Reverse substitution changed the original wrapper bytes")
    output = repaired.encode("ascii")
    record.update(module=module_name, module_sha256=digests[0], original_wrapper_sha256=digests[1],
                  cpp_sha256=digests[2], corrected_wrapper_sha256=sha(output), total_ports=len(ports),
                  escaped_ports=sum(1 for n in ports if "[" in n), repaired_occurrences=sum(counts.values()),
                  unique_identifiers=len(counts), reversed_wrapper_sha256=sha(restored.encode("ascii")))
    return output, record


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("module", "wrapper", "cpp", "output", "receipt"):
        parser.add_argument("--" + key, required=True, type=Path)
    parser.add_argument("--module-name", default=RESIDUAL)
    args = parser.parse_args()
    output, record = prepare(args.module.read_bytes(), args.wrapper.read_bytes(), args.cpp.read_bytes(),
                             args.module_name)
    with args.output.open("xb") as stream:
        try:
            stream.write(output)
            with args.receipt.open("x") as receipt:
                json.dump(record, receipt, sort_keys=True, indent=2)
                receipt.write("\n")
        except BaseException:
            args.output.unlink()
            raise


if __name__ == "__main__":
    main()
