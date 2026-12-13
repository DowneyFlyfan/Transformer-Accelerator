"""Generate and check a native mapped-core differential probe for the shell partition."""
import argparse
import hashlib
import json
import re
from pathlib import Path

CORE = "tri_oracle_sram_memory_compute"
TOP = "tri_oracle_memory_shell_probe"
REFERENCE = CORE + "_reference"
CORE_SHA256 = "2f471af66bcc7efb6254d36060136bcc3194f032a7d3c2ada35cda0f4b25a012"
BANKS = {
    "inputs": (2, 9, 64, "TS5N28HPCPSVTA512X64M4F"),
    "masks": (2, 5, 128, "TS5N28HPCPSVTA32X128M2FW"),
    "outputs": (8, 4, 128, "TS6N28HPCPSVTA16X128M2F"),
    "weights": (16, 5, 128, "TS5N28HPCPSVTA32X128M2FW"),
}
INPUTS = """clk rst_n load_valid activation_reloaded softmax_cfg_valid softmax_in_valid
softmax_out_ready cmd_valid cmd_accumulate read_valid softmax_cfg_length softmax_in_score
softmax_in_size load_addr cmd_activation load_kind load_data load_row_enable cmd_weight
cmd_mask cmd_output read_output""".split()
OUTPUTS = """load_ready activation_reload_required softmax_cfg_ready softmax_cfg_error
softmax_in_ready softmax_out_valid softmax_out_last load_error cmd_ready done_valid
result_valid softmax_out_probability done_output result_data""".split()


def digest(data):
    return hashlib.sha256(data).hexdigest()


def require(ok, message):
    if not ok:
        raise ValueError(message)


def parse_header(source):
    name = re.search(r"^module\s+(\w+)\s*\(([^;]+)\)\s*;", source, re.M)
    require(name and name[1] == CORE, "Unexpected native module")
    ports = {p.strip() for p in name[2].split(",")}
    require(ports == set(INPUTS + OUTPUTS), "Public port names differ from the probe contract")
    widths = {}
    for direction, width, names in re.findall(r"^\s*(input|output)\s+(\[\d+:\d+\])?\s*([^;]+);", source, re.M):
        for pin in names.split(","):
            pin = pin.strip()
            require(pin not in widths and pin in (INPUTS if direction == "input" else OUTPUTS),
                    f"Unrecognized direction or redeclaration of {pin}")
            widths[pin] = width
    require(widths.keys() == ports, "Missing public port declarations")
    return widths


def generate_ports(widths):
    result = [f"    logic {widths[p]} {p} = '0;" for p in INPUTS]
    for p in OUTPUTS:
        result.append(f"    wire {widths[p]} ref_{p}, split_{p};")
    for module, instance, prefix in [(REFERENCE, "baseline", "ref"), (CORE, "candidate", "split")]:
        bindings = [f".{p}({p})" for p in INPUTS] + [f".{p}({prefix}_{p})" for p in OUTPUTS]
        result.append(f"    {module} {instance}(\n        " + ",\n        ".join(bindings) + ");")
    return "\n".join(result)


