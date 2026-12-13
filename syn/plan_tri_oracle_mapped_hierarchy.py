"""Plan timing-safe Verilator partitions from the authenticated Genus module library."""
import argparse
from collections import Counter
from functools import lru_cache
import hashlib
import json
from pathlib import Path
import re
import sys


NAME = rb"[A-Za-z_$][A-Za-z_0-9$]*"
INSTANCE = re.compile(rb"(" + NAME + rb")\s+(?:" + NAME + rb"|\\\S+)\s*\(")
MEMORY = re.compile(rb"TS[56]N28HPCPSVTA\d+X\d+M\d+FW?")
BRACKETED = re.compile(rb"\\" + NAME + rb"(?:\[(?:" + NAME + rb"|\d+)\])+")
PINNED_NETLIST = "e4cefe18d970aac0438ac17f3619b96e652a07904ded48858e6d66a4b413264e"
PINNED_MANIFEST = "f61c545ac8965eb9dffeedf2aa7a39451cde1ac43f487277d82dbd7793ea11f4"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def inventory(library):
    manifest_bytes = (library / "manifest.json").read_bytes()
    require(hashlib.sha256(manifest_bytes).hexdigest() == PINNED_MANIFEST, "Changed module manifest")
    manifest = json.loads(manifest_bytes)
    require(manifest["source_sha256"] == manifest["concatenated_sha256"] == PINNED_NETLIST, "Wrong mapped netlist")
    modules = manifest["modules"]
    result = {}
    combined = hashlib.sha256()
    for name in manifest["source_order"]:
        entry = modules[name]
        data = (library / entry["file"]).read_bytes()
        combined.update(data)
        require(hashlib.sha256(data).hexdigest() == entry["sha256"], f"Changed module {name}")
        module = re.search(rb"(?m)^\s*module\s+" + re.escape(name.encode()) + rb"\s*\(([^;]*)\);", data)
        require(module is not None, f"Missing mapped interface {name}")
        ports = [t.strip() for t in module[1].split(b",")]
        escaped = [t for t in ports if t.startswith(b"\\")]
        repairable = all(re.fullmatch(NAME, t) or BRACKETED.fullmatch(t) for t in ports)
        masters = Counter()
        mismatched_clocks = set()
        for chunk in data[module.end():].split(b";"):
            statement = chunk.lstrip()
            if statement == b"" or statement.strip() == b"endmodule":
                continue
            if statement.startswith((b"input ", b"output ", b"wire ", b"assign ")):
                continue
            inst = INSTANCE.match(statement)
            require(inst is not None, f"Unsupported statement in {name}: {statement[:100]!r}")
            masters[inst[1]] += 1
            master_name = inst[1].decode()
            if master_name in modules and not re.search(rb"\.clk\s*\(\s*clk\s*\)", statement):
                mismatched_clocks.add(master_name)
        children = {}
        memories = gates = 0
        for master, count in masters.items():
            if master.decode() in modules:
                children[master.decode()] = count
            elif MEMORY.fullmatch(master):
                memories += count
            else:
                require(master.endswith(b"BWP12T40P140"), f"Unclassified cell {master}")
                gates += count
        result[name] = dict(gates=gates, memories=memories, children=children, port_count=len(ports),
                            escaped_ports=len(escaped), compatible_port_names=repairable, public_clk=b"clk" in ports,
                            nonforwarded_child_clocks=mismatched_clocks)
    require(combined.hexdigest() == PINNED_NETLIST, "Module contents failed ordered netlist reconstruction")
    return manifest["top"], result


