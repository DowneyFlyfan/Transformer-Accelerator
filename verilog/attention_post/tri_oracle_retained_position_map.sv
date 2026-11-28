`timescale 1ns/1ps
`default_nettype none

// Observe the cumulative image map accepted by the five aggregator banks.
// A surviving patch maps to itself. Store one bit per original patch and
// resolve retained ranks without supplying the original position from software.
module tri_oracle_retained_position_map (
    input wire logic clk, rst_n,
    input wire logic cfg_valid, output wire logic cfg_ready,
    input wire logic [31:0] cfg_tag, cfg_generation,
    input wire logic [4:0] cfg_layer, input wire logic [15:0] cfg_epoch,
    input wire logic [10:0] cfg_frame_tokens, input wire logic [9:0] cfg_image_start,
    input wire logic map_valid, output wire logic map_ready,
    input wire logic [9:0] map_index, map_origin, input wire logic map_last,
    output wire logic frame_valid, map_error,
    input wire logic req_valid, output wire logic req_ready,
    input wire logic [31:0] req_tag, req_generation,
    input wire logic [4:0] req_layer, input wire logic [15:0] req_epoch, req_rank,
    output wire logic rsp_valid, input wire logic rsp_ready, output logic rsp_error,
    output logic [31:0] rsp_tag, rsp_generation, output logic [4:0] rsp_layer,
    output logic [15:0] rsp_epoch, rsp_rank, output logic [10:0] rsp_position
);
    localparam int PATCHES = 576;
    typedef enum logic [2:0] {Idle, Load, Scan, Respond} state_t;
    state_t state;
    logic [31:0] tag, generation;
    logic [4:0] layer;
    logic [15:0] epoch;
    logic [9:0] image_start, index, roots, scan_index, roots_to_skip;
    logic [10:0] frame_tokens, image_limit;
    logic [PATCHES-1:0] survives;
    logic loaded, failed, bad_map, bad_descriptor, bad_request, self_root;

    assign cfg_ready = state == Idle;
    assign map_ready = state == Load;
    assign frame_valid = loaded;
    assign map_error = failed;
    assign req_ready = state == Idle && !cfg_valid;
    assign rsp_valid = state == Respond;
    assign image_limit = 11'(image_start) + 11'(roots);
    assign self_root = map_index == map_origin;

    always_comb begin
        bad_descriptor = cfg_frame_tokens == 0 || cfg_frame_tokens > 1024 ||
                         11'(cfg_image_start) >= cfg_frame_tokens;
        bad_request = !loaded || req_rank >= 16'(frame_tokens) ||
                      {req_tag,req_generation,req_layer,req_epoch} != {tag,generation,layer,epoch};
        bad_map = index >= 576 || map_index != index || map_origin > index ||
                  map_last != (index == 575);
        if (map_origin < index && map_origin < 576 && !survives[map_origin]) bad_map = 1;
        if (map_last && image_limit + 11'(self_root) > frame_tokens) bad_map = 1;
        // synthesis translate_off
        if ($isunknown({cfg_frame_tokens,cfg_image_start,cfg_tag,cfg_generation,cfg_layer,cfg_epoch})) bad_descriptor = 1;
        if ($isunknown({req_tag,req_generation,req_layer,req_epoch,req_rank})) bad_request = 1;
        if ($isunknown({map_index,map_origin,map_last})) bad_map = 1;
        // synthesis translate_on
    end

    // Every bit is overwritten in order before a query is admitted. The only
    // read during loading checks a strictly earlier, already-written root.
    always_ff @(posedge clk)
        if (map_valid && map_ready && index < 576) survives[index] <= self_root;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= Idle; loaded <= 0; failed <= 0;
            tag <= 0; generation <= 0; layer <= 0; epoch <= 0;
            image_start <= 0; frame_tokens <= 0; index <= 0; roots <= 0;
            scan_index <= 0; roots_to_skip <= 0;
            rsp_tag <= 0; rsp_generation <= 0; rsp_layer <= 0; rsp_epoch <= 0;
            rsp_rank <= 0; rsp_position <= 0; rsp_error <= 0;
        end else case (state)
            Idle: if (cfg_valid) begin
                tag <= cfg_tag; generation <= cfg_generation; layer <= cfg_layer; epoch <= cfg_epoch;
                image_start <= cfg_image_start; frame_tokens <= cfg_frame_tokens;
                loaded <= 0; failed <= bad_descriptor; index <= 0; roots <= 0;
                if (!bad_descriptor) state <= Load;
            end else if (req_valid) begin
                rsp_tag <= req_tag; rsp_generation <= req_generation; rsp_layer <= req_layer;
                rsp_epoch <= req_epoch; rsp_rank <= req_rank; rsp_position <= 0; rsp_error <= bad_request;
                state <= Respond;
                if (!bad_request) begin
                    if (req_rank < 16'(image_start)) rsp_position <= 11'(req_rank);
                    else if (req_rank >= 16'(image_limit)) rsp_position <= 11'(req_rank) - 11'(roots) + 11'd576;
                    else begin
                        scan_index <= 0; roots_to_skip <= 10'(req_rank) - image_start; state <= Scan;
                    end
                end
            end
            Load: if (map_valid) begin
                if (bad_map) failed <= 1;
                if (self_root && index < 576) roots <= roots + 1'b1;
                if (index < 576) index <= index + 1'b1;
                if (map_last) begin
                    loaded <= !failed && !bad_map;
                    state <= Idle;
                end
            end
            Scan: begin
                if (survives[scan_index] && roots_to_skip == 0) begin
                    rsp_position <= 11'(image_start) + 11'(scan_index); state <= Respond;
                end else if (scan_index == 575) begin
                    rsp_error <= 1; state <= Respond;
                end else begin
                    scan_index <= scan_index + 1'b1;
                    if (survives[scan_index]) roots_to_skip <= roots_to_skip - 1'b1;
                end
            end
            Respond: if (rsp_ready) state <= Idle;
            default: begin state <= Idle; loaded <= 0; failed <= 1; end
        endcase
    end
endmodule
`default_nettype wire