def generate_banks(original, shell):
    result = []
    comparisons = []
    coverage = []
    cases = {}
    for group, (count, addr_width, width, model) in BANKS.items():
        for bank in range(count):
            instance = f"\\{group}[{bank}] "
            tag = f"{group}_{bank}"
            # Each clock, control, address, data, bit mask and output is directly
            # connected on both instances. Delimit the escaped names with a space.
            pattern = rf"\b{model}\s+{re.escape(instance.rstrip())}\s+\("
            for source in [original, shell]:
                require(len(re.findall(pattern, source)) == 1, f"Unexpected macro instance {tag}")
            reference = f"baseline.{instance}."
            transformed = f"candidate.{instance}."
            dual = group == "outputs"
            masked = group in {"weights", "masks"}
            if dual:
                pins = "CLKW WEB AA D CLKR REB AB Q".split()
                wr_clk, rd_clk, wr_addr, rd_addr = "CLKW", "CLKR", "AA", "AB"
                gate = "REB"
            else:
                pins = "CLK CEB WEB A D Q".split() + (["BWEB"] if masked else [])
                wr_clk = rd_clk = "CLK"
                wr_addr = rd_addr = "A"
                gate = "CEB"
            for port in pins:
                comparisons.append(f'        if ({reference}{port} !== {transformed}{port}) '
                                   f'signal_mismatch("{tag}.{port}", '
                                   f'$sformatf("ref=%0h split=%0h", {reference}{port}, {transformed}{port}));')
            def action(path):
                mask = path + "BWEB" if masked else f"{width}'b0"
                return "{" + ", ".join([path + gate, path + "WEB", path + wr_addr, path + rd_addr,
                                         path + "D", mask]) + "}"
            result.append(
                f'    tri_oracle_shell_bank_score #({width}, {addr_width}, "{tag}", {int(dual)}, '
                f'{int(group == "inputs")}) score_{tag}(\n'
                f'        .clk(clk), .rst_n(rst_n), .softmax_phase(softmax_phase),\n'
                f'        .wr_clk({reference}{wr_clk}), .rd_clk({reference}{rd_clk}),\n'
                f'        .split_wr_clk({transformed}{wr_clk}), .split_rd_clk({transformed}{rd_clk}),\n'
                f'        .ref_pins({action(reference)}), .split_pins({action(transformed)}),\n'
                f'        .ref_q({reference}Q), .split_q({transformed}Q));')
            coverage.append(f"        score_{tag}.finish_bank(cycles, {int(group == 'weights')}, bank_failures);")
            if group == "inputs":
                coverage.append(f"        score_{tag}.check_softmax_accesses(bank_failures);")
            cases[tag] = pins
    return "\n".join(result), "\n".join(comparisons), "\n".join(coverage), cases


