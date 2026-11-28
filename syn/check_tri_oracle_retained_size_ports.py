"""Check the direct frame, clock and reset pins in Genus's exported size-service netlist."""
import argparse
from collections import Counter
import re
from pathlib import Path


DIRECT_PINS = (
    "clk", "rst_n", "cfg_tag", "cfg_generation", "cfg_layer", "cfg_epoch",
    "cfg_frame_tokens", "cfg_image_start", "map_valid", "map_ready",
    "map_index", "map_origin", "map_last", "frame_valid", "map_error",
)


def check(path):
    text = path.read_text()
    instances = re.findall(r"^\s*tri_oracle_retained_position_map\s+positions\s*\((.*?)\);", text, re.M | re.S)
    if len(instances) != 1:
        raise ValueError(f"Expected one mapped position resolver, found {len(instances)}")
    pins = re.findall(r"\.([A-Za-z_]\w*)\s*\(([^()]*)\)", instances[0])
    connections = {port: "".join(net.split()) for port, net in pins}
    if len(pins) != len(connections):
        raise ValueError("Duplicate position resolver port")
    errors = {pin: connections.get(pin) for pin in DIRECT_PINS if connections.get(pin) != pin}
    if errors:
        raise ValueError(f"Position resolver lost direct parent port connections: {errors}")
    return len(DIRECT_PINS)


def child_statements(text):
    """Genus may reorder declarations and instances when writing an imported flat gate module."""
    modules = re.findall(r"^module tri_oracle_retained_position_map\s*\(.*?^endmodule\b", text, re.M | re.S)
    if len(modules) != 1:
        raise ValueError("Expected one complete position resolver definition")
    tokens = re.compile(r"\\\S+|[A-Za-z_$][A-Za-z0-9_$]*|\d+'[A-Za-z0-9_]+|\d+|\S")
    statements = Counter(tuple(tokens.findall(s)) for s in modules[0].removesuffix("endmodule").split(";") if s.strip())
    if not any(key[0].endswith("BWP12T40P140") for key in statements):
        raise ValueError("No 28 nm standard cells in the position resolver")
    return statements


def check_child(netlist, original):
    before = child_statements(original.read_text())
    after = child_statements(netlist.read_text())
    if before != after:
        raise ValueError("Preserved resolver gate connections or declarations differ from the standalone netlist")
    return sum(count for tokens, count in before.items() if tokens[0].endswith("BWP12T40P140"))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("netlist", type=Path)
    parser.add_argument("--child-netlist", type=Path)
    args = parser.parse_args()
    print("Verified direct position resolver pins", check(args.netlist))
    if args.child_netlist:
        print("Verified complete position resolver gate connections", check_child(args.netlist, args.child_netlist))
