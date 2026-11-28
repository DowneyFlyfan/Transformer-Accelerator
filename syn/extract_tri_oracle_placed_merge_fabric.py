"""Extract the merge, sign and size circuits from the original mapped fabric."""

from collections import Counter
from functools import lru_cache
import hashlib
import json
import mmap
import re

import run_tri_oracle_placed_merge_tables as original


def extract(out):
    """Keep native control, bank pins and the ancestors that distribute reset."""
    assert original.sha(original.NETLIST) == original.HASHES[original.NETLIST]
    assert original.sha(original.GRAPH) == original.HASHES[original.GRAPH]
    g = json.loads(original.GRAPH.read_bytes())
    graph = g["graph"]
    pins = g["child_pins"]
    fabric = "tri_oracle_native_token_map_copy_6"
    chain = [
        "chip",
        "chip",
        "normalization",
        "chip",
        "chip",
        "chip",
        "accelerator",
        "layer",
        "layer",
        "feedforward",
        "compute",
        "compute",
        "tensor",
        "fabric",
    ]
    ancestors = [g["top"]]
    for child in chain:
        ancestors.append(graph[ancestors[-1]][child])
    assert ancestors[-1] == fabric
    keep = {fabric}
    for bank in range(5):
        m = fabric
        for child in [
            f"clusters[{bank}].unit",
            f"selected_bank{bank}.block_instance",
            "source_cluster",
            "implementation",
            "local_merge.token_merge",
        ]:
            m = graph[m][child]
            keep.add(m)

        def whole(m):
            keep.add(m)
            for sub in graph[m].values():
                whole(sub)

        whole(m)
    for child in ["coordinate_token_sizes.controller", "coordinate_merge.relay"]:
        whole(graph[fabric][child])
    module_header = re.compile(rb"(?m)^\s*module\s+([\w$]+)\s*\(")
    end_pattern = re.compile(rb"(?m)^[ \t]*endmodule\b")
    instance = re.compile(rb"(?m)^[ \t]+([\w$]+)\s+(\\\S+|[\w$]+)\s*\(\s*(\.[^;]*)\);")
    primitives = Counter()
    removed_memory = []
    evidence = {}
    pruned = []
    with (
        original.NETLIST.open("rb") as handle,
        mmap.mmap(handle.fileno(), 0, access=mmap.ACCESS_READ) as raw,
    ):
        ranges = {}
        for h in module_header.finditer(raw):
            name = h[1].decode()
            if (
                name in keep
                or name in ancestors
                or name == "tri_oracle_grouped_cluster_batch_cells"
            ):
                stop = end_pattern.search(raw, h.end())
                assert stop and name not in ranges
                ranges[name] = (h.start(), stop.end())

        @lru_cache(None)
        def body(m):
            start, stop = ranges[m]
            return raw[start:stop]

        @lru_cache(None)
        def buffers(m):
            return {
                end.decode().strip(): start.decode().strip()
                for start, end in re.findall(
                    rb"(?m)^[ \t]*\w*BUFF\w+\s+\S+\s*\(\.I\(([^()]*)\),\s*\.Z\(([^()]*)\)\);",
                    body(m),
                )
            }

        def upstream(m, net):
            seen = set()
            while net in buffers(m):
                assert net not in seen
                seen.add(net)
                net = buffers(m)[net]
            return net

        batch = graph["tri_oracle_chip_command_layer_parallel_chip"]["batch"]
        active_root = upstream(batch, "batch_active")
        assert active_root != "batch_active"
        batch_pins = pins["tri_oracle_chip_command_layer_parallel_chip"]["batch"]

        def fanout(port):
            for idx in range(len(chain) - 1, -1, -1):
                m = ancestors[idx]
                child = chain[idx]
                net = upstream(m, pins[m][child][port])
                if m == "tri_oracle_native_token_map_copy_5" and net == "backend_rst_n":
                    return "rst_n"
                if m == "tri_oracle_chip_command_layer_parallel_chip":
                    drivers = [
                        p
                        for p, v in batch_pins.items()
                        if v == net and upstream(batch, p) == active_root
                    ]
                    if len(drivers) == 1:
                        return "1'b0"
                assert re.fullmatch(r"p\d+", net), (m, net)
                port = net
            raise ValueError(port)

        derived = {}
        blocks = []
        for m in sorted(keep):
            full = body(m)
            evidence[m] = {
                "bytes": len(full),
                "sha256": hashlib.sha256(full).hexdigest(),
            }

            def cut(match):
                master = match[1].decode()
                inst = match[2].decode().lstrip("\\")
                if master in graph:
                    assert graph[m].get(inst) == master
                    if master not in keep:
                        pruned.append([m, inst, master])
                        return b""
                else:
                    if master == "TS6N28HPCPSVTA16X128M2F" and re.fullmatch(
                        r"aggregate_memory\[[0-7]\]", inst
                    ):
                        removed_memory.append([m, inst, master])
                        return b""
                    primitives[master] += 1
                return match[0]

            blocks.append(instance.sub(cut, full))
        ports = re.findall(
            rb"(?m)^   (input|output)\s+(?:\[\d+:\d+\]\s+)?(\\\S+|[\w$]+)\s*;",
            body(fabric),
        )
        bindings = []
        for d, n in ports:
            direction = d.decode()
            name = n.decode()
            if name in ("clk", "rst_n"):
                connection = name
            elif name == "merge_sign_data":
                connection = "sign_data"
            elif match := re.fullmatch(
                r"\\(merge|token_sizes)_(request|response)\[(\w+)\]", name
            ):
                family, flow, field = match.groups()
                connection = ("merge_" if family == "merge" else "size_") + field
            elif direction == "input" and re.fullmatch(r"p\d+", name):
                connection = fanout(name)
                derived[name] = connection
            elif direction == "input":
                connection = "'0"
            else:
                connection = ""
            bindings.append(f".{name} ({connection})")
        assert len(ports) > 3500 and len(derived) > 3500
        (out / "candidate.v").write_bytes(b"\n".join(blocks) + b"\n")
        (out / "instance.svh").write_text(
            f"{fabric} placed_fabric (\n" + ",\n".join(bindings) + "\n);\n"
        )
    assert original.sha(original.NETLIST) == original.HASHES[original.NETLIST]
    assert len(removed_memory) == 40 and len(set(x[0] for x in removed_memory)) == 5
    original.write_json(
        out / "binding.json",
        {
            "original_netlist": original.HASHES[original.NETLIST],
            "top": fabric,
            "master_sources": evidence,
            "pruned_inactive_arithmetic_memories": removed_memory,
            "pruned_child_instances": pruned,
            "library_masters": dict(primitives),
            "numbered_port_provenance": dict(Counter(derived.values())),
            "candidate_sha256": original.sha(out / "candidate.v"),
            "instance_sha256": original.sha(out / "instance.svh"),
            "functional_boundary": "Normal fabric merge and size request/response ports. All named unrelated data/command inputs idle; physical backend reset and disabled grouped-mode copies derived through actual ancestor buffer trees.",
        },
    )