BANK_SCORE = """
module tri_oracle_shell_bank_score #(
    parameter int W=128, AW=5, parameter string LABEL="", parameter bit DUAL=0, INPUT_BANK=0
) (
    input logic clk, rst_n, softmax_phase, wr_clk, rd_clk, split_wr_clk, split_rd_clk,
    input logic [2+2*AW+2*W-1:0] ref_pins, split_pins,
    input logic [W-1:0] ref_q, split_q
);
    // gate_n denotes CEB for a single-port memory and REB for a dual-port memory.
    // bit_write_n is the actual BWEB, or all zero for macros without write masks.
    typedef struct packed {
        logic gate_n, web;
        logic [AW-1:0] wa, ra;
        logic [W-1:0] d, bit_write_n;
    } action_t;
    wire action_t pins [2];
    assign pins[0] = ref_pins;
    assign pins[1] = split_pins;
    action_t setup [2];
    wire [W-1:0] data_out [2];
    assign data_out[0] = ref_q;
    assign data_out[1] = split_q;
    logic [W-1:0] shadow [2][1<<AW];
    bit [W-1:0] initialized [2][1<<AW];
    bit partially_written [2][1<<AW];
    bit did_read [2], masked_read [2];
    logic [W-1:0] expected_q [2], expected_mask [2];
    int writes[2], reads[2], checked_reads[2], partial_writes[2], masked_readbacks[2];
    int data_errors[2], soft_writes[2][2], soft_reads[2][2], soft_checked[2][2], soft_other[2];
    int setup_errors, cross_read_errors, edge_changes;
    bit setup_valid, setup_softmax, trace_edges;
    time setup_at, rise_at;
    int wr_rises, rd_rises, split_wr_rises, split_rd_rises;
    int wr_falls, rd_falls, split_wr_falls, split_rd_falls;
    initial trace_edges = $test$plusargs("TRACE_SHELL_EDGES");
    always @(posedge wr_clk) wr_rises++;
    always @(posedge rd_clk) rd_rises++;
    always @(posedge split_wr_clk) split_wr_rises++;
    always @(posedge split_rd_clk) split_rd_rises++;
    always @(negedge wr_clk) wr_falls++;
    always @(negedge rd_clk) rd_falls++;
    always @(negedge split_wr_clk) split_wr_falls++;
    always @(negedge split_rd_clk) split_rd_falls++;

    function automatic bit reading(input action_t p);
        return !p.gate_n && (DUAL || p.web);
    endfunction
    function automatic bit writing(input action_t p);
        return !p.web && (DUAL || !p.gate_n) && p.bit_write_n != '1;
    endfunction
    function automatic string fields(input action_t p);
        return $sformatf("gate_n=%b WEB=%b WA=%0h RA=%0h D=%0h BWEB=%0h",
                         p.gate_n, p.web, p.wa, p.ra, p.d, p.bit_write_n);
    endfunction

    // All stimulus is driven by falling edge + 3 ns. Capture after settling,
    // four ns before the next rising edge. Never derive shadow operations from
    // active-region values that a DUT clocked process could already have changed.
    always @(negedge clk) begin
        #6;
        setup[0] = pins[0];
        setup[1] = pins[1];
        setup_softmax = softmax_phase;
        setup_at = $time;
        setup_valid = 1;
    end

    always @(posedge clk) begin
        rise_at = $time;
        did_read[0] = 0;
        did_read[1] = 0;
        if (rst_n) begin
            if (!setup_valid || rise_at - setup_at != 4)
                $fatal(1,"SHELL_SNAPSHOT_TIME bank=%s setup=%0t rise=%0t", LABEL, setup_at, rise_at);
            if (setup[0] !== setup[1]) begin
                if (setup_errors < 2)
                    $display("SHELL_PRE_EDGE_DIFF bank=%s at=%0t pre_to_rise=%0t ref={%s} split={%s}",
                             LABEL, setup_at, rise_at-setup_at, fields(setup[0]), fields(setup[1]));
                setup_errors++;
            end
            if (pins[0] !== setup[0] || pins[1] !== setup[1] || pins[0] !== pins[1]) begin
                // The active-region sample is diagnostic. Post-edge gate and
                // wrapper updates may already be visible in this region.
                if (trace_edges && edge_changes < 2)
                    $display("TRI_SHELL_EDGE_CHANGE bank=%s setup=%0t rise=%0t pre_ref={%s} pre_split={%s} rise_ref={%s} rise_split={%s}",
                             LABEL, setup_at, rise_at, fields(setup[0]), fields(setup[1]),
                             fields(pins[0]), fields(pins[1]));
                edge_changes++;
            end
            if (trace_edges && INPUT_BANK && setup_softmax &&
                (reading(setup[0]) || writing(setup[0]) || reading(setup[1]) || writing(setup[1])))
                $display("TRI_SHELL_SETUP bank=%s setup=%0t rise=%0t ref={%s} split={%s}",
                         LABEL, setup_at, rise_at, fields(setup[0]), fields(setup[1]));
            for (int side=0; side<2; side++) begin
                action_t p;
                p = setup[side];
                if (reading(p)) begin
                    if (writing(p) && p.ra == p.wa) begin
                        data_errors[side]++;
                        $display("SHELL_UNDEFINED_NATIVE_COLLISION bank=%s side=%0d addr=%0d t=%0t", LABEL, side, p.ra, rise_at);
                    end
                    did_read[side] = 1;
                    reads[side]++;
                    masked_read[side] = partially_written[side][p.ra];
                    expected_q[side] = shadow[side][p.ra];
                    expected_mask[side] = initialized[side][p.ra];
                    if (setup_softmax) begin
                        if (p.ra < 2) soft_reads[side][p.ra[0]]++;
                        else soft_other[side]++;
                    end
                end
                if (writing(p)) begin
                    writes[side]++;
                    partially_written[side][p.wa] = (p.bit_write_n != '0);
                    if (partially_written[side][p.wa]) partial_writes[side]++;
                    if (setup_softmax) begin
                        if (p.wa < 2) soft_writes[side][p.wa[0]]++;
                        else soft_other[side]++;
                    end
                    shadow[side][p.wa] = (shadow[side][p.wa] & p.bit_write_n) | (p.d & ~p.bit_write_n);
                    initialized[side][p.wa] |= ~p.bit_write_n;
                end
            end
        end
    end

    // The delayed foundry output has settled when sampled falling edge + 1 ns.
    // setup is still the snapshot for this read: it is replaced at falling + 6 ns.
    always @(negedge clk) begin
        #1;
        if (rst_n) begin
            for (int side=0; side<2; side++) begin
                if (did_read[side] && |expected_mask[side]) begin
                    if (((data_out[side] ^ expected_q[side]) & expected_mask[side]) !== '0) begin
                        if (data_errors[side] < 2)
                            $display("SHELL_NATIVE_READBACK bank=%s side=%0d setup=%0t rise=%0t sample=%0t rise_to_sample=%0t addr=%0h valid=%0h expected=%0h observed=%0h ref_q=%0h split_q=%0h",
                                     LABEL, side, setup_at, rise_at, $time, $time-rise_at, setup[side].ra,
                                     expected_mask[side], expected_q[side], data_out[side], ref_q, split_q);
                        data_errors[side]++;
                    end else if (&expected_mask[side]) begin
                        checked_reads[side]++;
                        if (masked_read[side]) masked_readbacks[side]++;
                        if (setup_softmax && setup[side].ra < 2) soft_checked[side][setup[side].ra[0]]++;
                    end
                end
                if (trace_edges && INPUT_BANK && setup_softmax && did_read[side])
                    $display("TRI_SHELL_READ bank=%s side=%0d setup=%0t rise=%0t sample=%0t addr=%0h valid=%0h expected=%0h actual=%0h",
                             LABEL, side, setup_at, rise_at, $time, setup[side].ra, expected_mask[side],
                             expected_q[side], data_out[side]);
            end
            // Also retain the original cross-check of *both* Qs against the
            // reference shadow. Independent shadows cannot mask a DUT divergence.
            if (did_read[0] && |expected_mask[0] && ((split_q ^ expected_q[0]) & expected_mask[0]) !== '0) begin
                if (cross_read_errors < 2)
                    $display("SHELL_CROSS_READBACK bank=%s setup=%0t rise=%0t sample=%0t addr=%0h valid=%0h expected_ref=%0h ref=%0h split=%0h",
                             LABEL, setup_at, rise_at, $time, setup[0].ra, expected_mask[0], expected_q[0], ref_q, split_q);
                cross_read_errors++;
            end
        end
    end

    task automatic finish_bank(input int cycles, input bit require_masked_read, inout int failures);
        // Keep the historical record for the reference, and emit the same
        // counters independently for the split memory.
        $display("TRI_SHELL_BANK name=%s writes=%0d reads=%0d checked=%0d partial=%0d masked_reads=%0d cycles=%0d",
                 LABEL, writes[0], reads[0], checked_reads[0], partial_writes[0], masked_readbacks[0], cycles);
        $display("TRI_SHELL_SPLIT_BANK name=%s writes=%0d reads=%0d checked=%0d partial=%0d masked_reads=%0d cycles=%0d",
                 LABEL, writes[1], reads[1], checked_reads[1], partial_writes[1], masked_readbacks[1], cycles);
        for (int side=0; side<2; side++) begin
            if (writes[side] < 1 || reads[side] < 1 || checked_reads[side] < 1 ||
                (require_masked_read && masked_readbacks[side] < 1) || data_errors[side]) begin
                failures++;
                $display("SHELL_COVERAGE bank=%s side=%0d readback_errors=%0d", LABEL, side, data_errors[side]);
            end
        end
        if (setup_errors || cross_read_errors || wr_rises != cycles || rd_rises != cycles ||
            split_wr_rises != cycles || split_rd_rises != cycles || wr_falls != cycles || rd_falls != cycles ||
            split_wr_falls != cycles || split_rd_falls != cycles) begin
            failures++;
            $display("SHELL_COVERAGE bank=%s setup_errors=%0d cross_read_errors=%0d cycles=%0d edges=%0d/%0d/%0d/%0d %0d/%0d/%0d/%0d",
                     LABEL, setup_errors, cross_read_errors, cycles, wr_rises, rd_rises, split_wr_rises,
                     split_rd_rises, wr_falls, rd_falls, split_wr_falls, split_rd_falls);
        end
    endtask
    task automatic check_softmax_accesses(inout int failures);
        $display("TRI_SHELL_SOFTMAX_BANK name=%s w0=%0d w1=%0d r0=%0d r1=%0d checked0=%0d checked1=%0d other=%0d",
                 LABEL, soft_writes[0][0], soft_writes[0][1], soft_reads[0][0], soft_reads[0][1],
                 soft_checked[0][0], soft_checked[0][1], soft_other[0]);
        $display("TRI_SHELL_SOFTMAX_SPLIT_BANK name=%s w0=%0d w1=%0d r0=%0d r1=%0d checked0=%0d checked1=%0d other=%0d",
                 LABEL, soft_writes[1][0], soft_writes[1][1], soft_reads[1][0], soft_reads[1][1],
                 soft_checked[1][0], soft_checked[1][1], soft_other[1]);
        for (int side=0; side<2; side++)
            if (soft_other[side] || soft_writes[side][0] != 1 || soft_writes[side][1] != 1 ||
                soft_reads[side][0] != 2 || soft_reads[side][1] != 2 ||
                soft_checked[side][0] != 2 || soft_checked[side][1] != 2)
                failures++;
    endtask
endmodule
"""