def plan(top, records, existing, maximum_leaf_cells, minimum_cells_removed):
    @lru_cache(None)
    def descendants(name):
        children = records[name]["children"]
        return frozenset(children).union(*(descendants(k) for k in children))

    @lru_cache(None)
    def memory_count(name):
        rec = records[name]
        return rec["memories"] + sum(m * memory_count(k) for k, m in rec["children"].items())

    @lru_cache(None)
    def exposed_cells(name):
        rec = records[name]
        return rec["gates"] + rec["memories"] + sum(m * exposed_cells(k)
            for k, m in rec["children"].items() if k not in existing)

    def reachable(start, boundaries):
        instances = Counter()

        def walk(name, multiplier):
            instances[name] += multiplier
            for child, count in records[name]["children"].items():
                if child not in boundaries:
                    walk(child, count * multiplier)
        walk(start, 1)
        return instances

    require(memory_count(top) == 623 and all(memory_count(k) == 0 for k in existing),
            "Existing cuts do not preserve all 623 native memory instances")
    # Only select sequential blocks reached by the original top-level clock
    # on every path. Delayed memory models stay outside protected libraries.
    unforwarded = set()
    for parent in reachable(top, existing):
        for child in records[parent]["nonforwarded_child_clocks"]:
            unforwarded.add(child)
            unforwarded.update(descendants(child))
    immutable = set(existing).union(*(descendants(k) for k in existing))
    added = {}
    while True:
        reachable_top = reachable(top, existing | added.keys())
        candidates = []
        for k, count in reachable_top.items():
            if k in immutable or k == top or k in unforwarded or (descendants(k) & added.keys()):
                continue
            subcells = exposed_cells(k)
            if not records[k]["public_clk"] or not records[k]["compatible_port_names"] or memory_count(k) or subcells > maximum_leaf_cells:
                continue
            candidates.append((count * subcells, -len(descendants(k)), k))
        savings, _, name = max(candidates, default=(0, 0, None))
        if savings < minimum_cells_removed:
            break
        immutable.update(descendants(name))
        added[name] = dict(removed_top_cells=savings, cells_per_block=exposed_cells(name),
            instances=reachable_top[name], ports=records[name]["port_count"], escaped_ports=records[name]["escaped_ports"],
            clk_directly_forwarded_from_top=True,
            nested_frozen_cuts=sorted(descendants(name) & existing), memory_instances=memory_count(name))

    remaining = reachable(top, existing | added.keys())
    direct = sorted(((m * (records[k]["gates"] + records[k]["memories"]), k) for k,m in remaining.items()),
                    reverse=True)
    before = exposed_cells(top)
    after = sum(n for n,_ in direct)
    require(before - after == sum(record["removed_top_cells"] for record in added.values()), "Overlapping new cuts")
    require(sum(records[k]["memories"] * m for k,m in remaining.items()) == memory_count(top),
            "Native timed memory must remain in top")
    return dict(schema="tri_oracle_mapped_hierarchy_plan_v1", source_netlist_sha256=PINNED_NETLIST,
        module_manifest_sha256=PINNED_MANIFEST, design_top=top, maximum_leaf_cells=maximum_leaf_cells,
        minimum_cells_removed=minimum_cells_removed, existing_cuts=sorted(existing), extra_cuts=sorted(added),
        largest_frozen_cells=max(exposed_cells(k) for k in existing),
        cut_details=added, top_cells_before=before, top_cells_after=after, top_memory_instances=memory_count(top),
        largest_remaining_direct_cells=[{"module":k, "direct_cells_with_multiplicity":n} for n,k in direct[:25]],
        metric="Structural leaf instances outside old and new protected boundaries, including the six native memory masters. Counts do not estimate memory bytes.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--library", required=True, type=Path)
    parser.add_argument("--existing", required=True, type=Path)
    parser.add_argument("--maximum-leaf-cells", type=int, default=133000)
    parser.add_argument("--minimum-cells-removed", type=int, default=2000)
    args = parser.parse_args()
    existing = set(re.findall(r'^hier_block -module "(\w+)"$', args.existing.read_text(), re.M))
    require(len(existing) == 23, "Expected the original 23 native hierarchy blocks")
    top, records = inventory(args.library)
    json.dump(plan(top, records, existing, args.maximum_leaf_cells, args.minimum_cells_removed),
              sys.stdout, indent=2, sort_keys=True)
    print()


if __name__ == "__main__":
    main()
