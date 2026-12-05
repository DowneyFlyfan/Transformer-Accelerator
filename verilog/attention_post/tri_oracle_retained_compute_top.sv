`timescale 1ns/1ps
`default_nettype none

// The host programs frames and serves the external byte-addressed memory ports.
// Equal byte addresses across those ports must refer to the same storage.
module tri_oracle_retained_compute_top (
    input logic clk,rst_n,cancel,
    input logic image_cfg_valid,output logic image_cfg_ready,
    input wire tri_oracle_image_post_types_v1::descriptor_t image_cfg,
    output logic [10:0] text_rows_pending,
    output logic mixed_done_valid,input logic mixed_done_ready,output logic mixed_done_error,
    output tri_oracle_image_post_types_v1::mixed_error_t mixed_done_error_code,
    output logic [31:0] mixed_done_tag,mixed_done_generation,
    output logic [4:0] mixed_done_layer,output logic [15:0] mixed_done_epoch,
    output logic [10:0] mixed_done_image_rows,mixed_done_text_rows,
    output logic [63:0] mixed_done_target_base,
    input wire tri_oracle_next_c_types_v1::request_t next_c_request,
    output wire tri_oracle_next_c_types_v1::response_t next_c_response,
    input logic cfg_valid,output logic cfg_ready,
    input logic [10:0] cfg_frame_tokens,
    input logic [31:0] cfg_tag,cfg_generation,input logic [4:0] cfg_layer,cfg_tokens,
    input logic [15:0] cfg_epoch,input logic [9:0] cfg_slot,
    input logic [63:0] cfg_weight_base,cfg_weight_bytes,cfg_cache_base,cfg_cache_bytes,
    input logic [239:0] cfg_shifts,input logic [95:0] cfg_shift_biases,input logic [359:0] cfg_head_units,
    input logic angle_valid,angle_last,output logic angle_ready,input logic [511:0] angle_cos,angle_sin,
    output logic operand_req_valid,input logic operand_req_ready,
    output logic [63:0] operand_req_address,output logic [4:0] operand_req_length,
    input logic operand_rsp_valid,operand_rsp_last,operand_rsp_error,input logic [63:0] operand_rsp_data,output logic operand_rsp_ready,

    output logic cache_write_valid,input logic cache_write_ready,
    output logic [63:0] cache_write_address,output logic [511:0] cache_write_data,output logic [4:0] cache_write_length,
    input logic cache_write_rsp_valid,cache_write_rsp_error,output logic cache_write_rsp_ready,
    output logic memory_read_valid,input logic memory_read_ready,
    output logic [63:0] memory_read_address,output logic [4:0] memory_read_length,
    input logic memory_rsp_valid,memory_rsp_last,memory_rsp_error,input logic [63:0] memory_rsp_data,output logic memory_rsp_ready,

    output logic batch_done_valid,batch_done_error,input logic batch_done_ready,
    output logic [31:0] batch_done_tag,batch_done_generation,
    output logic committed_valid,output logic [9:0] committed_first_slot,output logic [10:0] committed_tokens,
    output logic frame_ready,projection_owned,reset_required,
    output logic wr_req_valid,input logic wr_req_ready,output logic [63:0] wr_address,output logic [4:0] wr_length,
    output logic wr_data_valid,input logic wr_data_ready,output logic [63:0] wr_data,
    output logic wr_last,wr_rsp_ready,input logic wr_rsp_valid,wr_error,
    output logic rd_req_valid,input logic rd_req_ready,output logic [63:0] rd_address,output logic [4:0] rd_length,
    input logic rd_rsp_valid,output logic rd_rsp_ready,input logic [63:0] rd_data,input logic rd_last,rd_error,
    input logic [1023:0] cfg_head_alphas,

    input logic pre_cfg_valid,
    output logic pre_cfg_ready,
    input logic pre_cfg_new_image,
    input logic [11:0] pre_cfg_minimum_matches,
    input logic [31:0] pre_cfg_tag_base,
    input logic [4:0] pre_cfg_layer,
    input logic [15:0] pre_cfg_epoch,
    input logic [9:0] pre_cfg_image_start,
    input logic [9:0] pre_cfg_input_rows,
    input logic [63:0] pre_cfg_raw_frame_base,
    input logic [63:0] pre_cfg_raw_frame_bytes,
    input logic [63:0] pre_cfg_metadata_base,
    input logic [63:0] pre_cfg_metadata_bytes,
    input logic [63:0] pre_cfg_gamma_base,
    input logic [63:0] pre_cfg_gamma_bytes,
    input logic [63:0] pre_cfg_compact_output_base,
    input logic signed [7:0] pre_cfg_gamma_exponent,
    input logic signed [8:0] pre_cfg_common_unit,
    input logic next_req_valid,
    input logic next_req_write,
    input logic next_rsp_ready,
    input logic next_release_valid,
    output logic next_req_ready,
    output logic next_rsp_valid,
    output logic next_rsp_error,
    output logic next_release_ready,
    input logic [9:0] next_req_word,
    input logic [63:0] next_req_data,
    output logic [63:0] next_rsp_data,
    output logic vector_req_valid,
    output logic vector_rsp_ready,
    input logic vector_req_ready,
    input logic vector_rsp_valid,
    input logic vector_rsp_error,
    output logic [63:0] vector_req_address,
    output logic [511:0] vector_req_data,
    output logic pre_done_valid,
    output logic pre_done_error,
    output logic epoch_fault,
    output logic frame_protect,
    output logic metadata_needs_rebuild,
    output logic normalizer_port_idle,
    output logic idle,
    input logic pre_done_ready,
    input logic metadata_rebuilt,
    output logic [31:0] pre_done_tag_base,
    output logic [4:0] pre_done_layer,
    output logic [15:0] pre_done_epoch,
    output logic [9:0] pre_done_input_count,
    output logic [9:0] pre_done_kept_count,
    input tri_oracle_token_size_types::request_t next_size_request,
    output tri_oracle_token_size_types::response_t next_size_response,
    output logic [9:0] next_size_out_origin,
    output logic post_done_valid,
    input logic post_done_ready,
    output logic post_done_error,
    output logic post_epoch_fault,
    output logic post_active,
    output logic [31:0] post_done_tag_base,
    output logic [4:0] post_done_layer,
    output logic [15:0] post_done_epoch,
    output logic [9:0] post_done_count,
    output logic [63:0] post_done_code_base,
    output logic [63:0] post_done_feature_base,
    output logic [127:0] post_done_bundle_id,
    output logic feature_req_valid,
    input logic feature_req_ready,
    output logic [63:0] feature_req_address,
    output logic [4:0] feature_req_length,
    output logic feature_data_valid,
    input logic feature_data_ready,
    output logic feature_data_last,
    output logic [63:0] feature_data,
    output logic [7:0] feature_strobe,
    input logic feature_rsp_valid,
    output logic feature_rsp_ready,
    input logic feature_rsp_error,
    input logic ff_program_valid,output logic ff_program_ready,
    input tri_oracle_FF_frame_types_v2::frame_t ff_program_frame,
    output logic ff_owner,ff_epoch_fault,
    output logic ff_row_done_valid,ff_row_done_error,input logic ff_row_done_ready,
    output logic [31:0] ff_row_done_tag,output logic [9:0] ff_row_done_rank,
    output logic ff_frame_done_valid,ff_frame_done_error,input logic ff_frame_done_ready,
    output logic [9:0] ff_completed_rows,
    output logic [7:0] wr_strobe
);
    tri_oracle_fabric_owner_types::request_t fabric_request;
    tri_oracle_fabric_owner_types::response_t fabric_response;
    tri_oracle_merge_range_types::request_t fabric_merge_request;
    tri_oracle_merge_range_types::response_t fabric_merge_response;
    tri_oracle_token_size_types::request_t fabric_size_request;
    tri_oracle_token_size_types::response_t fabric_size_response;
    tri_oracle_wac_softmax_types::request_t softmax_request;
    tri_oracle_wac_softmax_types::response_t softmax_response;
    logic [2047:0] fabric_sign_data;
    logic [9:0] fabric_size_out_origin;
    logic classifier_rst_n;
    logic [399:0] head_request;
    logic [72:0] head_response;
    logic [533:0] ff_strip_request;
    logic [111:0] ff_strip_response;
    logic store_acquire_valid, store_acquire_ready, store_context_owned;
    logic store_release_valid, store_release_ready;
    logic store_req_valid, store_req_ready, store_req_write;
    logic [9:0] store_req_word;
    logic [63:0] store_req_data, store_rsp_data;
    logic store_rsp_valid, store_rsp_ready, store_rsp_error;

    tri_oracle_retained_image_post_normalizer_v1 #(
        .PREDICT_HEADS(1'b1),
        .SUPPORT_TEXT(1'b1),
        .SUPPORT_FF(1'b1)
    ) controller (.*);

    tri_oracle_compute_fabric #(
        .AGGREGATOR_SIGN_BANK(1'b1),
        .AGGREGATOR_MERGE_TABLE(1'b1),
        .LOCAL_TOKEN_SIZES(1'b1),
        .LOCAL_TOKEN_MERGE(1'b1),
        .CORE_STRIP_PREDICTOR(1'b1),
        .CORE_HEAD_PREDICTOR(1'b1)
    ) fabric (
        .clk,
        .rst_n(fabric_request.rst_n),
        .persistent_rst_n(rst_n),
        .load_valid(fabric_request.load_valid),
        .load_core(fabric_request.load_core),
        .load_kind(fabric_request.load_kind),
        .load_addr(fabric_request.load_addr),
        .load_data(fabric_request.load_data),
        .load_row_enable(fabric_request.load_rows),
        .load_error(fabric_response.load_error),
        .cmd_valid(fabric_request.cmd_valid),
        .cmd_ready(fabric_response.cmd_ready),
        .cmd_clusters(fabric_request.cmd_clusters),
        .cmd_weight(fabric_request.cmd_weight),
        .cmd_mask(fabric_request.cmd_mask),
        .cmd_activation(fabric_request.cmd_activation),
        .cmd_output(fabric_request.cmd_output),
        .cmd_accumulate(fabric_request.cmd_accumulate),
        .cmd_reduce(fabric_request.cmd_reduce),
        .core_score_select(fabric_request.core_select),
        .activation_reloaded(fabric_request.activation_reloaded),
        .out_valid(fabric_response.out_valid),
        .out_ready(fabric_request.out_ready),
        .out_output(fabric_response.out_output),
        .out_data(fabric_response.out_data),
        .merge_sign_data(fabric_sign_data),
        .merge_sign_control('0),
        .merge_sign_counts(),
        .merge_table_request('0),
        .merge_table_word(),
        .merge_request(fabric_merge_request),
        .merge_response(fabric_merge_response),
        .token_sizes_request(fabric_size_request),
        .token_sizes_response(fabric_size_response),
        .token_sizes_out_origin(fabric_size_out_origin),
        .strip_rst_n(classifier_rst_n),
        .strip_request(ff_strip_request),
        .strip_response(ff_strip_response),
        .softmax_request,
        .softmax_response,
        .head_request,
        .head_response
    );

    // The retained controller accesses both metadata banks via the lease.
    // Its feed-forward path consumes row metadata through that same interface.
    tri_oracle_shared_metadata_store store (
        .clk, .rst_n,
        .ff_idle(1'b1), .ff_ce_n(2'b11), .ff_we_n(2'b11),
        .ff_address('0), .ff_write_data('0), .ff_read_data(),
        .acquire_valid(store_acquire_valid), .acquire_ready(store_acquire_ready),
        .release_valid(store_release_valid), .release_ready(store_release_ready),
        .context_owned(store_context_owned),
        .req_valid(store_req_valid), .req_ready(store_req_ready),
        .req_write(store_req_write), .req_word(store_req_word), .req_data(store_req_data),
        .rsp_valid(store_rsp_valid), .rsp_ready(store_rsp_ready),
        .rsp_error(store_rsp_error), .rsp_data(store_rsp_data)
    );
endmodule

`default_nettype wire