def make_tb(ports, banks, pin_checks, coverage):
    public = "\n".join(f'        if (ref_{p} !== split_{p}) signal_mismatch("public.{p}", '
                       f'$sformatf("ref=%0h split=%0h",ref_{p},split_{p}));'
                       for p in OUTPUTS)
    return f"""`timescale 1ns/1ps
{BANK_SCORE}
module {TOP};
{ports}
    int cycles, completed, bank_failures, softmax_outputs, probability_errors, signal_errors;
    bit softmax_phase;
{banks}
    task automatic report_banks;
        bank_failures = 0;
{coverage}
    endtask
    time last_rising_edge;
    task automatic signal_mismatch(input string signal_name, input string detail);
        if (signal_errors < 8)
            $display("SHELL_SIGNAL_MISMATCH name=%s cycle=%0d time=%0t since_rise=%0t %s",
                     signal_name, cycles, $time, $time-last_rising_edge, detail);
        signal_errors++;
    endtask
    task automatic check_pins;
{public}
{pin_checks}
    endtask
    always #10 clk = !clk;
    // Compare all 14 public outputs and every declared macro pin on both
    // halves of each clock after combinational and memory outputs settle.
    always @(posedge clk) begin
        last_rising_edge = $time;
        cycles++;
        #3;
        check_pins();
        if (rst_n && ref_done_valid) completed++;
    end
    always @(negedge clk) begin
        #1;
        check_pins();
    end
    task automatic next_edge;
        @(negedge clk);
        #2;
    endtask
    task automatic write_word(input logic [1:0] kind, input logic [9:0] address,
                              input logic [2047:0] value);
        load_kind = kind;
        load_addr = address;
        load_data = value;
        load_valid = 1;
        #1;
        if (!ref_load_ready) $fatal(1,"SHELL_LOAD_NOT_READY kind=%0d", kind);
        next_edge();
        if (ref_load_error) $fatal(1,"SHELL_LOAD_ERROR");
        load_valid = 0;
    endtask
    task automatic compute_word(input logic [9:0] activation_address, input logic [3:0] slot);
        cmd_activation = activation_address;
        cmd_weight = 5'd17;
        cmd_mask = 5'd21;
        cmd_output = slot;
        cmd_valid = 1;
        #1;
        if (!ref_cmd_ready) $fatal(1,"SHELL_CMD_NOT_READY");
        next_edge();
        cmd_valid = 0;
        repeat (10) next_edge();
        if (!ref_cmd_ready) $fatal(1,"SHELL_CMD_DID_NOT_DRAIN");
    endtask
    task automatic softmax_row;
        // Two score pairs in native bank 0, two weight pairs in bank 1.
        // Both passes visit the low and high half of each packed word.
        softmax_phase = 1;
        load_kind = 1;
        softmax_cfg_length = 4;
        softmax_cfg_valid = 1;
        #1;
        if (!ref_softmax_cfg_ready) $fatal(1,"SHELL_SOFTMAX_CFG_HANDSHAKE");
        next_edge();
        softmax_cfg_valid = 0;
        softmax_in_valid = 1;
        for (int key=0; key<4; key++) begin
            softmax_in_score = 16'd0;
            case (key)
                1: softmax_in_size = 2;
                2: softmax_in_size = 0;
                default: softmax_in_size = 1;
            endcase
            #1;
            if (ref_softmax_cfg_error || !ref_softmax_in_ready || ref_load_ready || ref_cmd_ready)
                $fatal(1,"SHELL_SOFTMAX_INPUT_HANDSHAKE key=%0d", key);
            next_edge();
        end
        softmax_in_valid = 0;
        for (int key=0; key<4; key++) begin
            logic [15:0] expected;
            // Equal scores give weights 1, 2, 0 and 1. Round 65535*w/4.
            case (key)
                1: expected = 16'd32768;
                2: expected = 16'd0;
                default: expected = 16'd16384;
            endcase
            for (int wait_cycles=0; wait_cycles<128 && !ref_softmax_out_valid; wait_cycles++)
                next_edge();
            if (!ref_softmax_out_valid) begin
                report_banks();
                $fatal(1,"SHELL_SOFTMAX_OUTPUT_TIMEOUT key=%0d", key);
            end
            $display("TRI_SHELL_SOFTMAX_OUTPUT key=%0d value=%0d last=%0d",
                     key, ref_softmax_out_probability, ref_softmax_out_last);
            $display("TRI_SHELL_SOFTMAX_PAIR key=%0d expected=%0d ref=%0d split=%0d ref_valid=%0d split_valid=%0d ref_last=%0d split_last=%0d",
                     key, expected, ref_softmax_out_probability, split_softmax_out_probability,
                     ref_softmax_out_valid, split_softmax_out_valid, ref_softmax_out_last, split_softmax_out_last);
            if (ref_softmax_out_last !== (key == 3) || ref_softmax_out_probability !== expected ||
                !split_softmax_out_valid || split_softmax_out_last !== (key == 3) ||
                split_softmax_out_probability !== expected) probability_errors++;
            softmax_outputs++;
            softmax_out_ready = 1;
            next_edge();
            softmax_out_ready = 0;
        end
        softmax_phase = 0;
    endtask
    logic [2047:0] payload, weights;
    int public_reads;
    initial begin
        // Start with an explicit asynchronous reset transition, then release
        // on a falling edge after the macros and both datapaths have settled.
        rst_n = 1;
        #1 rst_n = 0;
        repeat (3) next_edge();
        rst_n = 1;
        load_row_enable = '1;
        for (int i=0; i<64; i++) begin
            payload[i*32+:32] = 32'h6c8f673b ^ (32'h9e3779b9 * (i+1));
            weights[i*32+:32] = 32'h5038ab09 + 32'h83d74e5d * i;
        end
        write_word(0, 17, weights);
        load_row_enable = 32'h55555555;
        write_word(0, 17, ~weights);
        load_row_enable = '1;
        write_word(1, 319, payload);
        write_word(1, 395, ~payload);
        write_word(1, 907, ~payload);
        write_word(2, 21, payload);
        activation_reloaded = 1;
        next_edge();
        activation_reloaded = 0;
        // This mapped strip uses the lower nine matrix address bits. Its
        // softmax weight-read pass below is the physical path to bank 1.
        compute_word(319, 3);
        compute_word(395, 6);
        if (completed != 2) $fatal(1,"SHELL_COMPLETIONS count=%0d", completed);
        write_word(3, 9, payload);
        next_edge();
        read_output = 9;
        read_valid = 1;
        next_edge();
        if (!ref_result_valid || ref_result_data !== payload[1023:0] ||
            !split_result_valid || split_result_data !== payload[1023:0])
            signal_mismatch("public.context_readback", $sformatf("expected=%h ref=%h split=%h",payload[1023:0],ref_result_data,split_result_data));
        else public_reads++;
        read_valid = 0;
        next_edge();
        softmax_row();
        report_banks();
        if (bank_failures || probability_errors || signal_errors || softmax_outputs != 4 || public_reads != 1)
            $fatal(1,"SHELL_DIFFERENTIAL_FAILURE bank_failures=%0d probability_errors=%0d signal_errors=%0d outputs=%0d",
                   bank_failures, probability_errors, signal_errors, softmax_outputs);
        $display("TRI_MEMORY_SHELL_DIFFERENTIAL_PASS banks=28 commands=%0d public_reads=%0d cycles=%0d",
                  completed, public_reads, cycles);
        $finish;
    end
    initial begin
        #10000;
        $fatal(1,"SHELL_PROBE_TIMEOUT");
    end
endmodule
"""


