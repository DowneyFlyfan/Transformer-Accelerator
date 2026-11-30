"""Bind the twenty local head classifiers from the cold placement to the trained fabric replay."""
import hashlib
import json
from mmap import ACCESS_READ, mmap
from pathlib import Path
import re

from audit_tri_oracle_mapped_redundancy import CHILD, MODULE
from restore_tri_oracle_projection_constants import module_end

PLACEMENT = Path("records/tri_oracle_corrected_booth_buffered_placement_roundtrip.json")
COLD_SHA = "f705dd3f1383ab0008e1ac7f1a98ec5886d86f3fb9519776e95b878140a82f98"
CLUSTER = Path("verilog/native_shared_array/37_cluster.sv")


def sha(data):
    return hashlib.sha256(data).hexdigest()


def child_tables(entries, master):
    source, start, stop = entries[master]
    matches = CHILD.findall(source, start, stop)
    table = {instance.decode().lstrip(chr(92)): child.decode() for child, instance in matches}
    if len(table) != len(matches):
        raise ValueError("Ambiguous instances in " + master)
    return table


def descend(entries, master, path):
    # Escaped identifiers emitted by Innovus may contain hierarchy separators.
    while path:
        names = child_tables(entries, master)
        matches = [name for name in names if path == name or path.startswith(name + ".")]
        if len(matches) != 1:
            raise ValueError(f"Ambiguous or missing physical instance in {master}: {path}")
        name, = matches
        path = path[len(name):].removeprefix(".")
        master = names[name]
    return master


def prepare(output):
    placed = json.loads(PLACEMENT.read_bytes())
    cold, = [Path(name) for name in placed["evidence_sha256"] if name.endswith("/cold.v")]
    with cold.open("rb") as stream:
        if hashlib.file_digest(stream, "sha256").hexdigest() != COLD_SHA or placed["evidence_sha256"][str(cold)] != COLD_SHA:
            raise ValueError("Wrong cold placement snapshot")
    top = placed["top"]
    inventory = json.loads(Path("records/tri_oracle_corrected_booth_redundancy_topology.json").read_bytes())
    bindings, modules = [], {}
    bank_source = ["module tri_oracle_placed_head_bank #(parameter int BANK=0)(",
                   "    input wire clk,rst_n,input wire [1579:0] requests,output wire [291:0] responses);"]
    with cold.open("rb") as stream, mmap(stream.fileno(), 0, access=ACCESS_READ) as source:
        entries = {}
        for header in MODULE.finditer(source):
            name = header[1].decode()
            if name in entries:
                raise ValueError("Duplicate physical definition " + name)
            entries[name] = source, header.start(), module_end(source, header)
        for bank in inventory["clusters"]:
            bank_id = bank["bank"]
            cluster = descend(entries, top, bank["instance"].removeprefix(top + "."))
            for core in range(4):
                path = f"cores[{core}].head.predict"
                leaf = descend(entries, cluster, path)
                if not leaf.startswith("tri_oracle_core_head450_") or not leaf.endswith(f"_verified_bank{bank_id}"):
                    raise ValueError(f"Wrong core head classifier at {bank['instance']}.{path}")
                children = child_tables(entries, leaf)
                classifier = children["classifier"]
                if len(children) != 1 or not classifier.startswith("tri_oracle_attention_head_classifier410_SERIAL_RATIO1_SHARED_CONFIG1_") or child_tables(entries, classifier):
                    raise ValueError("Unexpected cell hierarchy below " + leaf)
                for master in (leaf, classifier):
                    _, start, stop = entries[master]
                    modules[master] = source[start:stop]
                # Only the tag echo is absent after physical optimization.
                bits = {int(bit) for bit in re.findall(rb"\bresponse\[(\d+)\]", modules[leaf])}
                if bits != set(range(73)) - set(range(36, 68)):
                    raise ValueError("Unexpected response interface on " + leaf)
                unit = f"bank{bank_id}_core{core}"
                bank_source += [
                    f"    if(BANK=={bank_id}) begin : {unit}",
                    f"        wire [394:0] req=requests[{395*core}+:395];",
                    f"        wire [72:0] rsp;",
                    f"        {leaf} mapped (.clk,.rst_n,.request(req),.response(rsp));",
                    # SHARED_CONFIG returns the request tag combinationally.
                    # Restore the optimized-away echo only at this leaf boundary.
                    f"        assign responses[{73*core}+:73]={{rsp[72:68],req[391:360],rsp[35:0]}};",
                    "        logic [31:0] accepted_tag;",
                    "        always @(posedge clk) if (rst_n && req[394] && rsp[72]) accepted_tag <= req[391:360];",
                    '        always @(posedge clk) if (rst_n && req[392] && rsp[70] && accepted_tag !== req[391:360]) $fatal(1,"Classifier tag changed before retirement");',
                    f'        initial $display("PLACED_HEAD_BOUND bank={bank_id} core={core}");',
                    f'        always @(posedge clk) if(rst_n && req[394] && rsp[72]) $display("PLACED_HEAD_CONFIG bank={bank_id} core={core} tag=%08h",req[391:360]);',
                    f'        always @(posedge clk) if(rst_n && req[392] && rsp[70]) $display("PLACED_HEAD_DONE bank={bank_id} core={core} error=%b streaming=%b",rsp[69],rsp[68]);',
                    "    end"]
                bindings.append(dict(bank=bank_id, core=core, path=f"{bank['instance']}.{path}",
                                     wrapper=leaf, classifier=classifier))
    if {(x["bank"], x["core"]) for x in bindings} != {(b,c) for b in range(5) for c in range(4)} or len(modules) != 40:
        raise ValueError("Incomplete placement classifier inventory")
    bank_source.append("endmodule")
    netlist = output / "placed_classifiers.v"
    netlist.write_bytes(b"\n".join(modules.values()) + b"\n" + "\n".join(bank_source).encode() + b"\n")
    # Keep the production decoder, the same ordered request/response buses,
    # and the four compute cores. Replace only their head-classifier leaves.
    source = CLUSTER.read_text()
    array = "tri_oracle_sram_strip_core448 #(.CORE_STRIP_PREDICTOR(CORE_STRIP_PREDICTOR), .CORE_HEAD_PREDICTOR(CORE_HEAD_PREDICTOR)) cores[3:0] ("
    port = ".head_request(core_head_requests), .head_response(core_head_responses)"
    if source.count(array) != 1 or source.count(port) != 1:
        raise ValueError("Unexpected compute-core array or head-bus binding")
    new_array = ("tri_oracle_placed_head_bank #(.BANK(MERGE_TABLE_START/128)) placed_heads (\n"
                 "    .clk,.rst_n(strip_rst_n),.requests(core_head_requests),.responses(core_head_responses));\n  " +
                 array.replace(".CORE_HEAD_PREDICTOR(CORE_HEAD_PREDICTOR)", ".CORE_HEAD_PREDICTOR(1'b0)"))
    cluster_copy = output / CLUSTER.name
    cluster_copy.write_text(source.replace(array, new_array).replace(port, ".head_request(core_head_requests), .head_response()"))
    receipt = output / "placed_classifiers.json"
    receipt.write_text(json.dumps(dict(cold=str(cold), cold_sha256=COLD_SHA, top=top, bindings=bindings,
        definitions_sha256={name:sha(data) for name,data in modules.items()},
        source_cluster_sha256=sha(CLUSTER.read_bytes()), generated_cluster_sha256=sha(cluster_copy.read_bytes()),
        generated_netlist_sha256=sha(netlist.read_bytes())), indent=2)+"\n")
    return netlist, cluster_copy, receipt
