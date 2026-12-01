"""Generate or check the two testbench files used with a synthesized frame controller."""

import argparse
from pathlib import Path
import re

from bind_tri_oracle_mapped_frame import CONTROLLER, bind_instance
from prepare_tri_oracle_mapped_projection_regression import replace_once


RTL = Path("verilog/attention_post")
BENCH = RTL / "retained_frame_attention_e2e_tb.sv"
PREDICTION = RTL / "retained_frame_head_prediction.svh"


def include(path):
    return f'`include "{path.as_posix()}"'


def monitor(source, first, after, filename):
    if source.count(first) != 1 or source.count(after) != 1:
        raise ValueError(f"Expected unique boundaries for {filename}")
    begin = source.index(first)
    end = source.index(after, begin)
    return source[:begin] + include(RTL / filename) + "\n" + source[end:]


def generate(netlist, directory):
    instance = "tri_oracle_retained_frame_attention #(.PREDICT_HEADS(PREDICT_HEADS)) dut ("
    bench = bind_instance(BENCH.read_text(), netlist, instance, CONTROLLER, CONTROLLER + " dut (", 172)
    bench = monitor(bench, "        if(dut.projection.tensor_cfg_valid", "        if(cache_write_valid",
                    "retained_frame_mapped_projection_checks.svh")
    # Genus preserves the request and context handshakes inside the mapped row's broker.
    bench = bench.replace("dut.row.tensor_req_", "dut.row.broker.tensor_req_")
    for name in ("context_ready", "context_valid", "context_head"):
        bench = bench.replace("dut.row.broker.broker_" + name, "dut.row.broker.broker." + name)
    bench = replace_once(bench, "dut.read_slot", "dut.row.read_slot")
    bench = replace_once(bench, include(PREDICTION), include(directory / PREDICTION.name))

    prediction = monitor(PREDICTION.read_text(), "        if(dut.live_heads.head_stage.tensor_out_valid",
                         "    end\n    if(row_valid", "retained_frame_mapped_classifier_checks.svh")
    prediction = re.sub(r"dut\.live_heads\.(mask_\w+)", r"dut.\\live_heads.\1 ", prediction)
    prediction = replace_once(prediction, "while(dut.row_mask_ready!==1'b1)",
                              "while(!(prediction_valid===1'b1 && prediction_owned===1'b0 && reset_required===1'b0))")
    return {BENCH.name: bench, PREDICTION.name: prediction}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("netlist", type=Path, help="Genus frame-controller netlist")
    parser.add_argument("directory", type=Path, help="generated bench directory under the project root")
    parser.add_argument("--check", action="store_true", help="compare existing outputs byte for byte")
    args = parser.parse_args()
    directory = args.directory.resolve().relative_to(Path.cwd())
    files = generate(args.netlist.read_text(), directory)
    if args.check:
        for name, contents in files.items():
            if (directory / name).read_bytes() != contents.encode():
                parser.exit(1, f"Generated contents differ from {directory / name}\n")
    else:
        directory.mkdir(parents=True, exist_ok=False)
        for name, contents in files.items():
            (directory / name).write_bytes(contents.encode())


if __name__ == "__main__":
    main()