def generate(original_path, shell_path, output):
    original_data = original_path.read_bytes()
    require(digest(original_data) == CORE_SHA256, "Representative original core has another digest")
    original, shell = original_data.decode(), shell_path.read_text()
    widths = parse_header(original)
    require(parse_header(shell) == widths, "Candidate public interface differs")
    banks, pin_checks, coverage, cases = generate_banks(original, shell)
    tb = make_tb(generate_ports(widths), banks, pin_checks, coverage)
    ref, count = re.subn(rf"(?m)^(module\s+){CORE}\b", rf"\g<1>{REFERENCE}", original)
    require(count == 1 and ref.replace("module " + REFERENCE + "(", "module " + CORE + "(", 1) == original,
            "Reference rename changed more than its definition token")
    output.mkdir(parents=True, exist_ok=True)
    products = {f"{TOP}.sv": tb.encode(), f"{REFERENCE}.v": ref.encode()}
    for name, data in products.items():
        (output / name).write_bytes(data)
    return {"scope": "One physically mapped core with both independent sets of 28 native memories",
            "core": CORE, "top": TOP, "public_outputs": OUTPUTS, "bank_pins": cases,
            "original_sha256": digest(original_data), "shell_sha256": digest(shell.encode()),
            "generated_sha256": {k: digest(v) for k, v in products.items()}}


