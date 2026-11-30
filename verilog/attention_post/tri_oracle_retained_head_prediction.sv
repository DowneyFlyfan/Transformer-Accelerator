`timescale 1ns/1ps
// Predict all 32 head types from one retained frame. Each head has a 64 KiB
// cache region, with 64 bytes per token. Eight query heads share one key head.
module tri_oracle_retained_head_prediction (
    input logic clk, rst_n, cfg_valid,
    output logic cfg_ready,
    input logic [63:0] cfg_cache_base,
    input logic [10:0] cfg_tokens,
    input logic [31:0] cfg_tag,
    input logic [15:0] cfg_epoch,
    input logic [1023:0] cfg_alphas,
    output logic mask_valid, mask_error,
    input logic mask_ready,
    output logic [31:0] mask_streaming, mask_tag,
    output logic [15:0] mask_epoch,
    output logic req_valid,
    input logic req_ready,
    output logic [63:0] req_address,
    output logic [4:0] req_length,
    input logic rsp_valid, rsp_error, rsp_last,
    input logic [63:0] rsp_data,
    output logic rsp_ready,
    output logic [399:0] head_request,
    input logic [72:0] head_response,
    output tri_oracle_fabric_owner_types::request_t fabric_request,
    input tri_oracle_fabric_owner_types::response_t fabric_response
);
    typedef enum logic [1:0] {Idle, Issue, Collect, Hold} state_t;
    state_t state;
    logic [63:0] base;
    logic [10:0] tokens;
    logic [31:0] tag;
    logic [4:0] head;
    logic [1023:0] alphas;
    logic [64:0] last_key_byte;
    logic invalid_cfg, collector_ready, head_ready, result_ready;
    logic out_valid, out_error, out_streaming;
    logic [31:0] out_tag, collector_tag;
    logic [17:0] out_inner, out_outer;
    logic [31:0] mask_heads;

    assign last_key_byte={1'b0,cfg_cache_base} + 65'd2293760 + (65'(cfg_tokens)<<6) - 65'd1;
    assign invalid_cfg=cfg_cache_base[5:0]!=0 || cfg_tokens<=96 || cfg_tokens>1024 || last_key_byte[64];
    assign cfg_ready=state==Idle && collector_ready;
    assign mask_tag={collector_tag[31:5],tag[4:0]};
    tri_oracle_head_mask_commit collector (
        .clk,.rst_n,.cancel(1'b0),.cfg_valid(cfg_valid && state==Idle),.cfg_ready(collector_ready),
        .cfg_heads(invalid_cfg ? 32'd0:32'hffffffff),.cfg_tag({cfg_tag[31:5],5'b0}),.cfg_epoch,
        .result_valid(state==Collect && out_valid),.result_ready,
        .result_head(head),.result_tag(out_tag),.result_error(out_error),.result_streaming(out_streaming),
        .mask_valid,.mask_ready,.mask_heads,.mask_streaming,.mask_tag(collector_tag),.mask_epoch,.mask_error
    );

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state<=Idle; head<='0; tag<='0;
        end else case (state)
            Idle: if (cfg_valid && cfg_ready) begin
                head<='0; tag<=cfg_tag; base<=cfg_cache_base; tokens<=cfg_tokens; alphas<=cfg_alphas;
                state<=invalid_cfg ? Hold:Issue;
            end
            Issue: if (head_ready) state<=Collect;
            Collect: if (out_valid && result_ready) begin
                if (head==31 || out_error || out_tag!={tag[31:5],head}) state<=Hold;
                else begin head<=head+1'b1; state<=Issue; end
            end
            Hold: if (mask_valid && mask_ready) state<=Idle;
        endcase
    end

    logic tensor_cfg_valid,tensor_cfg_ready,tensor_out_valid,tensor_out_last,tensor_out_ready;
    logic tensor_done_valid,tensor_done_error,tensor_done_ready;
    logic [31:0] tensor_cfg_tag,tensor_out_tag,tensor_done_tag;
    logic [4:0] tensor_cfg_tokens;
    logic [16:0] tensor_cfg_dense_rows;
    logic [2559:0] tensor_cfg_channels,tensor_cfg_keep;
    logic [63:0] tensor_cfg_activation_base,tensor_cfg_weight_base;
    logic [3:0] tensor_out_token;
    logic [7:0] tensor_out_count;
    logic [5119:0] tensor_results;

    tri_oracle_attention_head_predictor415 #(.CORE_HEAD_PREDICTOR(1)) predictor (
        .clk,.rst_n,.cfg_valid(state==Issue),.cfg_ready(head_ready),.cfg_tag({tag[31:5],head}),
        .cfg_alpha(alphas[head*32+:32]),.cfg_tokens(13'(tokens)),.cfg_ratio_num(8'd8),.cfg_ratio_den(8'd1),
        .cfg_query_base(base+(64'(head)<<16)+64'd6144),
        .cfg_key_base(base+((64'd32+64'(head[4:3]))<<16)),.cfg_head_id(head),
        .out_valid,.out_ready(state==Collect && result_ready),.out_error,.out_tag,.out_inner,.out_outer,.out_streaming,
        .tensor_cfg_valid,.tensor_cfg_ready,.tensor_cfg_tag,.tensor_cfg_tokens,.tensor_cfg_dense_rows,
        .tensor_cfg_channels,.tensor_cfg_keep,.tensor_cfg_activation_base,.tensor_cfg_weight_base,
        .tensor_out_valid,.tensor_out_ready,.tensor_out_tag,.tensor_out_token,.tensor_out_count,.tensor_out_last,
        .tensor_out_data(tensor_results[3071:0]),.tensor_done_valid,.tensor_done_ready,.tensor_done_error,
        .tensor_done_tag,.head_request,.head_response
    );

    tri_oracle_external_tensor390 tensor (
        .clk,.rst_n,.cfg_valid(tensor_cfg_valid),.cfg_ready(tensor_cfg_ready),.cfg_paired(1'b0),
        .cfg_tag(tensor_cfg_tag),.cfg_tokens(tensor_cfg_tokens),.cfg_dense_rows(tensor_cfg_dense_rows),
        .cfg_feature_words(10'd8),.cfg_count(8'd96),.cfg_channels(tensor_cfg_channels),.cfg_keep(tensor_cfg_keep),
        .cfg_activation_base(tensor_cfg_activation_base),.cfg_weight_base(tensor_cfg_weight_base),
        .cfg_up_weight_base(64'd0),.cfg_activation_stride(32'd64),
        .out_valid(tensor_out_valid),.out_ready(tensor_out_ready),.out_tag(tensor_out_tag),.out_token(tensor_out_token),
        .out_count(tensor_out_count),.out_last(tensor_out_last),.out_channels(),.out_data(tensor_results),
        .done_valid(tensor_done_valid),.done_ready(tensor_done_ready),.done_tag(tensor_done_tag),.done_error(tensor_done_error),
        .req_valid,.req_ready,.req_address,.req_length,.rsp_valid,.rsp_ready,.rsp_last,.rsp_error,.rsp_data,
        .softmax_request('0),.backend_rst_n(fabric_request.rst_n),.load_valid(fabric_request.load_valid),
        .load_error(fabric_response.load_error),.load_core(fabric_request.load_core),.load_kind(fabric_request.load_kind),
        .load_addr(fabric_request.load_addr),.load_data(fabric_request.load_data),.load_row_enable(fabric_request.load_rows),
        .backend_cmd_valid(fabric_request.cmd_valid),.backend_cmd_ready(fabric_response.cmd_ready),
        .backend_clusters(fabric_request.cmd_clusters),.backend_cmd_weight(fabric_request.cmd_weight),
        .backend_cmd_mask(fabric_request.cmd_mask),.backend_cmd_activation(fabric_request.cmd_activation),
        .backend_cmd_output(fabric_request.cmd_output),.backend_cmd_accumulate(fabric_request.cmd_accumulate),
        .backend_cmd_reduce(fabric_request.cmd_reduce),.backend_core_select(fabric_request.core_select),
        .backend_activation_reloaded(fabric_request.activation_reloaded),.backend_out_valid(fabric_response.out_valid),
        .backend_out_ready(fabric_request.out_ready),.backend_out_output(fabric_response.out_output),
        .backend_out_data(fabric_response.out_data)
    );
endmodule
