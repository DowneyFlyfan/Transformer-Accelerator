`timescale 1ns/1ps
`default_nettype none

// Feed the same accepted origin stream to native size banks and to the retained
// frame lookup. Each accepted descriptor opens one bank frame. Only a layer
// marked for retention exposes compact-rank lookup after its final map drains.
module tri_oracle_frame_token_sizes (
    input wire logic clk, rst_n,
    input wire logic cfg_valid, cfg_retain, output wire logic cfg_ready,
    output wire logic bank_frame_valid, input wire logic bank_frame_ready,
    input wire logic [31:0] cfg_tag, cfg_generation, input wire logic [4:0] cfg_layer,
    input wire logic [15:0] cfg_epoch, input wire logic [10:0] cfg_frame_tokens,
    input wire logic [9:0] cfg_image_start,
    input wire logic merge_valid, output wire logic merge_ready,
    input wire logic [9:0] merge_index, merge_origin, input wire logic merge_last,
    output wire logic bank_valid, input wire logic bank_ready,
    output wire logic [9:0] bank_origin, output wire logic bank_last,
    output wire logic map_drained,
    output wire logic frame_valid, map_error,
    input wire logic prepare_valid, output wire logic prepare_ready,
    input wire logic [31:0] prepare_tag, prepare_generation, input wire logic [4:0] prepare_layer,
    input wire logic [15:0] prepare_epoch, prepare_query,
    output wire logic prepared, prepared_error, output wire logic [10:0] prepared_position,
    input wire logic release_valid, output wire logic release_ready,
    output wire logic native_query_valid, input wire logic native_query_ready,
    output wire logic [9:0] native_query_position,
    input wire logic native_size_valid, output wire logic native_size_ready,
    input wire logic [9:0] native_size_count, input wire logic native_size_last, native_error,
    input wire logic size_req_valid, output wire logic size_req_ready,
    input wire logic [31:0] size_req_tag, size_req_generation, input wire logic [4:0] size_req_layer,
    input wire logic [15:0] size_req_epoch, size_req_query, input wire logic [10:0] size_req_position,
    input wire logic [9:0] size_req_slot,
    output wire logic size_rsp_valid, input wire logic size_rsp_ready, output wire logic size_rsp_error,
    output wire logic [31:0] size_rsp_tag, size_rsp_generation, output wire logic [4:0] size_rsp_layer,
    output wire logic [15:0] size_rsp_epoch, size_rsp_query, output wire logic [10:0] size_rsp_position,
    output wire logic [9:0] size_rsp_slot, size_rsp_size
);

    logic loading, retained, lookup_cfg_ready, lookup_frame_valid, lookup_prepare_ready;
    logic dispatch_ready, position_valid, position_ready, frame_slot_ready;
    logic [9:0] bank_index;

    // A pending delivery can outlive source LAST when one sink stalls. The bank
    // and the position table both advertise readiness independently of valid.
    assign frame_slot_ready = !loading && map_drained && lookup_cfg_ready;
    assign bank_frame_valid = cfg_valid && frame_slot_ready;
    assign cfg_ready = frame_slot_ready && bank_frame_ready;
    assign merge_ready = loading && dispatch_ready;
    assign frame_valid = retained && !loading && map_drained && lookup_frame_valid;
    assign prepare_ready = frame_valid && !cfg_valid && lookup_prepare_ready;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            loading <= 0;
            retained <= 0;
        end else if (cfg_valid && cfg_ready) begin
            loading <= 1;
            retained <= cfg_retain;
        end else if (merge_valid && merge_ready && merge_last) loading <= 0;
    end

    tri_oracle_merge_map_dispatch dispatch (
        .clk(clk), .rst_n(rst_n), .merge_valid(merge_valid && loading),
        .retain_map(retained && (!map_error || position_ready)), .merge_ready(dispatch_ready),
        .merge_index(merge_index), .merge_origin(merge_origin), .merge_last(merge_last),
        .bank_valid(bank_valid), .bank_ready(bank_ready), .position_valid(position_valid),
        .position_ready(position_ready), .map_index(bank_index), .map_origin(bank_origin),
        .map_last(bank_last), .drained(map_drained)
    );

    tri_oracle_retained_row_sizes sizes (
        .clk(clk), .rst_n(rst_n),
        .cfg_valid(cfg_valid && cfg_ready && cfg_retain), .cfg_ready(lookup_cfg_ready),
        .cfg_tag(cfg_tag), .cfg_generation(cfg_generation),
        .cfg_layer(cfg_layer), .cfg_epoch(cfg_epoch),
        .cfg_frame_tokens(cfg_frame_tokens), .cfg_image_start(cfg_image_start),
        .map_valid(position_valid), .map_ready(position_ready),
        .map_index(bank_index), .map_origin(bank_origin),
        .map_last(bank_last), .frame_valid(lookup_frame_valid),
        .map_error(map_error), .prepare_valid(prepare_valid && frame_valid && !cfg_valid),
        .prepare_ready(lookup_prepare_ready), .prepare_tag(prepare_tag),
        .prepare_generation(prepare_generation), .prepare_layer(prepare_layer),
        .prepare_epoch(prepare_epoch), .prepare_query(prepare_query),
        .prepared(prepared), .prepared_error(prepared_error),
        .prepared_position(prepared_position), .release_valid(release_valid),
        .release_ready(release_ready), .native_query_valid(native_query_valid),
        .native_query_ready(native_query_ready), .native_query_position(native_query_position),
        .native_size_valid(native_size_valid), .native_size_ready(native_size_ready),
        .native_size_count(native_size_count), .native_size_last(native_size_last),
        .native_error(native_error), .size_req_valid(size_req_valid),
        .size_req_ready(size_req_ready), .size_req_tag(size_req_tag),
        .size_req_generation(size_req_generation), .size_req_layer(size_req_layer),
        .size_req_epoch(size_req_epoch), .size_req_query(size_req_query),
        .size_req_position(size_req_position), .size_req_slot(size_req_slot),
        .size_rsp_valid(size_rsp_valid), .size_rsp_ready(size_rsp_ready),
        .size_rsp_error(size_rsp_error), .size_rsp_tag(size_rsp_tag),
        .size_rsp_generation(size_rsp_generation), .size_rsp_layer(size_rsp_layer),
        .size_rsp_epoch(size_rsp_epoch), .size_rsp_query(size_rsp_query),
        .size_rsp_position(size_rsp_position), .size_rsp_slot(size_rsp_slot),
        .size_rsp_size(size_rsp_size)
    );
endmodule
`default_nettype wire
