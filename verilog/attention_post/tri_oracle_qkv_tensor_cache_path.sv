`timescale 1ns/1ps
`default_nettype none
// Project one admitted batch using the shared fabric, then expose only cache
// entries acknowledged by the external memory. The tensor engine takes real
// operand memory responses and returns 128 selected output lanes per head pair.
module tri_oracle_qkv_tensor_cache_path #(parameter bit FRAME_APPEND=0) (
  input wire logic clk,rst_n,cancel,
  input wire logic cfg_valid,output wire logic cfg_ready,
  input wire logic [31:0] cfg_tag,cfg_generation,
  input wire logic [4:0] cfg_layer,cfg_tokens,
  input wire logic [15:0] cfg_epoch,
  input wire logic [9:0] cfg_slot,
  input wire logic [63:0] cfg_activation_base,cfg_activation_bytes,
  input wire logic [63:0] cfg_weight_base,cfg_weight_bytes,cfg_cache_base,cfg_cache_bytes,
  input wire logic [239:0] cfg_shifts,input wire logic [95:0] cfg_shift_biases,
  input wire logic [359:0] cfg_head_units,
  input wire logic angle_valid,angle_last,output wire logic angle_ready,
  input wire logic [511:0] angle_cos,angle_sin,
  output wire logic operand_req_valid,input wire logic operand_req_ready,
  output wire logic [63:0] operand_req_address,output wire logic [4:0] operand_req_length,
  input wire logic operand_rsp_valid,operand_rsp_last,operand_rsp_error,
  input wire logic [63:0] operand_rsp_data,output wire logic operand_rsp_ready,
  output wire tri_oracle_fabric_owner_types::request_t fabric_request,
  input wire tri_oracle_fabric_owner_types::response_t fabric_response,
  output wire logic cache_write_valid,input wire logic cache_write_ready,
  output wire logic [63:0] cache_write_address,output wire logic [511:0] cache_write_data,
  output wire logic [4:0] cache_write_length,
  input wire logic cache_write_rsp_valid,cache_write_rsp_error,output wire logic cache_write_rsp_ready,
  output wire logic done_valid,done_error,input wire logic done_ready,
  output wire logic [31:0] done_tag,done_generation,
  output wire logic committed_valid,output wire logic [9:0] committed_first_slot,
  output wire logic [(FRAME_APPEND ? 11 : 5)-1:0] committed_tokens,
  input wire logic retire_valid,output wire logic retire_ready,
  input wire logic read_valid,output wire logic read_ready,
  input wire logic [31:0] read_tag,read_generation,input wire logic [4:0] read_layer,
  input wire logic [15:0] read_epoch,input wire logic [5:0] read_head,input wire logic [9:0] read_slot,
  output wire logic read_result_valid,input wire logic read_result_ready,
  output wire logic read_result_error,output wire logic [31:0] read_result_tag,read_result_generation,
  output wire logic [4:0] read_result_layer,output wire logic [15:0] read_result_epoch,
  output wire logic [5:0] read_result_head,output wire logic [9:0] read_result_slot,
  output wire logic signed [8:0] read_result_unit,output wire logic [511:0] read_result_data,
  output wire logic memory_read_valid,input wire logic memory_read_ready,
  output wire logic [63:0] memory_read_address,output wire logic [4:0] memory_read_length,
  input wire logic memory_rsp_valid,memory_rsp_last,memory_rsp_error,
  input wire logic [63:0] memory_rsp_data,output wire logic memory_rsp_ready,
  output wire logic fault,reset_required,busy
);
  wire logic tensor_cfg_valid; wire logic tensor_cfg_ready;
  wire logic [31:0] tensor_cfg_tag; wire logic [4:0] tensor_cfg_tokens;
  wire logic [7:0] tensor_cfg_count;
  wire logic [2559:0] tensor_cfg_channels,tensor_cfg_keep;
  wire logic [63:0] tensor_cfg_activation_base,tensor_cfg_weight_base;
  wire logic tensor_out_valid,tensor_out_last; wire logic tensor_out_ready;
  wire logic [31:0] tensor_out_tag; wire logic [3:0] tensor_out_token;
  wire logic [7:0] tensor_out_count; wire logic [2559:0] tensor_out_channels;
  wire logic [4095:0] tensor_out_data;
  wire logic tensor_done_valid,tensor_done_error; wire logic tensor_done_ready;
  wire logic [31:0] tensor_done_tag;
  wire logic [5119:0] real_tensor_data;
  assign tensor_out_data = real_tensor_data[4095:0];

  tri_oracle_attention_post_qkv_path_v1 #(.FRAME_APPEND(FRAME_APPEND)) projection_cache (
    .clk,.rst_n,.cancel,.cfg_valid,.cfg_ready,.cfg_tag,.cfg_generation,.cfg_layer,.cfg_tokens,
    .cfg_epoch,.cfg_slot,.cfg_activation_base,.cfg_activation_bytes,.cfg_weight_base,
    .cfg_weight_bytes,.cfg_cache_base,.cfg_cache_bytes,.cfg_shifts,.cfg_shift_biases,
    .cfg_head_units,.angle_valid,.angle_last,.angle_ready,.angle_cos,.angle_sin,.tensor_cfg_valid,
    .tensor_cfg_ready,.tensor_cfg_tag,.tensor_cfg_tokens,.tensor_cfg_count,.tensor_cfg_channels,
    .tensor_cfg_keep,.tensor_cfg_activation_base,.tensor_cfg_weight_base,.tensor_out_valid,
    .tensor_out_last,.tensor_out_ready,.tensor_out_tag,.tensor_out_token,.tensor_out_count,
    .tensor_out_channels,.tensor_out_data,.tensor_done_valid,.tensor_done_error,
    .tensor_done_ready,.tensor_done_tag,.cache_write_valid,.cache_write_ready,
    .cache_write_address,.cache_write_data,.cache_write_length,.cache_write_rsp_valid,
    .cache_write_rsp_error,.cache_write_rsp_ready,.done_valid,.done_error,.done_ready,.done_tag,
    .done_generation,.committed_valid,.committed_first_slot,.committed_tokens,.retire_valid,
    .retire_ready,.read_valid,.read_ready,.read_tag,.read_generation,.read_layer,.read_epoch,
    .read_head,.read_slot,.read_result_valid,.read_result_ready,.read_result_error,
    .read_result_tag,.read_result_generation,.read_result_layer,.read_result_epoch,
    .read_result_head,.read_result_slot,.read_result_unit,.read_result_data,.memory_read_valid,
    .memory_read_ready,.memory_read_address,.memory_read_length,.memory_rsp_valid,
    .memory_rsp_last,.memory_rsp_error,.memory_rsp_data,.memory_rsp_ready,.fault,.reset_required,
    .busy
  );

  tri_oracle_external_tensor390 tensor (
        .clk,.rst_n,.cfg_valid(tensor_cfg_valid),.cfg_ready(tensor_cfg_ready),.cfg_paired(1'b0),
        .cfg_tag(tensor_cfg_tag),.cfg_tokens(tensor_cfg_tokens),.cfg_feature_words(10'd256),
        .cfg_dense_rows(17'd2560),.cfg_count(tensor_cfg_count),.cfg_channels(tensor_cfg_channels),.cfg_keep(tensor_cfg_keep),
        .cfg_activation_base(tensor_cfg_activation_base),.cfg_weight_base(tensor_cfg_weight_base),
        .cfg_up_weight_base(64'd0),.cfg_activation_stride(32'd2048),
        .out_valid(tensor_out_valid),.out_ready(tensor_out_ready),.out_tag(tensor_out_tag),
        .out_token(tensor_out_token),.out_last(tensor_out_last),.out_count(tensor_out_count),
        .out_channels(tensor_out_channels),.out_data(real_tensor_data),
        .done_valid(tensor_done_valid),.done_ready(tensor_done_ready),.done_error(tensor_done_error),.done_tag(tensor_done_tag),
        .req_valid(operand_req_valid),.req_ready(operand_req_ready),.req_address(operand_req_address),.req_length(operand_req_length),
        .rsp_valid(operand_rsp_valid),.rsp_ready(operand_rsp_ready),.rsp_last(operand_rsp_last),.rsp_error(operand_rsp_error),.rsp_data(operand_rsp_data),
        .softmax_request('0),.backend_rst_n(fabric_request.rst_n),
        .load_valid(fabric_request.load_valid),.load_error(fabric_response.load_error),.load_core(fabric_request.load_core),
        .load_kind(fabric_request.load_kind),.load_addr(fabric_request.load_addr),.load_data(fabric_request.load_data),
        .load_row_enable(fabric_request.load_rows),.backend_cmd_valid(fabric_request.cmd_valid),.backend_cmd_ready(fabric_response.cmd_ready),
        .backend_clusters(fabric_request.cmd_clusters),.backend_cmd_weight(fabric_request.cmd_weight),.backend_cmd_mask(fabric_request.cmd_mask),
        .backend_cmd_activation(fabric_request.cmd_activation),.backend_cmd_output(fabric_request.cmd_output),
        .backend_cmd_accumulate(fabric_request.cmd_accumulate),.backend_cmd_reduce(fabric_request.cmd_reduce),
        .backend_core_select(fabric_request.core_select),.backend_activation_reloaded(fabric_request.activation_reloaded),
        .backend_out_valid(fabric_response.out_valid),.backend_out_ready(fabric_request.out_ready),
        .backend_out_output(fabric_response.out_output),.backend_out_data(fabric_response.out_data)
    );

endmodule
`default_nettype wire
