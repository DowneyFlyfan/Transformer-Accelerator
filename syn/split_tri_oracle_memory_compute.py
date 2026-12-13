"""Split mapped Tri-Oracle cores around their native timed memories for Verilator.

The shell retains the mapped external interface and the exact memory instances.
The child retains all original logic and connects through two private bit buses.
The verifier flattens both bus assignments back to original named net bits.
"""
import argparse
from collections import Counter, defaultdict
import hashlib
import json
from pathlib import Path
import re

from plan_tri_oracle_mapped_hierarchy import PINNED_MANIFEST, PINNED_NETLIST
from tri_oracle_mapped_module import INSTANCE, parse_module, pin_fields


CORE = "tri_oracle_sram_memory_compute"
CORES = (CORE, *(f"{CORE}_{n}" for n in range(284080, 284099)))
READ = "native_memory_read_bits"
DRIVE = "native_memory_drive_bits"
CHILD = "mem_logic"
SUFFIX = "_logic_cut"
IDENT = r"[A-Za-z_][A-Za-z0-9_$]*"
SIGNATURE = re.compile(rf"\s*module\s+({IDENT})\s*\(([^;]*)\)\s*;")
REF = re.compile(rf"({IDENT})(?:\s*\[(\d+)(?::(\d+))?\])?")
LITERAL = re.compile(r"(\d+)'[bB][01]+")
CLOCKS = {"CLK", "CLKW", "CLKR"}
PINS = {
    "TS5N28HPCPSVTA512X64M4F": dict(CLK=1, CEB=1, WEB=1, A=9, D=64, Q=64),
    "TS5N28HPCPSVTA32X128M2FW": dict(CLK=1, CEB=1, WEB=1, A=5, D=128, BWEB=128, Q=128),
    "TS6N28HPCPSVTA16X128M2F": dict(CLKW=1, WEB=1, AA=4, D=128, CLKR=1, REB=1, AB=4, Q=128),
}
BANKS = dict(zip(PINS, (2, 18, 8)))


def require(ok, message):
    if not ok:
        raise ValueError(message)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def parsed(name, data):
    text = data.decode("ascii")
    header = SIGNATURE.match(text)
    require(header and header[1] == name, f"Wrong module name: {name}")
    ordered = [p.strip() for p in header[2].split(",")]
    _, ports, nets, cells, assignments = parse_module(text, (0, len(text)))
    require(len(set(ordered)) == len(ports) == len(ordered) and set(ordered) == set(ports)
            and all(re.fullmatch(IDENT, pin) for pin in ordered), f"Invalid public ports: {name}")
    return text, header, ordered, ports, nets, cells, assignments


def expr_atoms(expr, nets):
    """Expand the candidate's concatenations, constant slices and unsigned literals MSB first."""
    expr = expr.strip()
    terms = expr[1:-1].split(",") if expr.startswith("{") and expr.endswith("}") else [expr]
    atoms = []
    for term in terms:
        term = term.strip()
        literal = LITERAL.fullmatch(term)
        if literal:
            atoms.extend([None] * int(literal[1]))
            continue
        ref = REF.fullmatch(term)
        require(ref and ref[1] in nets, f"Undeclared or unsupported memory connection: {term}")
        net, hi, lo = ref.groups()
        span = nets[net]
        if span is None:
            require(hi is None, f"Selected scalar: {term}")
            atoms.append((net, None))
            continue
        require(span[0] >= span[1], f"Unexpected ascending range: {net}")
        first, last = span if hi is None else (int(hi), int(lo or hi))
        require(span[0] >= first >= last >= span[1], f"Invalid memory connection bounds: {term}")
        atoms.extend((net, bit) for bit in range(first, last - 1, -1))
    return atoms


