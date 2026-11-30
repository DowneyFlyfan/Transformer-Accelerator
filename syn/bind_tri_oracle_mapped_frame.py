"""Bind Genus' exported struct-member ports by name. Paths are relative to the project root."""
import argparse
from pathlib import Path
import re


ROW = "tri_oracle_frame_attention_row"
CONTROLLER = "tri_oracle_retained_frame_attention_PREDICT_HEADS1"
GROUPS = {"fabric_request", "fabric_response", "softmax_request", "softmax_response"}


def bind_instance(source, netlist, instance, master, new_instance, count):
    header = re.search(r"^module " + re.escape(master) + r"\((.*?)\);", netlist, re.M | re.S)
    if header is None or source.count(instance) != 1:
        raise ValueError(f"Cannot uniquely bind {instance} to {master}")
    ports = header[1].replace(",", " ").split()
    before, tail = source.split(instance)
    previous, after = tail.split(");", 1)
    if previous.count(".*") != 1 or len(set(ports)) != len(ports) or len(ports) != count:
        raise ValueError(f"Unexpected port list for {master}")
    explicit = dict(re.findall(r"\.(\w+)\(([^()]+)\)", previous))
    aliases = {name: explicit.pop(name, name) for name in GROUPS}
    connections = []
    members = []
    for port in ports:
        if port.startswith("\\"):
            group, member = re.fullmatch(r"\\(\w+)\[(\w+)\]", port).groups()
            signal = aliases[group] + "." + member
            members.append(port)
        else:
            signal = explicit.pop(port, port)
        connections.append(f".{port} ({signal})")
    if explicit or len(members) != 38:
        raise ValueError(f"Unmatched explicit port or incorrect packed interface for {master}")
    return before + new_instance + "\n        " + ",\n        ".join(connections) + "\n    );" + after


def bind_row(source, netlist):
    start = ROW + " row ("
    return bind_instance(source, netlist, start, ROW, start, 134)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("row_netlist", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    source = Path("verilog/attention_post/tri_oracle_retained_frame_attention.sv")
    bound = bind_row(source.read_text(), args.row_netlist.read_text())
    with args.output.open("x") as stream:
        stream.write(bound)
