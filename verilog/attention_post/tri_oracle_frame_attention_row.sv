`timescale 1ns/1ps
`default_nettype none

// Consume one causal row from a completely retained, zero-based frame. The
// projection owner supplies its committed identity; the row command supplies
// the expected identity so a stale command cannot silently select a new frame.
// One physical attention fabric and both memory allocations belong to the caller.
module tri_oracle_frame_attention_row (
    input wire logic clk,rst_n,cancel,
    input wire logic frame_complete,
    input wire logic [31:0] frame_tag,frame_generation,
    input wire logic [4:0] frame_layer,
    input wire logic [15:0] frame_epoch,
    input wire logic [9:0] frame_first_slot,
    input wire logic [10:0] frame_tokens,
    input wire logic cfg_valid,output wire logic cfg_ready,cfg_error,
    input wire logic [31:0] cfg_tag,cfg_generation,cfg_streaming,
    input wire logic [4:0] cfg_layer,
    input wire logic [15:0] cfg_epoch,cfg_query,
    input wire logic [10:0] cfg_query_position,
    input wire logic [223:0] cfg_score_shifts,
    input wire logic [35:0] cfg_value_exponents,
    input wire logic [63:0] cfg_spool_base,cfg_code_base,
    input wire logic [287:0] cfg_weight_units,cfg_output_units,
    output wire logic all_contexts_collected,done_valid,done_error,reset_required,busy,
    input wire logic done_ready,
    output wire logic [7:0] error_code,
    output wire logic [31:0] done_tag,
    output wire logic [15:0] done_query,done_epoch,
    output wire logic signed [9:0] done_unit,

    output wire logic read_valid,input wire logic read_ready,
    output wire logic [31:0] read_tag,read_generation,output wire logic [4:0] read_layer,
    output wire logic [15:0] read_epoch,output wire logic [5:0] read_head,output wire logic [9:0] read_slot,
    input wire logic read_result_valid,output wire logic read_result_ready,
    input wire logic read_result_error,input wire logic [31:0] read_result_tag,read_result_generation,
    input wire logic [4:0] read_result_layer,input wire logic [15:0] read_result_epoch,
    input wire logic [5:0] read_result_head,input wire logic [9:0] read_result_slot,
    input wire logic signed [8:0] read_result_unit,input wire logic [511:0] read_result_data,

    // Sizes depend on the original-position prefix of the admitted query.
    // The caller resolves cfg_query_position with the retained-position table.
    output wire logic size_req_valid,input wire logic size_req_ready,
    output wire logic [15:0] size_req_query,output wire logic [10:0] size_req_position,
    output wire logic [31:0] size_req_tag,size_req_generation,output wire logic [4:0] size_req_layer,
    output wire logic [15:0] size_req_epoch,output wire logic [9:0] size_req_slot,
    input wire logic size_rsp_valid,output wire logic size_rsp_ready,input wire logic size_rsp_error,
    input wire logic [31:0] size_rsp_tag,size_rsp_generation,input wire logic [4:0] size_rsp_layer,
    input wire logic [15:0] size_rsp_query,input wire logic [10:0] size_rsp_position,
    input wire logic [15:0] size_rsp_epoch,input wire logic [9:0] size_rsp_slot,size_rsp_size,

    output wire tri_oracle_fabric_owner_types::request_t fabric_request,
    input wire tri_oracle_fabric_owner_types::response_t fabric_response,
    output wire tri_oracle_wac_softmax_types::request_t softmax_request,
    input wire tri_oracle_wac_softmax_types::response_t softmax_response,
    output wire logic wr_req_valid,input wire logic wr_req_ready,
    output wire logic [63:0] wr_address,output wire logic [4:0] wr_length,
    output wire logic wr_data_valid,input wire logic wr_data_ready,
    output wire logic [63:0] wr_data,output wire logic wr_last,wr_rsp_ready,input wire logic wr_rsp_valid,wr_error,
    output wire logic rd_req_valid,input wire logic rd_req_ready,
    output wire logic [63:0] rd_address,output wire logic [4:0] rd_length,
    input wire logic rd_rsp_valid,output wire logic rd_rsp_ready,
    input wire logic [63:0] rd_data,input wire logic rd_last,rd_error
);
    logic tensor_req_valid,tensor_req_ready,tensor_rsp_valid,tensor_rsp_ready,tensor_rsp_error;
    logic [1:0] tensor_req_kind,tensor_rsp_kind;
    logic [4:0] tensor_req_head,tensor_rsp_head;
    logic [9:0] tensor_req_key,tensor_rsp_key,tensor_rsp_size;
    logic [15:0] tensor_req_query,tensor_rsp_query,tensor_req_epoch,tensor_rsp_epoch;
    logic [31:0] tensor_req_tag,tensor_rsp_tag;
    logic signed [8:0] tensor_rsp_value_exponent;
    logic [511:0] tensor_rsp_data;
    logic [31:0] saved_tag,saved_generation;
    logic [4:0] saved_layer;
    logic [15:0] saved_epoch,saved_query;
    logic [10:0] saved_position;
    logic size_identity_error,frame_still_bound;
    logic binding_unknown,binding_ok,reader_busy,broker_busy;
    logic [10:0] visible;
    always_comb begin
        binding_unknown=0;
        // synthesis translate_off
        binding_unknown=$isunknown({frame_complete,frame_tag,frame_generation,frame_layer,frame_epoch,
            frame_tokens,frame_first_slot,cfg_tag,cfg_generation,cfg_layer,cfg_epoch,cfg_query,cfg_query_position});
        // synthesis translate_on
        binding_ok=!binding_unknown && frame_complete && frame_first_slot==0 &&
            frame_tokens!=0 && frame_tokens<=1024 && cfg_query<16'(frame_tokens) &&
            16'(cfg_query_position)>=cfg_query &&
            {cfg_tag,cfg_generation,cfg_layer,cfg_epoch}=={frame_tag,frame_generation,frame_layer,frame_epoch};
        // The broker returns its standard invalid-descriptor completion for a
        // row with zero visible keys. No reader or arithmetic job is issued.
        visible=binding_ok ? 11'(cfg_query)+11'd1 : 11'd0;
    end
    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            saved_tag<=0; saved_generation<=0; saved_layer<=0; saved_epoch<=0; saved_query<=0; saved_position<=0;
        end else if(cfg_valid && cfg_ready && binding_ok) begin
            saved_tag<=frame_tag; saved_generation<=frame_generation; saved_layer<=frame_layer; saved_epoch<=frame_epoch;
            saved_query<=cfg_query; saved_position<=cfg_query_position;
        end
    end
    assign frame_still_bound=frame_complete===1'b1 &&
        {frame_tag,frame_generation,frame_layer,frame_epoch}==={saved_tag,saved_generation,saved_layer,saved_epoch};
    assign size_req_query=saved_query;
    assign size_req_position=saved_position;
    assign size_identity_error=size_rsp_error || {size_rsp_query,size_rsp_position}!=={saved_query,saved_position};
    assign busy=broker_busy || reader_busy;
    tri_oracle_broker_qkv_reader reader (
        .clk,.rst_n,.cancel,.busy(reader_busy),.binding_valid(frame_still_bound),.binding_tag(saved_tag),
        .binding_generation(saved_generation),.binding_layer(saved_layer),.binding_epoch(saved_epoch),.size_rsp_error(size_identity_error),.*
    );
    assign fabric_request.rst_n=rst_n;
    tri_oracle_broker_context_spool broker (
        .clk(clk), .rst_n(rst_n), .cancel(cancel),
        .cfg_valid(cfg_valid), .cfg_ready(cfg_ready), .cfg_error(cfg_error),
        .cfg_streaming(cfg_streaming), .cfg_score_shifts(cfg_score_shifts),
        .cfg_value_exponents(cfg_value_exponents), .cfg_query(cfg_query),
        .cfg_epoch(cfg_epoch), .cfg_tag(cfg_tag),
        .cfg_spool_base(cfg_spool_base), .cfg_code_base(cfg_code_base),
        .cfg_weight_units(cfg_weight_units), .cfg_output_units(cfg_output_units),
        .cfg_heads(32'hffffffff),.cfg_total_keys(frame_tokens),.cfg_visible_keys(visible),.busy(broker_busy),
        .tensor_req_valid(tensor_req_valid), .tensor_req_ready(tensor_req_ready),
        .tensor_req_kind(tensor_req_kind), .tensor_req_head(tensor_req_head),
        .tensor_req_key(tensor_req_key), .tensor_req_query(tensor_req_query),
        .tensor_req_epoch(tensor_req_epoch), .tensor_req_tag(tensor_req_tag),
        .tensor_rsp_valid(tensor_rsp_valid), .tensor_rsp_ready(tensor_rsp_ready),
        .tensor_rsp_error(tensor_rsp_error), .tensor_rsp_kind(tensor_rsp_kind),
        .tensor_rsp_head(tensor_rsp_head), .tensor_rsp_key(tensor_rsp_key),
        .tensor_rsp_size(tensor_rsp_size), .tensor_rsp_query(tensor_rsp_query),
        .tensor_rsp_epoch(tensor_rsp_epoch), .tensor_rsp_tag(tensor_rsp_tag),
        .tensor_rsp_value_exponent(tensor_rsp_value_exponent), .tensor_rsp_data(tensor_rsp_data),
        .all_contexts_collected(all_contexts_collected), .done_valid(done_valid),
        .done_ready(done_ready), .done_error(done_error), .reset_required(reset_required),
        .error_code(error_code), .done_tag(done_tag), .done_query(done_query),
        .done_epoch(done_epoch), .done_unit(done_unit),
        .wr_req_valid(wr_req_valid), .wr_req_ready(wr_req_ready), .wr_address(wr_address),
        .wr_length(wr_length), .wr_data_valid(wr_data_valid), .wr_data_ready(wr_data_ready),
        .wr_data(wr_data), .wr_last(wr_last), .wr_rsp_ready(wr_rsp_ready),
        .wr_rsp_valid(wr_rsp_valid), .wr_error(wr_error),
        .rd_req_valid(rd_req_valid), .rd_req_ready(rd_req_ready), .rd_address(rd_address),
        .rd_length(rd_length), .rd_rsp_valid(rd_rsp_valid), .rd_rsp_ready(rd_rsp_ready),
        .rd_data(rd_data), .rd_last(rd_last), .rd_error(rd_error),
        .softmax_request(softmax_request), .softmax_response(softmax_response),
        .fabric_load_valid(fabric_request.load_valid),.fabric_load_error(fabric_response.load_error),
        .fabric_load_core(fabric_request.load_core),.fabric_load_kind(fabric_request.load_kind),
        .fabric_load_addr(fabric_request.load_addr),.fabric_load_data(fabric_request.load_data),
        .fabric_load_rows(fabric_request.load_rows),.fabric_activation_reloaded(fabric_request.activation_reloaded),
        .fabric_cmd_valid(fabric_request.cmd_valid),.fabric_cmd_ready(fabric_response.cmd_ready),
        .fabric_cmd_clusters(fabric_request.cmd_clusters),.fabric_cmd_weight(fabric_request.cmd_weight),
        .fabric_cmd_mask(fabric_request.cmd_mask),.fabric_cmd_activation(fabric_request.cmd_activation),
        .fabric_cmd_output(fabric_request.cmd_output),.fabric_cmd_accumulate(fabric_request.cmd_accumulate),
        .fabric_cmd_reduce(fabric_request.cmd_reduce),.fabric_core_select(fabric_request.core_select),
        .fabric_out_valid(fabric_response.out_valid),.fabric_out_ready(fabric_request.out_ready),
        .fabric_out_slot(fabric_response.out_output),.fabric_out_data(fabric_response.out_data)
    );
endmodule
`default_nettype wire