def memory_boundary(cells, ports, nets):
    memories = {}
    reads, drives = set(), set()
    referenced = set()
    for inst, (master, fields) in cells.items():
        if master not in PINS:
            require(not master.startswith(("TS5N", "TS6N")), f"Unknown memory model {master}")
            continue
        pins = pin_fields(fields)
        require(pins.keys() == PINS[master].keys(), f"Memory port mismatch: {inst}")
        for pin, actual in pins.items():
            bits = expr_atoms(actual, nets)
            require(len(bits) == PINS[master][pin], f"Pin width mismatch: {inst}.{pin}")
            if pin in CLOCKS:
                require(bits == [("clk", None)] and ports.get("clk") == ("input", None),
                        f"Clock is not directly forwarded: {inst}.{pin}")
            signals = [bit for bit in bits if bit is not None]
            referenced.update(name for name, _ in signals)
            if pin == "Q":
                require(len(bits) == len(signals) == len(set(bits)) and reads.isdisjoint(bits)
                        and all(net not in ports for net, _ in bits),
                        f"Aliased, constant or external memory output: {inst}.{pin}")
                reads.update(bits)
            else:
                drives.update(bit for bit in signals if bit[0] not in ports)
        memories[inst] = (master, fields)
    drives -= reads
    require(reads and drives, "Both directions require a private memory bus")
    return memories, reads, drives, referenced


def declaration(kind, name, span):
    size = "" if span is None else f"[{span[0]}:{span[1]}] "
    return f"  {kind} {size}{name};\n"


def bundle(bits):
    """Coalesce adjacent, descending selects of the same mapped net."""
    groups = defaultdict(list)
    for net, bit in bits:
        groups[net].append(bit)
    terms = []
    for name in sorted(groups):
        indices = groups[name]
        if indices == [None]:
            terms.append(name)
            continue
        ordered = sorted(indices, reverse=True)
        high = low = ordered[0]
        for bit in ordered[1:] + [None]:
            if bit == low - 1:
                low = bit
                continue
            select = str(low) if low == high else f"{high}:{low}"
            terms.append(f"{name}[{select}]")
            high = low = bit
    lines = [", ".join(terms[i:i + 8]) for i in range(0, len(terms), 8)]
    return "{" + ",\n       ".join(lines) + "}"


def split_core(name, source):
    text, head, ordered, ports, nets, cells, _ = parsed(name, source)
    for reserved in (READ, DRIVE, CHILD, name + SUFFIX):
        require(reserved not in text, f"Private name collision: {reserved}")
    memories, reads, drives, referenced = memory_boundary(cells, ports, nets)
    body = text[head.end():]
    raw = [m for m in INSTANCE.finditer(body) if m[2] in memories]
    require(len(raw) == len(memories), "Cannot recover every original memory statement")
    pure_body = body
    for m in reversed(raw):
        pure_body = pure_body[:m.start()] + pure_body[m.end():]
    before_end, end, trailing = pure_body.rpartition("endmodule")
    require(end and not trailing.strip(), "Missing or extra endmodule")

    rx, tx = bundle(reads), bundle(drives)
    rx_span, tx_span = (len(reads) - 1, 0), (len(drives) - 1, 0)
    logic_head = f"module {name}{SUFFIX}(" + ", ".join([*ordered, READ, DRIVE]) + ");\n"
    # Keep public declarations ahead of all wires, including the private ports:
    # the native-Verilator interface checker authenticates this mapped header.
    logic = (logic_head + declaration("input", READ, rx_span) + declaration("output", DRIVE, tx_span)
             + before_end + f"  assign {rx} = {READ};\n  assign {DRIVE} = {tx};\nendmodule\n")

    shell = [text[:head.end()] + "\n"]
    for pin in ordered:
        shell.append(declaration(ports[pin][0], pin, ports[pin][1]))
    for net in sorted(referenced - ports.keys()):
        shell.append(declaration("wire", net, nets[net]))
    shell.extend((declaration("wire", READ, rx_span), declaration("wire", DRIVE, tx_span),
                  f"  assign {READ} = {rx};\n  assign {tx} = {DRIVE};\n"))
    shell.extend(m[0] + "\n" for m in raw)
    bindings = ",\n       ".join(f".{p} ({p})" for p in [*ordered, READ, DRIVE])
    shell.append(f"  {name}{SUFFIX} {CHILD}({bindings});\nendmodule\n")
    return "".join(shell).encode("ascii"), logic.encode("ascii")


