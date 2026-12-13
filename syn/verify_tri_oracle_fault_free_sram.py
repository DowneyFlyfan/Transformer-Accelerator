"""Generate a six-model Verilator bench and verify its stock and fault-free transcripts."""
import argparse
import hashlib
import json
from pathlib import Path
import re


TOP = "tri_oracle_fault_free_sram_tb"
MODELS = {
    "TS5N28HPCPSVTA8X80M2FW": (8, 80, True),
    "TS5N28HPCPSVTA16X80M2FW": (16, 80, True),
    "TS5N28HPCPSVTA24X128M2FW": (24, 128, True),
    "TS5N28HPCPSVTA32X128M2FW": (32, 128, True),
    "TS5N28HPCPSVTA512X64M4F": (512, 64, False),
    "TS6N28HPCPSVTA16X128M2F": (16, 128, False),
}
PATTERN = int("16c5b1e27d08af6439bac8416e03db95", 16)
ALTERNATE = int("ae745906b2c3fc01382417de9b4d2367", 16)
FULL = (1 << 128) - 1
KEEP = int("a6" * 16, 16)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def transactions():
    # Slot 0, 1, middle, last. A quiet write drives all input pins with chip enables off.
    writes = [("write", slot, value, 0) for slot, value in
              enumerate((PATTERN, FULL ^ PATTERN, ALTERNATE, FULL ^ ALTERNATE))]
    reads = [("read", slot, 0, 0) for slot in range(4)]
    return [
        *writes, *reads,
        ("write", 0, FULL ^ PATTERN, KEEP), *reads,
        ("quiet", 0, ALTERNATE, 0), ("quiet", 3, PATTERN, 0), *reads,
        ("write", 2, FULL ^ ALTERNATE, FULL ^ KEEP), *reads,
        ("write", 1, PATTERN, FULL), *reads,
        ("write", 0, FULL ^ PATTERN, FULL ^ KEEP),
        ("write", 3, ALTERNATE, KEEP), *reads,
    ]


