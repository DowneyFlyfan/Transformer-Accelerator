`timescale 1ns/1ps
`default_nettype none

// Apply the trained output projection and residual to one retained image row.
// row_query indexes the compact prompt; row_query_position is its original
// prompt position supplied by the retained-position map. Lease the frame cache,
// model weights and row allocations until the public terminal handshake. This is a
// row endpoint; retiring the source frame does not publish a target frame.
module tri_oracle_retained_frame_output #(parameter bit PREDICT_HEADS=1, SUPPORT_TEXT=0) (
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
    output wire logic classifier_rst_n,output wire logic [399:0] head_request,input wire logic [72:0] head_response,

    // Source identity, image rank, root and output units come from the
    // admitted row. The descriptor provides the allocation and target identity.
    input wire tri_oracle_attention_raw_row_types_v1::job_t row_post_job,
    input wire logic [63:0] row_o_weight_base,row_o_weight_bytes,
    output logic post_owned,
    output wire logic [9:0] post_done_rank,post_done_root,
    output wire logic [63:0] post_raw_address,post_metadata_address,
    output wire logic signed [7:0] post_unit,
    output wire logic [63:0] post_epsilon,
    output wire logic [8:0] post_raw_acks,
    output wire logic post_metadata_ack
);
    typedef enum logic [2:0] {Idle, Attend, Publish, Reject, Poison} state_t;
    state_t state;
    tri_oracle_attention_raw_row_types_v1::job_t post_job;
    tri_oracle_fabric_owner_types::request_t frame_fabric,post_fabric;
    tri_oracle_fabric_owner_types::response_t frame_response,post_response;
    tri_oracle_wac_softmax_types::request_t frame_softmax;
    tri_oracle_wac_softmax_types::response_t frame_softmax_response;
    typedef struct packed {
        logic rd_req_valid,rd_rsp_ready,wr_req_valid,wr_data_valid,wr_last,wr_rsp_ready;
        logic [4:0] rd_length,wr_length;
        logic [63:0] rd_address,wr_address,wr_data;
    } memory_request_t;
    memory_request_t frame_mem,post_mem,physical_mem;
    logic frame_cfg_ready,frame_row_ready,frame_row_bad,frame_retire_ready,frame_reset;
    logic frame_done_valid,frame_done_ready,frame_done_error,frame_classifier_rst_n;
    logic [31:0] frame_done_tag,post_done_tag,reject_tag;
    logic [15:0] frame_done_query,frame_done_epoch,post_done_query,post_done_epoch,reject_query,reject_epoch;
    logic signed [9:0] frame_done_unit,attention_unit;
    logic [399:0] frame_heads;
    logic [7:0] frame_error_code;
    logic [9:0] child_rank,child_root;
    logic [63:0] child_raw_address,child_metadata_address,child_epsilon;
    logic signed [7:0] child_unit;
    logic [8:0] child_raw_acks;
    logic child_metadata_ack;
    logic post_cfg_ready,spool_ready,post_done_valid,post_done_error,post_reset;
    logic bad_image_row,bad_allocations,descriptor_unknown,frame_quiet,spool_offer;
    logic cancel_seen,frame_result_bad,may_admit,admit,may_retire,completed_row;
    logic [63:0] leased_cache_base,leased_cache_bytes,leased_weight_base,leased_weight_bytes;
    logic [32:0] requested_tag;
    logic text_row,mixed_buffers;
    logic [10:0] image_end;

    // On the first batch of a generation the cache has no visible members.
    // Appends must use the same cache and model-weight allocations. Activation
    // batches can be discontiguous; their last read drains before frame_ready.
    always_ff @(posedge clk) begin
        if(cfg_valid && cfg_ready && !committed_valid) begin
            leased_cache_base<=cfg_cache_base; leased_cache_bytes<=cfg_cache_bytes;
            leased_weight_base<=cfg_weight_base; leased_weight_bytes<=cfg_weight_bytes;
        end
    end

    assign image_end=11'(row_post_job.image_start)+11'(row_post_job.row_count);
    assign text_row=SUPPORT_TEXT && (row_query<16'(row_post_job.image_start) || row_query>=16'(image_end));
    assign mixed_buffers=SUPPORT_TEXT && committed_tokens>11'(row_post_job.row_count);
    always_comb begin
        post_job=row_post_job;
        post_job.frame_tokens=committed_tokens;
        if(!mixed_buffers) begin
            post_job.text_source_base=0; post_job.text_source_bytes=0;
            post_job.text_target_base=0; post_job.text_target_bytes=0;
        end
        if(!text_row) post_job.text_source_unit=0;
        post_job.source_tag=row_tag;
        post_job.layer=row_layer;
        post_job.source_epoch=row_epoch;
        post_job.raw_rank=text_row ? 10'(row_query) : 10'(row_query)-row_post_job.image_start;
        post_job.original_root=text_row ? 10'(row_query_position) : 10'(row_query_position)-row_post_job.image_start;
        post_job.O_units=row_output_units;
        descriptor_unknown=0;
        // synthesis translate_off
        descriptor_unknown=$isunknown({post_job,row_query,row_query_position,row_o_weight_base,row_o_weight_bytes});
        // synthesis translate_on
        bad_image_row=descriptor_unknown || post_job.layer>=22 || post_job.row_count==0 || post_job.row_count>576 ||
            image_end>committed_tokens || committed_tokens>11'd1024 ||
            row_query>=16'(committed_tokens) || row_query_position>=11'd1024;
        if(text_row) begin
            if(17'(row_query_position)!=(row_query<16'(post_job.image_start) ? 17'(row_query) :
                    17'(row_query)-17'(post_job.row_count)+17'd576)) bad_image_row=1;
            for(int g=0;g<32;g++) begin
                integer shift;
                shift=int'($signed(post_job.O_units[9*g+:9]))-int'(post_job.text_source_unit)-6;
                if(shift<0 || shift>31) bad_image_row=1;
            end
        end else if(row_query<16'(post_job.image_start) || row_query>=16'(image_end) ||
                    row_query_position<11'(post_job.image_start) ||
                    row_query_position>=11'(post_job.image_start)+11'd576) bad_image_row=1;
    end

    // The scalar and cache ports may reach the same physical memory. Check
    // writable ranges against every still-live source before the first write.
    localparam int Spool=0, Codes=1, OCodes=2, TargetRaw=3, TargetMeta=4,
                   TextTarget=5, SourceRaw=6, SourceMeta=7, Weights=8, FrameCache=9, FrameWeights=10,
                   TextSource=11, RangeCount=12;
    logic [63:0] base[RangeCount],size_bytes[RangeCount];
    logic [64:0] end_address[RangeCount],required_raw_bytes,required_metadata_bytes;
    always_comb begin
        base[Spool]=row_spool_base;                 size_bytes[Spool]=8448;
        base[Codes]=row_code_base;                  size_bytes[Codes]=2048;
        base[OCodes]=post_job.O_base;               size_bytes[OCodes]=post_job.O_bytes;
        base[TargetRaw]=post_job.target_raw_base;   size_bytes[TargetRaw]=post_job.target_raw_bytes;
        base[TargetMeta]=post_job.target_metadata_base; size_bytes[TargetMeta]=post_job.target_metadata_bytes;
        base[SourceRaw]=post_job.raw_base;          size_bytes[SourceRaw]=post_job.raw_bytes;
        base[SourceMeta]=post_job.metadata_base;    size_bytes[SourceMeta]=post_job.metadata_bytes;
        base[Weights]=row_o_weight_base;            size_bytes[Weights]=row_o_weight_bytes;
        base[FrameCache]=leased_cache_base;         size_bytes[FrameCache]=leased_cache_bytes;
        base[FrameWeights]=leased_weight_base;      size_bytes[FrameWeights]=leased_weight_bytes;
        base[TextSource]=post_job.text_source_base; size_bytes[TextSource]=post_job.text_source_bytes;
        base[TextTarget]=post_job.text_target_base; size_bytes[TextTarget]=post_job.text_target_bytes;
        required_raw_bytes=(65'(post_job.image_start)+65'(post_job.row_count))<<13;
        required_metadata_bytes=65'(post_job.row_count)<<4;
        requested_tag={1'b0,post_job.target_tag_base}+33'(post_job.raw_rank);
        // Images occupy [base,base+row_count). Prefix text follows the
        // images in the tag space. Suffix text retains the compact query tag.
        if(text_row && row_query<16'(post_job.image_start)) requested_tag+=33'(post_job.row_count);
        bad_allocations=post_job.O_bytes<2048 || row_o_weight_bytes<4194304 ||
            post_job.O_base[5:0]!=0 || row_o_weight_base[2:0]!=0 ||
            post_job.raw_base[5:0]!=0 || post_job.raw_bytes[5:0]!=0 ||
            post_job.target_raw_base[5:0]!=0 || post_job.target_raw_bytes[5:0]!=0 ||
            post_job.metadata_base[3:0]!=0 || post_job.metadata_bytes[3:0]!=0 ||
            post_job.target_metadata_base[3:0]!=0 || post_job.target_metadata_bytes[3:0]!=0 ||
            65'(post_job.raw_bytes)<required_raw_bytes || 65'(post_job.target_raw_bytes)<required_raw_bytes ||
            65'(post_job.metadata_bytes)<required_metadata_bytes || 65'(post_job.target_metadata_bytes)<required_metadata_bytes ||
            {1'b0,post_job.target_tag_base}+33'd575>33'h0ffffffff;
        if(mixed_buffers && (post_job.text_source_base[5:0]!=0 || post_job.text_target_base[5:0]!=0 ||
                65'(post_job.text_source_bytes)<(65'(committed_tokens)<<14) ||
                65'(post_job.text_target_bytes)<(65'(committed_tokens)<<13) || requested_tag[32]))
            bad_allocations=1;
        for(int i=0;i<RangeCount;i++) begin
            end_address[i]={1'b0,base[i]}+{1'b0,size_bytes[i]}-1'b1;
            if((mixed_buffers || (i!=TextTarget && i!=TextSource)) &&
               (size_bytes[i]==0 || end_address[i][64])) bad_allocations=1;
        end
        for(int i=0;i<=TextTarget;i++)
            for(int j=i+1;j<RangeCount;j++)
                if((mixed_buffers || (i!=TextTarget && j!=TextTarget && j!=TextSource)) &&
                   {1'b0,base[i]}<=end_address[j] && {1'b0,base[j]}<=end_address[i]) bad_allocations=1;
    end
    assign may_admit=rst_n && state==Idle && !cancel && !reset_required;
    assign cfg_ready=may_admit && frame_cfg_ready;
    assign row_ready=may_admit && frame_row_ready && post_cfg_ready;
    assign row_cfg_error=frame_row_bad || bad_image_row || bad_allocations;
    assign admit=row_valid && row_ready && !row_cfg_error;
    assign may_retire=may_admit && completed_row;
    assign retire_request_ready=may_retire && frame_retire_ready;
    assign frame_quiet=!frame_mem.rd_req_valid && !frame_mem.wr_req_valid && !frame_mem.wr_data_valid &&
        !rd_rsp_valid && !wr_rsp_valid && !frame_fabric.load_valid && !frame_fabric.cmd_valid &&
        frame_fabric.out_ready=='0 && fabric_response.out_valid=='0 &&
        !frame_softmax.cfg_valid && !frame_softmax.in_valid && !frame_softmax.out_ready && !softmax_response.out_valid;
    assign frame_result_bad=frame_done_error || frame_reset || cancel || cancel_seen;
    assign spool_offer=state==Attend && frame_done_valid && (frame_result_bad || frame_quiet);
    assign frame_done_ready=state==Attend && spool_ready && (frame_result_bad || frame_quiet);
    assign reset_required=frame_reset || post_reset || state==Poison;
    assign row_done_valid=(state==Publish && post_done_valid) || state==Reject;
    assign row_done_error=state==Reject || post_done_error;
    assign row_done_tag=state==Reject ? reject_tag : post_done_tag;
    assign row_done_query=state==Reject ? reject_query : post_done_query;
    assign row_done_epoch=state==Reject ? reject_epoch : post_done_epoch;
    assign row_done_unit=attention_unit;
    // An admission rejection performs no writes and owns no published row.
    // Expose the child's receipt only for the currently completing transaction.
    assign post_done_rank=post_done_valid && state==Publish ? child_rank : '0;
    assign post_done_root=post_done_valid && state==Publish ? child_root : '0;
    assign post_raw_address=post_done_valid && state==Publish ? child_raw_address : '0;
    assign post_metadata_address=post_done_valid && state==Publish ? child_metadata_address : '0;
    assign post_unit=post_done_valid && state==Publish ? child_unit : '0;
    assign post_epsilon=post_done_valid && state==Publish ? child_epsilon : '0;
    assign post_raw_acks=post_done_valid && state==Publish ? child_raw_acks : '0;
    assign post_metadata_ack=post_done_valid && state==Publish && child_metadata_ack;
    assign error_code=state==Reject ? 8'h80 :
        (state==Publish && post_done_error && frame_error_code==0) ? 8'h84 : frame_error_code;

    // Only the registered select drives the physical reset and bus muxes.
    // Both children reserve the row at the same command edge. The projector
    // consumes the producer's real, held Done and common unit before issuing
    // work. A bad producer terminal is passed as an error without a handoff.
    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            state<=Idle; post_owned<=0; completed_row<=0; cancel_seen<=0; attention_unit<=0;
            reject_tag<=0; reject_query<=0; reject_epoch<=0;
        end else case(state)
            Idle: begin
                if((cfg_valid && cfg_ready) || (retire_request && retire_request_ready)) completed_row<=0;
                if(row_valid && row_ready) begin
                    cancel_seen<=0; attention_unit<=0;
                    if(row_cfg_error) begin
                        reject_tag<=bad_image_row || requested_tag[32] ? post_job.target_tag_base : requested_tag[31:0];
                        reject_query<=row_query; reject_epoch<=post_job.target_epoch;
                        state<=Reject;
                    end else begin
                        completed_row<=0; state<=Attend;
                    end
                end
            end
            Attend: begin
                if(cancel) cancel_seen<=1;
                if(frame_done_valid && frame_done_ready) begin
                    attention_unit<=frame_done_unit;
                    post_owned<=!frame_result_bad;
                    state<=Publish;
                end
            end
            Publish: begin
                if(post_done_valid && row_done_ready) begin
                    if(post_done_error) state<=Poison;
                    else begin completed_row<=1; post_owned<=0; state<=Idle; end
                end
            end
            Reject: if(row_done_ready) state<=Idle;
            default: ;
        endcase
    end

    tri_oracle_fabric_owner_mux fabric_mux (
        .rst_n,.projection_owned(post_owned),.attention_request(frame_fabric),.projection_request(post_fabric),
        .fabric_request,.fabric_response,.attention_response(frame_response),.projection_response(post_response)
    );
    assign softmax_request=post_owned ? '0 : frame_softmax;
    assign frame_softmax_response=post_owned ? '0 : softmax_response;
    assign classifier_rst_n=post_owned ? fabric_request.rst_n : frame_classifier_rst_n;
    assign head_request=post_owned ? '0 : frame_heads;
    assign physical_mem=post_owned ? post_mem : frame_mem;
    assign {rd_req_valid,rd_rsp_ready,wr_req_valid,wr_data_valid,wr_last,wr_rsp_ready,
            rd_length,wr_length,rd_address,wr_address,wr_data}=physical_mem;

    tri_oracle_retained_frame_attention #(.PREDICT_HEADS(PREDICT_HEADS)) frame (
        .cfg_valid(cfg_valid && may_admit),.cfg_ready(frame_cfg_ready),
        .cancel(cancel && state!=Publish),.reset_required(frame_reset),
        .row_valid(admit),.row_ready(frame_row_ready),.row_cfg_error(frame_row_bad),
        .row_done_valid(frame_done_valid),.row_done_ready(frame_done_ready),.row_done_error(frame_done_error),
        .row_done_tag(frame_done_tag),.row_done_query(frame_done_query),.row_done_epoch(frame_done_epoch),
        .row_done_unit(frame_done_unit),.error_code(frame_error_code),
        .retire_request(retire_request && may_retire),.retire_request_ready(frame_retire_ready),
        .fabric_request(frame_fabric),.fabric_response(frame_response),
        .softmax_request(frame_softmax),.softmax_response(frame_softmax_response),
        .classifier_rst_n(frame_classifier_rst_n),.head_request(frame_heads),.head_response(post_owned ? 73'd0 : head_response),
        .rd_req_valid(frame_mem.rd_req_valid),.rd_req_ready(!post_owned && rd_req_ready),
        .rd_address(frame_mem.rd_address),.rd_length(frame_mem.rd_length),
        .rd_rsp_valid(!post_owned && rd_rsp_valid),.rd_rsp_ready(frame_mem.rd_rsp_ready),
        .wr_req_valid(frame_mem.wr_req_valid),.wr_req_ready(!post_owned && wr_req_ready),
        .wr_address(frame_mem.wr_address),.wr_length(frame_mem.wr_length),
        .wr_data_valid(frame_mem.wr_data_valid),.wr_data_ready(!post_owned && wr_data_ready),
        .wr_data(frame_mem.wr_data),.wr_last(frame_mem.wr_last),
        .wr_rsp_valid(!post_owned && wr_rsp_valid),.wr_rsp_ready(frame_mem.wr_rsp_ready),.*
    );

    tri_oracle_attention_output_row_v1 #(.SUPPORT_TEXT(SUPPORT_TEXT)) output_row (
        .clk,.rst_n,.owner_held(1'b1),.cancel(post_owned && cancel),
        .cfg_valid(admit),.cfg_ready(post_cfg_ready),.cfg_job(post_job),.cfg_query(row_query),
        .cfg_code_base(row_code_base),.cfg_code_bytes(64'd2048),
        .cfg_weight_base(row_o_weight_base),.cfg_weight_bytes(row_o_weight_bytes),.cfg_weight_units(row_weight_units),
        .spool_done_valid(spool_offer),.spool_done_ready(spool_ready),.spool_done_error(frame_result_bad),
        .spool_done_tag(frame_done_tag),.spool_done_query(frame_done_query),.spool_done_epoch(frame_done_epoch),
        .spool_done_unit(frame_done_unit),
        .done_valid(post_done_valid),.done_ready(state==Publish && row_done_ready),.done_error(post_done_error),
        .done_tag(post_done_tag),.done_query(post_done_query),.done_epoch(post_done_epoch),
        .done_rank(child_rank),.done_root(child_root),.done_raw_address(child_raw_address),
        .done_metadata_address(child_metadata_address),.selected_unit(child_unit),.selected_epsilon(child_epsilon),
        .raw_ACK_count(child_raw_acks),.metadata_ACK(child_metadata_ack),.memory_owned(),.busy(),.fault(),.reset_required(post_reset),
        .rd_req_valid(post_mem.rd_req_valid),.rd_req_ready(post_owned && rd_req_ready),
        .rd_address(post_mem.rd_address),.rd_length(post_mem.rd_length),
        .rd_rsp_valid(post_owned && rd_rsp_valid),.rd_rsp_ready(post_mem.rd_rsp_ready),.rd_data,.rd_last,.rd_error,
        .wr_req_valid(post_mem.wr_req_valid),.wr_req_ready(post_owned && wr_req_ready),
        .wr_address(post_mem.wr_address),.wr_length(post_mem.wr_length),
        .wr_data_valid(post_mem.wr_data_valid),.wr_data_ready(post_owned && wr_data_ready),
        .wr_data(post_mem.wr_data),.wr_last(post_mem.wr_last),.wr_rsp_valid(post_owned && wr_rsp_valid),
        .wr_rsp_ready(post_mem.wr_rsp_ready),.wr_error,.fabric_request(post_fabric),.fabric_response(post_response)
    );
endmodule
`default_nettype wire
