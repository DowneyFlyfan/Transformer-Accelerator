`timescale 1ns/1ps
`default_nettype none

// Send every accepted origin to the native size banks. In a retained layer,
// send the same origin and index to the position table. Each sink may stall.
module tri_oracle_merge_map_dispatch (
    input  wire logic clk, rst_n,
    input  wire logic merge_valid, retain_map,
    output wire logic merge_ready,
    input  wire logic [9:0] merge_index, merge_origin,
    input  wire logic merge_last,
    output logic bank_valid, position_valid,
    input  wire logic bank_ready, position_ready,
    output logic [9:0] map_index, map_origin,
    output logic map_last,
    output wire logic drained
);
    assign merge_ready = (!bank_valid || bank_ready) && (!position_valid || position_ready);
    assign drained = !bank_valid && !position_valid;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            bank_valid <= 0;
            position_valid <= 0;
            map_index <= 0;
            map_origin <= 0;
            map_last <= 0;
        end else if (merge_ready && merge_valid) begin
            map_index <= merge_index;
            map_origin <= merge_origin;
            map_last <= merge_last;
            bank_valid <= 1;
            position_valid <= retain_map;
        end else begin
            if (bank_ready) bank_valid <= 0;
            if (position_ready) position_valid <= 0;
        end
    end
endmodule

`default_nettype wire
