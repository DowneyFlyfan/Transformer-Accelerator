`timescale 1ns/1ps
`default_nettype none

// A zero-based generation shares one caller-owned compute fabric between
// real tensor projection and causal attention. The caller owns distinct
// retained-cache, operand, spool and output allocations, and the position
// table that resolves each retained query to its original sequence position.
module tri_oracle_retained_frame_attention #(parameter bit PREDICT_HEADS=0) (
    input wire logic clk,rst_n,cancel,
    input wire logic cfg_valid,output wire logic cfg_ready,
    input wire logic [10:0] cfg_frame_tokens,
    input wire logic [31:0] cfg_tag,cfg_generation,input wire logic [4:0] cfg_layer,cfg_tokens,
    input wire logic [15:0] cfg_epoch,input wire logic [9:0] cfg_slot,
    input wire logic [63:0] cfg_activation_base,cfg_activation_bytes,cfg_weight_base,cfg_weight_bytes,cfg_cache_base,cfg_cache_bytes,
    input wire logic [239:0] cfg_shifts,input wire logic [95:0] cfg_shift_biases,input wire logic [359:0] cfg_head_units,
    input wire logic angle_valid,angle_last,output wire logic angle_ready,input wire logic [511:0] angle_cos,angle_sin,
    output wire logic operand_req_valid,input wire logic operand_req_ready,
    output wire logic [63:0] operand_req_address,output wire logic [4:0] operand_req_length,
    input wire logic operand_rsp_valid,operand_rsp_last,operand_rsp_error,input wire logic [63:0] operand_rsp_data,output wire logic operand_rsp_ready,

    output wire logic cache_write_valid,input wire logic cache_write_ready,
    output wire logic [63:0] cache_write_address,output wire logic [511:0] cache_write_data,output wire logic [4:0] cache_write_length,
    input wire logic cache_write_rsp_valid,cache_write_rsp_error,output wire logic cache_write_rsp_ready,
    output wire logic memory_read_valid,input wire logic memory_read_ready,
    output wire logic [63:0] memory_read_address,output wire logic [4:0] memory_read_length,
    input wire logic memory_rsp_valid,memory_rsp_last,memory_rsp_error,input wire logic [63:0] memory_rsp_data,output wire logic memory_rsp_ready,

    output wire logic batch_done_valid,batch_done_error,input wire logic batch_done_ready,
    output wire logic [31:0] batch_done_tag,batch_done_generation,
    output wire logic committed_valid,output wire logic [9:0] committed_first_slot,output wire logic [10:0] committed_tokens,
    output wire logic frame_ready,projection_owned,reset_required,
    input wire logic retire_request,output wire logic retire_request_ready,

    input wire logic row_valid,output wire logic row_ready,row_cfg_error,
    input wire logic [31:0] row_tag,row_generation,row_streaming,input wire logic [4:0] row_layer,
    input wire logic [15:0] row_epoch,row_query,input wire logic [10:0] row_query_position,
    input wire logic [223:0] row_score_shifts,input wire logic [35:0] row_value_exponents,
    input wire logic [63:0] row_spool_base,row_code_base,input wire logic [287:0] row_weight_units,row_output_units,
    output wire logic all_contexts_collected,row_done_valid,row_done_error,input wire logic row_done_ready,
    output wire logic [7:0] error_code,output wire logic [31:0] row_done_tag,
    output wire logic [15:0] row_done_query,row_done_epoch,output wire logic signed [9:0] row_done_unit,

    output wire logic size_req_valid,input wire logic size_req_ready,output wire logic [15:0] size_req_query,
    output wire logic [10:0] size_req_position,output wire logic [31:0] size_req_tag,size_req_generation,
    output wire logic [4:0] size_req_layer,output wire logic [15:0] size_req_epoch,output wire logic [9:0] size_req_slot,
    input wire logic size_rsp_valid,output wire logic size_rsp_ready,input wire logic size_rsp_error,
    input wire logic [31:0] size_rsp_tag,size_rsp_generation,input wire logic [4:0] size_rsp_layer,
    input wire logic [15:0] size_rsp_query,size_rsp_epoch,input wire logic [10:0] size_rsp_position,input wire logic [9:0] size_rsp_slot,size_rsp_size,

    output wire tri_oracle_fabric_owner_types::request_t fabric_request,
    input wire tri_oracle_fabric_owner_types::response_t fabric_response,
    output wire tri_oracle_wac_softmax_types::request_t softmax_request,
    input wire tri_oracle_wac_softmax_types::response_t softmax_response,
    output wire logic wr_req_valid,input wire logic wr_req_ready,output wire logic [63:0] wr_address,output wire logic [4:0] wr_length,
    output wire logic wr_data_valid,input wire logic wr_data_ready,output wire logic [63:0] wr_data,
    output wire logic wr_last,wr_rsp_ready,input wire logic wr_rsp_valid,wr_error,
    output wire logic rd_req_valid,input wire logic rd_req_ready,output wire logic [63:0] rd_address,output wire logic [4:0] rd_length,
    input wire logic rd_rsp_valid,output wire logic rd_rsp_ready,input wire logic [63:0] rd_data,input wire logic rd_last,rd_error,
    input wire logic [1023:0] cfg_head_alphas,
    output wire logic classifier_rst_n,output wire logic [399:0] head_request,input wire logic [72:0] head_response
);
    tri_oracle_fabric_owner_types::request_t attention_request,projection_request;
    tri_oracle_fabric_owner_types::response_t attention_response,projection_response;
    tri_oracle_wac_softmax_types::request_t attention_softmax_request;
    tri_oracle_wac_softmax_types::response_t attention_softmax_response;
    logic generation_allowed,broker_allowed,cache_cfg_ready,row_cfg_ready,cache_retire_valid,cache_retire_ready;
    logic cache_fault,cache_needs_reset,cache_busy,row_busy,row_needs_reset,owner_needs_reset,operand_burst_open;
    logic [4:0] saved_layer;
    logic [15:0] saved_epoch;
    logic [10:0] saved_frame_tokens;
    logic invalid_batch_extent,unknown_initial_limit;
    logic read_valid,read_ready,read_result_valid,read_result_ready,read_result_error;
    logic [31:0] read_tag,read_generation,read_result_tag,read_result_generation;
    logic [4:0] read_layer,read_result_layer;
    logic [15:0] read_epoch,read_result_epoch;
    logic [5:0] read_head,read_result_head;
    logic [9:0] read_slot,read_result_slot;
    logic signed [8:0] read_result_unit;
    logic [511:0] read_result_data;

    assign cfg_ready=generation_allowed && cache_cfg_ready;
    tri_oracle_fabric_owner_types::request_t row_or_projection_request;
    tri_oracle_fabric_owner_types::response_t row_or_projection_response;
    logic row_mask_ready,prediction_busy,prediction_fault;
    logic [31:0] active_row_mask;
    logic cache_req_valid,cache_rsp_ready;
    logic [63:0] cache_req_address;
    logic [4:0] cache_req_length;
    assign row_ready=broker_allowed && row_mask_ready && row_cfg_ready;
    assign reset_required=owner_needs_reset || cache_needs_reset || row_needs_reset || prediction_fault;
    assign frame_ready=committed_valid && !projection_owned && !reset_required;
    // Reject an out-of-frame batch through the cache's existing failed Done
    // protocol before the tensor engine or physical writer sees a descriptor.
    // Descriptor pins may change after the first batch has been accepted.
    always_comb begin
        unknown_initial_limit=0;
        // synthesis translate_off
        unknown_initial_limit=$isunknown(cfg_frame_tokens);
        // synthesis translate_on
        if(!cache_busy)
            invalid_batch_extent=unknown_initial_limit || cfg_slot!=0 || cfg_frame_tokens==0 ||
                cfg_frame_tokens>1024 || 11'(cfg_tokens)>cfg_frame_tokens;
        else
            invalid_batch_extent=12'(committed_tokens)+12'(cfg_tokens)>12'(saved_frame_tokens);
    end
    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            saved_layer<=0; saved_epoch<=0; saved_frame_tokens<=0; operand_burst_open<=0;
        end else begin
            if(cfg_ready && cfg_valid && !cache_busy) begin
                saved_layer<=cfg_layer; saved_epoch<=cfg_epoch; saved_frame_tokens<=cfg_frame_tokens;
            end
            if(operand_req_valid && operand_req_ready) operand_burst_open<=1;
            if(operand_rsp_valid && operand_rsp_ready && operand_rsp_last) operand_burst_open<=0;
        end
    end
    if(PREDICT_HEADS) begin : live_heads
        logic [63:0] saved_base,pred_address;
        logic [1023:0] frame_alphas;
        logic [399:0] classifier_request;
        logic start_ready,mask_valid,mask_error,pred_req_valid,pred_rsp_ready;
        logic [4:0] pred_length;
        logic [31:0] mask_tag;
        logic [15:0] mask_epoch;
        tri_oracle_fabric_owner_types::request_t pred_request;
        tri_oracle_fabric_owner_types::response_t pred_response;
        // Classification holds the fabric across gaps between accepted reads.
        // Cache faults retain the existing reset protocol.
        wire start=broker_allowed && !mask_valid && !prediction_busy;
        always_ff @(posedge clk or negedge rst_n) begin
            if(!rst_n) prediction_busy<=0;
            else if(start && start_ready) prediction_busy<=1;
            else if(mask_valid) prediction_busy<=0;
        end
        always_ff @(posedge clk) if(cfg_valid && cfg_ready && !cache_busy) begin
            saved_base<=cfg_cache_base;
            frame_alphas<=cfg_head_alphas;
        end
        assign prediction_fault=mask_valid && (mask_error || mask_tag!=batch_done_tag || mask_epoch!=saved_epoch);
        assign row_mask_ready=mask_valid && !prediction_busy && !prediction_fault;
        tri_oracle_retained_head_prediction head_stage (
            .clk,.rst_n,.cfg_valid(start),.cfg_ready(start_ready),.cfg_cache_base(saved_base),
            .cfg_tokens(committed_tokens),.cfg_tag(batch_done_tag),.cfg_epoch(saved_epoch),.cfg_alphas(frame_alphas),
            .mask_valid,.mask_ready(cache_retire_valid && cache_retire_ready),.mask_error,
            .mask_streaming(active_row_mask),.mask_tag,.mask_epoch,
            .req_valid(pred_req_valid),.req_ready(prediction_busy && memory_read_ready),
            .req_address(pred_address),.req_length(pred_length),
            .rsp_valid(prediction_busy && memory_rsp_valid),.rsp_ready(pred_rsp_ready),.rsp_last(memory_rsp_last),
            .rsp_error(memory_rsp_error),.rsp_data(memory_rsp_data),
            .head_request(classifier_request),.head_response(prediction_busy ? head_response : 73'd0),
            .fabric_request(pred_request),.fabric_response(pred_response)
        );
        tri_oracle_fabric_owner_mux prediction_mux (
            .rst_n,.projection_owned(prediction_busy),.projection_request(pred_request),
            .attention_request(row_or_projection_request),.fabric_request,.fabric_response,
            .projection_response(pred_response),.attention_response(row_or_projection_response)
        );
        assign classifier_rst_n=prediction_busy ? rst_n : fabric_request.rst_n;
        assign head_request=prediction_busy ? classifier_request : 400'd0;
        assign memory_read_valid=prediction_busy ? pred_req_valid : cache_req_valid;
        assign memory_read_address=prediction_busy ? pred_address : cache_req_address;
        assign memory_read_length=prediction_busy ? pred_length : cache_req_length;
        assign memory_rsp_ready=prediction_busy ? pred_rsp_ready : cache_rsp_ready;
    end else begin : supplied_heads
        assign prediction_busy=0;
        assign prediction_fault=0;
        assign row_mask_ready=1;
        assign active_row_mask=row_streaming;
        assign fabric_request=row_or_projection_request;
        assign row_or_projection_response=fabric_response;
        assign classifier_rst_n=fabric_request.rst_n;
        assign head_request='0;
        assign memory_read_valid=cache_req_valid;
        assign memory_read_address=cache_req_address;
        assign memory_read_length=cache_req_length;
        assign memory_rsp_ready=cache_rsp_ready;
    end
    tri_oracle_qkv_tensor_cache_path #(.FRAME_APPEND(1)) projection (
        .cfg_valid(cfg_valid && generation_allowed),.cfg_ready(cache_cfg_ready),.cfg_tokens(invalid_batch_extent ? 5'd0 : cfg_tokens),
        .fabric_request(projection_request),.fabric_response(projection_response),.done_valid(batch_done_valid),
        .done_ready(batch_done_ready),.done_tag(batch_done_tag),.done_error(batch_done_error),.done_generation(batch_done_generation),
        .memory_read_valid(cache_req_valid),.memory_read_ready(!prediction_busy && memory_read_ready),
        .memory_read_address(cache_req_address),.memory_read_length(cache_req_length),
        .memory_rsp_valid(!prediction_busy && memory_rsp_valid),.memory_rsp_ready(cache_rsp_ready),
        .retire_valid(cache_retire_valid),.retire_ready(cache_retire_ready),.fault(cache_fault),.reset_required(cache_needs_reset),.busy(cache_busy),.*
    );
    tri_oracle_qkv_attention_fabric #(.FRAME_APPEND(1)) owner (
        .clk,.rst_n,.cancel,.hard_fault(cache_fault || cache_needs_reset || row_needs_reset || prediction_fault),
        .generation_started(cfg_valid && cfg_ready),.cache_committed(committed_valid),.cache_idle(!cache_busy),
        .cfg_frame_tokens,.committed_frame_tokens(committed_tokens),
        // A successful cache commit waits for both the producer terminal and
        // the writer's last acknowledgment. Track accepted operand bursts even
        // through gaps when neither end of the physical return bus is valid.
        .projection_idle(!cache_busy || committed_valid),
        .projection_reads_drained(!operand_burst_open && !operand_req_valid && !operand_rsp_valid),
        .broker_started(row_valid && row_ready && !row_cfg_error),.broker_busy(row_busy || prediction_busy),
        .broker_completed(row_done_valid && row_done_ready && !row_done_error),.retire_request,.cache_retire_ready,
        .generation_allowed,.broker_allowed,.retire_request_ready,.cache_retire_valid,.projection_owned,.reset_required(owner_needs_reset),
        .attention_request,.projection_request,.fabric_request(row_or_projection_request),
        .fabric_response(row_or_projection_response),.attention_response,.projection_response,
        .attention_softmax_request,.attention_softmax_response,.fabric_softmax_request(softmax_request),.fabric_softmax_response(softmax_response)
    );
    tri_oracle_frame_attention_row row (
        .cfg_valid(row_valid && broker_allowed && row_mask_ready),.cfg_ready(row_cfg_ready),.cfg_error(row_cfg_error),.frame_complete(frame_ready),
        .frame_tag(batch_done_tag),.frame_generation(batch_done_generation),.frame_layer(saved_layer),.frame_epoch(saved_epoch),
        .frame_first_slot(committed_first_slot),.frame_tokens(committed_tokens),
        .cfg_tag(row_tag),.cfg_generation(row_generation),.cfg_layer(row_layer),.cfg_epoch(row_epoch),
        .cfg_query(row_query),.cfg_query_position(row_query_position),.cfg_streaming(active_row_mask),
        .cfg_score_shifts(row_score_shifts),.cfg_value_exponents(row_value_exponents),
        .cfg_spool_base(row_spool_base),.cfg_code_base(row_code_base),.cfg_weight_units(row_weight_units),.cfg_output_units(row_output_units),
        .done_valid(row_done_valid),.done_error(row_done_error),.done_ready(row_done_ready),.done_tag(row_done_tag),.done_epoch(row_done_epoch),
        .done_query(row_done_query),.done_unit(row_done_unit),.reset_required(row_needs_reset),.busy(row_busy),
        .fabric_request(attention_request),.fabric_response(attention_response),.softmax_request(attention_softmax_request),
        .softmax_response(attention_softmax_response),.*
    );
endmodule
`default_nettype wire
