"""Check broker ports across the frame-row boundary in a Genus netlist."""
import argparse
from pathlib import Path
import re


BROKER = "tested_gate_tri_oracle_broker_context_spool"
ROW = "tri_oracle_frame_attention_row"
DIRECT_CONTROLS = (
    "clk", "rst_n", "cancel", "cfg_valid", "cfg_ready", "cfg_error",
    "all_contexts_collected", "done_valid", "done_ready", "done_error", "reset_required",
    "wr_req_valid", "wr_req_ready", "wr_data_valid", "wr_data_ready", "wr_last",
    "wr_rsp_ready", "wr_rsp_valid", "wr_error", "rd_req_valid", "rd_req_ready",
    "rd_rsp_valid", "rd_rsp_ready", "rd_last", "rd_error",
)


def broker_pins(text):
    row = re.findall(rf"^module {ROW}\s*\(.*?^endmodule\b", text, re.M | re.S)
    if len(row) != 1:
        raise ValueError("Expected one exported frame-row module")
    instances = re.findall(rf"^\s*{BROKER}\s+broker\s*\((.*?)\);", row[0], re.M | re.S)
    if len(instances) != 1:
        raise ValueError("Expected one preserved broker in the frame row")
    entries = re.findall(r"\.(\\\S+|\w+)\s*\(([^()]*)\)", instances[0])
    pins = {name: signal.strip() for name, signal in entries}
    ports = re.findall(rf"^module {BROKER}\s*\((.*?)\);", text, re.M | re.S)
    if len(ports) != 1 or set(pins) != set(ports[0].replace(",", " ").split()) or len(entries) != len(pins):
        raise ValueError("Broker port list differs from its named connections")
    return pins


def check(path):
    pins = broker_pins(path.read_text())
    wrong = {key: pins.get(key) for key in DIRECT_CONTROLS if pins.get(key) != key}
    if wrong:
        raise ValueError(f"Broken direct clock, reset or transaction signals: {wrong}")
    return len(pins)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("netlist", type=Path)
    print("Verified broker port coverage and direct control signals:", check(parser.parse_args().netlist))