def verify(log):
    text = log.read_text()
    for ref_prefix, split_prefix in (("TRI_SHELL_BANK ", "TRI_SHELL_SPLIT_BANK "),
                                     ("TRI_SHELL_SOFTMAX_BANK ", "TRI_SHELL_SOFTMAX_SPLIT_BANK ")):
        ref_rows = sorted(line[len(ref_prefix):] for line in text.splitlines() if line.startswith(ref_prefix))
        split_rows = sorted(line[len(split_prefix):] for line in text.splitlines() if line.startswith(split_prefix))
        require(ref_rows and ref_rows == split_rows, f"Unequal per-side coverage for {ref_prefix.strip()}")
    banks = {}
    for name, writes, reads, checked, partial, masked_reads, cycles in re.findall(
            r"^TRI_SHELL_BANK name=(\w+) writes=(\d+) reads=(\d+) checked=(\d+) "
            r"partial=(\d+) masked_reads=(\d+) cycles=(\d+)$",
            text, re.M):
        values = dict(zip(("writes", "reads", "checked", "partial", "masked_reads", "cycles"),
                          map(int, (writes, reads, checked, partial, masked_reads, cycles))))
        require(name not in banks and min(values[k] for k in ("writes", "reads", "checked")) >= 1,
                f"Duplicate or missing transaction coverage on {name}")
        require(values["masked_reads"] <= values["checked"] <= values["reads"] and
                values["partial"] <= values["writes"],
                f"Inconsistent transaction counts on {name}")
        banks[name] = values
    expected = {f"{group}_{i}" for group, (n, *_) in BANKS.items() for i in range(n)}
    require(set(banks) == expected, "Missing per-bank differential evidence")
    require(all(x["partial"] >= 1 and x["masked_reads"] >= 1 for k, x in banks.items() if k.startswith("weights_")),
            "Missing write or verified readback of a masked weight word")
    scratch = {}
    for row in re.findall(r"^TRI_SHELL_SOFTMAX_BANK name=(\w+) w0=(\d+) w1=(\d+) r0=(\d+) r1=(\d+) "
                          r"checked0=(\d+) checked1=(\d+) other=(\d+)$", text, re.M):
        name, *counts = row
        require(name not in scratch and list(map(int, counts)) == [1, 1, 2, 2, 2, 2, 0],
                f"Invalid packed-word write/read/readback counts for {name}")
        scratch[name] = dict(zip(("writes_at_0", "writes_at_1", "reads_at_0", "reads_at_1",
                                   "checked_at_0", "checked_at_1", "other"), map(int, counts)))
    require(set(scratch) == {"inputs_0", "inputs_1"}, "Missing softmax score or weight bank")
    outputs = [tuple(map(int, row)) for row in re.findall(
        r"^TRI_SHELL_SOFTMAX_OUTPUT key=(\d+) value=(\d+) last=(\d+)$", text, re.M)]
    require(outputs == [(0, 16384, 0), (1, 32768, 0), (2, 0, 0), (3, 16384, 1)],
            "Wrong quantized softmax output, order, mask, or last flag")
    pairs = [tuple(map(int, row)) for row in re.findall(
        r"^TRI_SHELL_SOFTMAX_PAIR key=(\d+) expected=(\d+) ref=(\d+) split=(\d+) ref_valid=(\d+) "
        r"split_valid=(\d+) ref_last=(\d+) split_last=(\d+)$", text, re.M)]
    require(pairs == [(key, value, value, value, 1, 1, last, last) for key, value, last in outputs],
            "Missing or incorrect independent per-side softmax values or handshakes")
    summary = re.findall(r"^TRI_MEMORY_SHELL_DIFFERENTIAL_PASS banks=28 commands=(\d+) public_reads=(\d+) cycles=(\d+)$",
                         text, re.M)
    require(len(summary) == 1 and not re.search(r"^%Error|%Fatal|^SHELL_", text, re.M),
            "Missing unique success or present fatal diagnostic")
    commands, public_reads, cycles = map(int, summary[0])
    require(commands == 2 and public_reads == 1 and all(x["cycles"] == cycles for x in banks.values()),
            "Invalid completion totals")
    return {"matched_native_banks": len(banks), "banks": banks, "cycles": cycles,
            "completed_commands": commands, "known_public_context_reads": public_reads,
            "softmax_native_banks": scratch, "softmax_probabilities": [row[1] for row in outputs],
            "native_log_sha256": digest(log.read_bytes())}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--original", type=Path)
    parser.add_argument("--shell", type=Path)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--log", type=Path)
    args = parser.parse_args()
    if args.log:
        if args.original or args.shell:
            parser.error("--log is exclusive with generation inputs")
        result = verify(args.log)
        if args.output:
            args.output.mkdir(parents=True, exist_ok=True)
            (args.output / "probe-checked.json").write_text(json.dumps(result, indent=2) + "\n")
    else:
        if not all((args.original, args.shell, args.output)):
            parser.error("generation requires --original, --shell and --output")
        result = generate(args.original, args.shell, args.output)
        (args.output / "probe-spec.json").write_text(json.dumps(result, indent=2) + "\n")
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