def verify_core(name, source, shell, logic):
    """Prove the shell/logic round trip, including original pin text and ordered bus bits."""
    source_text, head, order, ports, nets, cells, assigns = parsed(name, source)
    shell_text, shell_head, shell_order, s_ports, s_nets, s_cells, s_as = parsed(name, shell)
    _, _, leaf_order, l_ports, l_nets, l_cells, l_as = parsed(name + SUFFIX, logic)
    memories, reads, drives, referenced = memory_boundary(cells, ports, nets)
    extra = {READ: (len(reads) - 1, 0), DRIVE: (len(drives) - 1, 0)}
    require(shell_order == order and s_ports == ports, "Changed public interface")
    require(leaf_order == [*order, READ, DRIVE] and l_ports == {
        **ports, READ: ("input", extra[READ]), DRIVE: ("output", extra[DRIVE])}, "Wrong logic interface")
    require(l_nets == {**nets, **extra}, "Changed logic net declarations")
    shell_nets = {pin: nets[pin] for pin in referenced | ports.keys()}
    require(s_nets == {**shell_nets, **extra}, "Shell net declarations mismatch")
    shell_child = s_cells.pop(CHILD, None)
    require(shell_child and shell_child[0] == name + SUFFIX and
            {pin: val.strip() for pin, val in pin_fields(shell_child[1]).items()} ==
            {pin: pin for pin in leaf_order}, "Changed logic connection")
    require(s_cells == memories and l_cells == {k:v for k,v in cells.items() if k not in memories},
            "Changed memory or logic instance master, name, pin binding or expression")
    source_banks = [m[0] for m in INSTANCE.finditer(source_text, head.end()) if m[2] in memories]
    shell_banks = [m[0] for m in INSTANCE.finditer(shell_text, shell_head.end()) if m[2] in memories]
    require(source_banks == shell_banks and len(shell_banks) == len(memories),
            "Native memory statements differ from their mapped source bytes or source order")
    require(l_as[:-2] == assigns and len(s_as) == len(l_as) - len(assigns) == 2, "Changed continuous assignment")
    require(s_as[0][0].strip() == l_as[-2][1].strip() == READ and
            s_as[1][1].strip() == l_as[-1][0].strip() == DRIVE, "Wrong private bus direction")
    for expected, shell_expr, logic_expr in ((reads, s_as[0][1], l_as[-2][0]),
                                              (drives, s_as[1][0], l_as[-1][1])):
        a, b = expr_atoms(shell_expr, s_nets), expr_atoms(logic_expr, l_nets)
        require(a == b and len(a) == len(expected) and set(a) == expected,
                "Private bus does not restore every original bit exactly once")
    return dict(module=name, logic_module=name + SUFFIX, ports=len(order),
                native_memories=dict(Counter(master for master,_ in memories.values())),
                original_logic_instances=len(l_cells),
                original_standard_cells=sum(master.endswith("BWP12T40P140") for master,_ in l_cells.values()),
                memory_to_logic_bits=len(reads), logic_to_memory_bits=len(drives),
                memory_statements_sha256=sha("\n".join(source_banks).encode("ascii")),
                source_sha256=sha(source), shell_sha256=sha(shell), logic_sha256=sha(logic))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--library", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--module", choices=CORES)
    args = parser.parse_args()
    raw = (args.library / "manifest.json").read_bytes()
    require(sha(raw) == PINNED_MANIFEST, "Changed source manifest")
    manifest = json.loads(raw)
    require(manifest["source_sha256"] == manifest["concatenated_sha256"] == PINNED_NETLIST,
            "Wrong synthesis candidate")
    args.output.mkdir(exist_ok=False, parents=True)
    records = []
    for name in (args.module,) if args.module else CORES:
        entry = manifest["modules"][name]
        data = (args.library / entry["file"]).read_bytes()
        require(sha(data) == entry["sha256"], f"Changed mapped source: {name}")
        require(name + SUFFIX not in manifest["modules"], "Logic module collides with original library")
        shell, logic = split_core(name, data)
        row = verify_core(name, data, shell, logic)
        require(row["native_memories"] == BANKS, f"Unexpected native banks: {name}")
        (args.output / (name + ".v")).write_bytes(shell)
        (args.output / (name + SUFFIX + ".v")).write_bytes(logic)
        records.append(row)
    proof = dict(source_netlist_sha256=PINNED_NETLIST, module_manifest_sha256=PINNED_MANIFEST,
                 covered_cores=len(records), covered_native_memories=sum(sum(r["native_memories"].values())
                 for r in records), relocated_standard_cells=sum(r["original_standard_cells"] for r in records),
                 modules=records)
    (args.output / "shell-proof.json").write_text(json.dumps(proof, indent=2) + "\n")


if __name__ == "__main__":
    main()