def address(depth, slot):
    return (0, 1, depth // 2, depth - 1)[slot]


def make_bench():
    instances, observations, metadata = [], [], []
    for idx, (name, (depth, width, masked)) in enumerate(MODELS.items()):
        aw = (depth - 1).bit_length()
        addr, out, inst = f"addr_{idx}", f"q_{idx}", f"bank_{idx}"
        instances.append(f"  wire [{width-1}:0] {out};")
        instances.append(f"  wire [{aw-1}:0] {addr} = slot == 0 ? {aw}'d0 : slot == 1 ? {aw}'d1 :"
                         f" slot == 2 ? {aw}'d{depth // 2} : {aw}'d{depth-1};")
        if name.startswith("TS5"):
            mask_pin = f", .BWEB(keep[{width-1}:0])" if masked else ""
            # During a quiet write, WEB is asserted while CEB suppresses the access.
            ports = f".CLK(clk), .CEB(!rd && !wr), .WEB(rd), .A({addr}){mask_pin}"
            count = inst + ".numStuckAt"
        else:
            ports = f".CLKW(clk), .CLKR(clk), .WEB(!wr), .REB(!rd), .AA({addr}), .AB({addr})"
            count = "-1"
        instances.append(f"  {name} {inst} ({ports}, .D(data[{width-1}:0]), .Q({out}));")
        metadata.append(f'    $display("TRI_SRAM_MODEL name={name} words={depth} bits={width}'
                        f' slots=%0d", {count});')
        observations.append(f'        $display("TRI_SRAM_READ name={name} step=%0d slot=%0d addr=%0d q=%h",'
                            f' step, slot, {addr}, {out});')
    commands = []
    for step, (kind, slot, value, keep) in enumerate(transactions()):
        op = {"write": 1, "read": 2, "quiet": 0}[kind]
        commands.append(f"    operation({step}, 2'd{op}, 2'd{slot}, 128'h{value:032x}, 128'h{keep:032x});")
    return "\n".join([
        "`timescale 1ns/1ps", "`default_nettype none", f"module {TOP};",
        "  logic clk=0, wr=0, rd=0;", "  logic [1:0] slot=0;",
        "  logic [127:0] data=0, keep=0;", *instances,
        "  task automatic operation(input int step, input logic [1:0] op, pos,",
        "                           input logic [127:0] payload, keep_bits);",
        "    wr = op == 1; rd = op == 2; slot = pos; data = payload; keep = keep_bits;",
        "    #5; clk = 1; #5;", "    if (rd) begin", *observations, "    end",
        "    clk = 0; #5;", "  endtask", "  initial begin", "    #5;",
        *metadata, *commands, f'    $display("TRI_SRAM_DONE steps={len(commands)}");',
        "    $finish;", "  end", "endmodule", "`default_nettype wire", "",
    ])


def expected_reads():
    result = {}
    history = {name: {} for name in MODELS}
    for step, (kind, slot, value, kept) in enumerate(transactions()):
        for name, (depth, width, masked) in MODELS.items():
            words = history[name]
            addr = address(depth, slot)
            if kind == "write":
                keep = kept if masked else 0
                require(not keep or addr in words, "Partial write before word initialization")
                words[addr] = ((words.get(addr, 0) & keep) | (value & ~keep)) & ((1 << width) - 1)
            elif kind == "read":
                result[(name, step)] = (slot, addr, words[addr])
    return result


def parse_log(raw):
    check = re.compile(r"TRI_SRAM_READ name=(\w+) step=(\d+) slot=(\d+) addr=(\d+) q=([0-9a-fA-F]+)")
    config = re.compile(r"TRI_SRAM_MODEL name=(\w+) words=(\d+) bits=(\d+) slots=(-?\d+)")
    configs, reads, end = {}, {}, []
    for line in raw.splitlines():
        if not line.startswith("TRI_SRAM_"):
            continue
        match = check.fullmatch(line)
        if match:
            model, step, slot, addr, word = match.groups()
            key = (model, int(step))
            require(model in MODELS and key not in reads and len(word) == MODELS[model][1] // 4,
                    "Unknown, duplicated or incorrectly sized memory read: " + line)
            reads[key] = (int(slot), int(addr), int(word, 16))
            continue
        match = config.fullmatch(line)
        if match:
            model, *dimensions = match.groups()
            require(model in MODELS and model not in configs, "Unknown or duplicate memory declaration")
            configs[model] = tuple(map(int, dimensions))
            continue
        done = re.fullmatch(r"TRI_SRAM_DONE steps=(\d+)", line)
        require(done, "Malformed evidence: " + line)
        end.append(int(done[1]))
    require(end == [len(transactions())] and configs.keys() == MODELS.keys(), "Incomplete native simulation")
    return configs, reads


def verify_pair(original_log, fixed_log):
    oracle = expected_reads()
    stock_cfg, stock = parse_log(original_log)
    fixed_cfg, fixed = parse_log(fixed_log)
    require(stock.keys() == fixed.keys() == oracle.keys(), "Missing or unexpected memory reads")
    summary = {}
    for name, (depth, width, masked) in MODELS.items():
        single = name.startswith("TS5")
        require(stock_cfg[name] == (depth, width, 20 if single else -1) and
                fixed_cfg[name] == (depth, width, 0 if single else -1), f"Wrong model specialization: {name}")
        zeros, checks = 0, 0
        for key, ref in oracle.items():
            if key[0] != name:
                continue
            require(fixed[key] == ref, f"Fault-free result differs at {key}: got {fixed[key]}, expected {ref}")
            if single and ref[1] == 0:
                require(ref[2] != 0 and stock[key] == (ref[0], 0, 0), f"Missing address-zero control failure: {key}")
                zeros += 1
            else:
                require(stock[key] == ref, f"Stock result differs outside the fault control: {key}")
            checks += 1
        summary[name] = dict(words=depth, width=width, masked_model=masked, fixed_reads=checks,
                             stock_zero_failures=zeros, stock_correct_reads=checks - zeros,
                             addresses=[address(depth, i) for i in range(4)])
    return dict(schema="tri_oracle_fault_free_sram_pair_v1", models=summary,
                transactions=len(transactions()), checked_reads_per_build=len(oracle),
                stock_log_sha256=hashlib.sha256(original_log.encode()).hexdigest(),
                fixed_log_sha256=hashlib.sha256(fixed_log.encode()).hexdigest())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    generate = commands.add_parser("generate")
    generate.add_argument("--output", required=True, type=Path)
    check = commands.add_parser("check")
    check.add_argument("--original", required=True, type=Path)
    check.add_argument("--fixed", required=True, type=Path)
    args = parser.parse_args()
    if args.command == "generate":
        args.output.write_text(make_bench())
    else:
        print(json.dumps(verify_pair(args.original.read_text(), args.fixed.read_text()), indent=2))


if __name__ == "__main__":
    main()
