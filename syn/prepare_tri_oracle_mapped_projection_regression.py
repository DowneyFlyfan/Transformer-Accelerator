"""Select a focused reset regression on an existing mapped trained-frame testbench."""

import argparse
from pathlib import Path


CHECKS = Path("verilog/attention_post")


def replace_once(source, before, after):
    if source.count(before) != 1:
        raise ValueError(f"Expected exactly one occurrence of {before!r}")
    return source.replace(before, after)


def prepare(source, mode):
    if mode == "two-tiles":
        monitor = CHECKS / "retained_frame_two_tile_reset_checks.svh"
    elif mode == "operand-error":
        monitor = CHECKS / "retained_frame_operand_fault_checks.svh"
        source = replace_once(
            source, "assign operand_rsp_error=0;",
            "assign operand_rsp_error=operand_rsp_valid && operand_beats==2;",
        )
        source = replace_once(
            source, 'check(cycles<200000000 && !reset_required,"bounded healthy production owner/cache/row");',
            'check(!reset_required || operand_beats==16,"fault indication follows drain");',
        )
        source = replace_once(
            source, "angle_valid=0;wait(batch_done_valid",
            "angle_valid=0;finish_operand_fault();wait(batch_done_valid",
        )
        checks_path = CHECKS / "retained_frame_mapped_projection_checks.svh"
        checks = replace_once(
            checks_path.read_text(), "!dut.projection.tensor_done_error",
            "dut.projection.tensor_done_error===1'b1",
        )
        checks = replace_once(
            checks, "tensor_token==tokens && operand_left==0",
            "tensor_token==0 && operand_beats==16 && operand_left==0",
        )
        source = replace_once(source, f'`include "{checks_path}"', checks)
    else:
        raise ValueError(f"Unknown regression {mode!r}")
    return replace_once(source, "endmodule", f'`include "{monitor}"\nendmodule')


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("two-tiles", "operand-error"))
    parser.add_argument("bench", type=Path, help="mapped retained-frame testbench")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    source = prepare(args.bench.read_text(), args.mode)
    with args.output.open("x") as stream:
        stream.write(source)
