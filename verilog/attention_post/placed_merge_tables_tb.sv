`timescale 1ns/1ps
`default_nettype none
module placed_merge_tables_tb;
    logic clk = 0;
    always #10 clk = !clk;
    logic [18:0] request[5];
    wire [79:0] word[5];
    // The five instances in this include are emitted from the placed hierarchy.
    `include "placed_merge_table_instances.svh"

    logic [9:0] maps[22*576];
    logic [9:0] reference_table[576];
    string map_file, trace_file;
    integer trace, reads = 0, writes = 0, ignored = 0;

    task automatic drive(input bit enable, input bit write_entry, input int entry,
                         input logic [9:0] value);
        for (int bank = 0; bank < 5; bank++) request[bank] = '0;
        request[entry/128] = {enable, write_entry, 7'(entry%128), value};
        @(negedge clk);
    endtask

    task automatic store_entry(input int entry, input logic [9:0] value);
        drive(1, 1, entry, value);
        reference_table[entry] = value;
        writes++;
    endtask

    task automatic read_word(input int entry);
        int base;
        logic [79:0] expected;
        base = (entry/8)*8;
        for (int lane = 0; lane < 8; lane++) expected[10*lane+:10] = reference_table[base+lane];
        drive(1, 0, entry, '0);
        if (word[entry/128] !== expected)
            $fatal(1, "PLACED_TABLE_MISMATCH entry=%0d expected=%020h observed=%020h", entry, expected, word[entry/128]);
        $fdisplay(trace, "%0d %020h", entry, word[entry/128]);
        reads++;
    endtask

    initial begin
        if (!$value$plusargs("MAP=%s",map_file) || !$value$plusargs("TRACE=%s",trace_file))
            $fatal(1,"Missing map or observed-output path");
        $readmemh(map_file,maps);
        trace = $fopen(trace_file,"w");
        if (!trace) $fatal(1,"Cannot create output trace");
        for (int bank = 0; bank < 5; bank++) request[bank] = '0;
        @(negedge clk);
        // Initialize every entry before checking that partial writes preserve its neighbors.
        for (int entry = 0; entry < 576; entry++) store_entry(entry, 10'(entry*347+161));
        for (int entry = 0; entry < 576; entry += 8) read_word(entry);
        for (int entry = 575; entry >= 0; entry--) begin
            store_entry(entry, ~reference_table[entry]);
            read_word(entry);
            drive(0, 1, entry, ~reference_table[entry]);
            ignored++;
            read_word(entry);
        end
        for (int layer = 0; layer < 22; layer++) begin
            for (int entry = 0; entry < 576; entry++) begin
                store_entry(entry, maps[layer*576+entry]);
                read_word(entry);
            end
            for (int entry = 575; entry >= 0; entry -= 8) read_word(entry);
        end
        $fclose(trace);
        $display("PLACED_MERGE_TABLES_PASS banks=5 entries=576 layers=22 writes=%0d ignored=%0d reads=%0d",writes,ignored,reads);
        $finish;
    end
endmodule
`default_nettype wire
