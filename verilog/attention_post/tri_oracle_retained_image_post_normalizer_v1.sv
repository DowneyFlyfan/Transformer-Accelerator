`timescale 1ns/1ps
`default_nettype none

package tri_oracle_image_post_types_v1;
    typedef struct packed {
        logic [63:0] text_source_base,text_source_bytes,text_target_base,text_target_bytes;
        logic signed [9:0] text_source_unit;
        logic [31:0] attention_tag,generation,target_tag_base,streaming;
        logic [223:0] score_shifts;
        logic [35:0] value_exponents;
        logic [287:0] weight_units,output_units;
        logic [63:0] spool_base,code_base,o_weight_base,o_weight_bytes,o_base,o_bytes;
        logic [63:0] raw_base,raw_bytes,metadata_base,metadata_bytes;
        logic [63:0] target_raw_base,target_raw_bytes,target_metadata_base,target_metadata_bytes;
        logic [63:0] gamma_base,gamma_bytes,feature_base,feature_bytes;
        logic signed [7:0] gamma_exponent;
        logic [127:0] bundle_id;
    } descriptor_t;
    typedef enum logic [7:0] {NoFailure,AllocationFailure,DescriptorFailure,SizeFailure,
        PublicationFailure,NormalizerFailure,Interrupted} mixed_error_t;
endpackage

// One actual PRE image compactor, retained attention controller, and POST
// normalizer. In mixed mode image rows, prefix text and suffix text share the
// same attention and output projection hardware before POST uses the store.
// The memory system must alias the vector, scalar and tensor operand ports at
// equal byte addresses. PRE writes the retained image slice of the prompt;
// the caller provides the adjacent normalized text rows and the compact RAW
// residual allocation. POST gamma and output allocations must be independent
// of every other live allocation across clients.
module tri_oracle_retained_image_post_normalizer_v1 #(parameter bit PREDICT_HEADS=1,SUPPORT_TEXT=0,SUPPORT_FF=0) (
    input wire logic clk,rst_n,cancel,
    input wire logic image_cfg_valid,output wire logic image_cfg_ready,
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
    input wire logic cfg_valid,output wire logic cfg_ready,
    input wire logic [10:0] cfg_frame_tokens,
    input wire logic [31:0] cfg_tag,cfg_generation,input wire logic [4:0] cfg_layer,cfg_tokens,
    input wire logic [15:0] cfg_epoch,input wire logic [9:0] cfg_slot,
    input wire logic [63:0] cfg_weight_base,cfg_weight_bytes,cfg_cache_base,cfg_cache_bytes,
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
    output logic store_acquire_valid,
    output logic store_release_valid,
    output logic store_req_valid,
    output logic store_req_write,
    output logic store_rsp_ready,
    input logic store_acquire_ready,
    input logic store_release_ready,
    input logic store_context_owned,
    input logic store_req_ready,
    input logic store_rsp_valid,
    input logic store_rsp_error,
    output logic [9:0] store_req_word,
    output logic [63:0] store_req_data,
    input logic [63:0] store_rsp_data,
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
    output wire logic idle,
    input logic pre_done_ready,
    input logic metadata_rebuilt,
    output logic [31:0] pre_done_tag_base,
    output logic [4:0] pre_done_layer,
    output logic [15:0] pre_done_epoch,
    output logic [9:0] pre_done_input_count,
    output logic [9:0] pre_done_kept_count,
    output tri_oracle_merge_range_types::request_t fabric_merge_request,
    input tri_oracle_merge_range_types::response_t fabric_merge_response,
    output logic [2047:0] fabric_sign_data,
    output tri_oracle_token_size_types::request_t fabric_size_request,
    input tri_oracle_token_size_types::response_t fabric_size_response,
    input logic [9:0] fabric_size_out_origin,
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
    output logic [533:0] ff_strip_request,input logic [111:0] ff_strip_response,
    output logic [7:0] wr_strobe
);
    typedef enum logic [3:0] {AwaitPre, Pre, Prepare, DescriptorOffer, DescriptorWait,
        SizeWalk, RowOffer, RowWait, PostOffer, Normalize, Consumers, Retire, WaitRetire, MixedRetained,
        TextBegin, MixedComplete} phase_t;
    phase_t phase;
    tri_oracle_image_post_types_v1::descriptor_t saved;
    tri_oracle_attention_raw_row_types_v1::job_t row_post_job;
    logic failed,scalar_rows,new_image,descriptor_bad,row_bad,frame_reset;
    logic pre_ready,qkv_ready,post_cfg_ready,retire_ready,row_ready,row_cfg_error,post_owned;
    logic [4:0] layer;
    logic [15:0] epoch;
    logic [31:0] pre_tag;
    logic [63:0] compact_base,cache_base,cache_bytes,model_base,model_bytes;
    logic [9:0] image_start,input_rows,kept,rank,root,previous_pre_rank;
    logic [64:0] activation_address,activation_bytes,activation_last;
    logic [32:0] descriptor_delta;
    logic [10:0] image_end,original_position;
    logic [15:0] compact_query;
    logic valid_batch,valid_image,unknown_image;
    logic row_done_valid,row_done_error,metadata_ack;
    logic [31:0] row_done_tag;
    logic [15:0] row_done_query,row_done_epoch;
    logic [9:0] row_done_rank,row_done_root;
    logic [8:0] raw_acks;
    logic [63:0] raw_address,metadata_address;
    logic desc_req_ready,desc_rsp_valid,desc_rsp_error,normal_release_ready;
    logic [63:0] desc_rsp_data;
    logic frame_read,frame_read_ready,norm_read,norm_read_ready;
    logic [63:0] frame_address,norm_address;
    logic [4:0] frame_length,norm_length;
    logic downstream,normalizer_idle,batch_inflight;
    logic size_req_valid,size_req_ready,size_rsp_valid,size_rsp_ready,size_rsp_error;
    logic [31:0] size_req_tag,size_req_generation,size_rsp_tag,size_rsp_generation;
    logic [4:0] size_req_layer,size_rsp_layer;
    logic [15:0] size_req_query,size_req_epoch,size_rsp_query,size_rsp_epoch;
    logic [10:0] size_req_position,size_rsp_position,size_position;
    logic [9:0] size_req_slot,size_rsp_slot,size_rsp_size;
    logic sizes_idle,sizes_prepared,sizes_error,sizes_release_ready,query_banks,accept_count;
    logic [9:0] bank_position,bank_origin,previous_bank_origin;
    logic origin_seen,origin_bad;
    logic bias_busy,bias_prepared,bias_fault,bias_read,bias_accept_response;
    logic [9:0] bias_word;
    logic [95:0] resolved_biases;
    logic text_row,prefix_row,mixed_active,mixed_offer,bad_text_extent;
    logic [9:0] text_slot;
    logic [31:0] expected_row_tag;
    logic [10:0] image_rows_written,text_rows_written;
    tri_oracle_image_post_types_v1::mixed_error_t fail_reason;
    tri_oracle_token_size_types::request_t size_port_request;
    tri_oracle_token_size_types::response_t size_port_response;
    logic post_cfg_permitted,post_cfg_fire,normal_post_ready,normal_post_done_valid,new_grant_permitted;
    logic parent_rd_valid,parent_rd_ready,parent_rsp_valid,parent_rsp_ready,parent_rsp_last,parent_rsp_error;
    logic [63:0] parent_rd_address,parent_rsp_data;
    logic [4:0] parent_rd_length;
    logic parent_wr_valid,parent_wr_ready,parent_data_valid,parent_data_ready,parent_last;
    logic parent_ack_valid,parent_ack_ready,parent_ack_error,parent_classifier_rst_n;
    logic [63:0] parent_wr_address,parent_data;
    logic [4:0] parent_wr_length;
    tri_oracle_fabric_owner_types::request_t parent_backend;
    tri_oracle_fabric_owner_types::response_t parent_backend_response;
    tri_oracle_wac_softmax_types::request_t parent_softmax;
    logic [399:0] parent_head_request;
    tri_oracle_next_c_types_v1::request_t consumer_c_request;
    tri_oracle_next_c_types_v1::response_t consumer_c_response;
    tri_oracle_token_size_types::request_t consumer_size_request;
    logic consumer_req_valid,consumer_req_write,consumer_rsp_ready,consumer_release_valid;
    logic [9:0] consumer_req_word;
    logic [63:0] consumer_req_data;
    wire parent_fault=failed || frame_reset || epoch_fault || bias_fault;
    wire stop_new=cancel || parent_fault || ff_epoch_fault;
    assign reset_required=parent_fault || ff_epoch_fault;
    assign pre_cfg_ready=phase==AwaitPre && !stop_new && pre_ready;
    assign cfg_ready=phase==Prepare && !stop_new && qkv_ready &&
        (bias_prepared || (!bias_busy && (!cfg_valid || !valid_batch)));
    assign image_cfg_ready=phase==Prepare && !stop_new && frame_ready && post_cfg_ready && !cfg_valid && !bias_busy;
    assign idle=phase==AwaitPre && normalizer_idle && !stop_new;
    assign image_end=11'(image_start)+11'(kept);
    assign mixed_offer=SUPPORT_TEXT && committed_tokens>11'(kept);
    assign prefix_row=text_row && text_slot<image_start;
    assign compact_query=text_row ? 16'(text_slot) : 16'(image_start)+16'(rank);
    assign original_position=text_row ? (prefix_row ? 11'(text_slot) : 11'(text_slot)+11'd576-11'(kept)) :
                                      11'(image_start)+11'(root);
    assign expected_row_tag=saved.target_tag_base+(text_row ? 32'(text_slot)+(prefix_row ? 32'(kept):32'd0) : 32'(rank));
    assign activation_address={1'b0,compact_base}-(65'(image_start)<<11)+(65'(cfg_slot)<<11);
    assign activation_bytes=65'(cfg_tokens)<<11;
    assign activation_last=activation_address+activation_bytes-1'b1;
    assign valid_batch=cfg_epoch==epoch && cfg_layer==layer && cfg_tokens!=0 && cfg_tokens<=16 &&
        11'(cfg_slot)+11'(cfg_tokens)<=1024 &&
        {1'b0,compact_base}>=(65'(image_start)<<11) && !activation_address[64] && !activation_last[64];

    tri_oracle_pre_qkv_shift_bias_v1 activation_bias (
        .clk,.rst_n,.cancel(cancel || failed || frame_reset || epoch_fault),
        .begin_frame(pre_cfg_valid && pre_cfg_ready),.frame_common_unit(pre_cfg_common_unit),
        .pre_tag,.image_start,.input_rows,.kept,.new_image,
        .batch_offer(phase==Prepare && cfg_valid && valid_batch),.batch_accept(cfg_valid && cfg_ready),
        .batch_slot(cfg_slot),.batch_tokens(cfg_tokens),.batch_tag(cfg_tag),.batch_generation(cfg_generation),
        .text_biases(cfg_shift_biases),.biases(resolved_biases),.busy(bias_busy),.prepared(bias_prepared),.fault(bias_fault),
        .req_valid(bias_read),.req_ready(phase==Prepare && desc_req_ready),.req_word(bias_word),
        .rsp_valid(phase==Prepare && desc_rsp_valid),.rsp_ready(bias_accept_response),
        .rsp_error(desc_rsp_error),.rsp_data(desc_rsp_data)
    );

    function automatic logic disjoint(input logic [63:0] a,an,b,bn);
        logic [64:0] ae,be;
        ae={1'b0,a}+{1'b0,an}-1'b1;
        be={1'b0,b}+{1'b0,bn}-1'b1;
        return an!=0 && bn!=0 && !ae[64] && !be[64] && (ae<{1'b0,b} || be<{1'b0,a});
    endfunction
    // In mixed mode both text arenas remain live throughout row traversal;
    // the published replay arena also survives image normalization.
    localparam int OtherRanges=13;
    logic [63:0] other_base[OtherRanges],other_bytes[OtherRanges];
    logic [63:0] post_input_first;
    logic [64:0] post_input_last,post_metadata_last,post_gamma_last,post_input_bytes;
    tri_oracle_image_post_types_v1::descriptor_t checked_image;
    always_comb begin
        other_base[0]=image_cfg.spool_base; other_bytes[0]=8448;
        other_base[1]=image_cfg.code_base; other_bytes[1]=2048;
        other_base[2]=image_cfg.o_base; other_bytes[2]=image_cfg.o_bytes;
        other_base[3]=image_cfg.target_raw_base; other_bytes[3]=image_cfg.target_raw_bytes;
        other_base[4]=image_cfg.target_metadata_base; other_bytes[4]=image_cfg.target_metadata_bytes;
        other_base[5]=image_cfg.raw_base; other_bytes[5]=image_cfg.raw_bytes;
        other_base[6]=image_cfg.metadata_base; other_bytes[6]=image_cfg.metadata_bytes;
        other_base[7]=image_cfg.o_weight_base; other_bytes[7]=image_cfg.o_weight_bytes;
        other_base[8]=cache_base; other_bytes[8]=cache_bytes;
        other_base[9]=model_base; other_bytes[9]=model_bytes;
        other_base[10]=compact_base; other_bytes[10]=64'(kept)<<11;
        other_base[11]=image_cfg.feature_base; other_bytes[11]=image_cfg.feature_bytes;
        other_base[12]=image_cfg.gamma_base; other_bytes[12]=image_cfg.gamma_bytes;
        // POST reserves the aligned envelope of its raw, metadata and gain
        // sources. Even a gap between two sources is inside that envelope.
        post_input_first=image_cfg.target_raw_base;
        if(image_cfg.target_metadata_base<post_input_first) post_input_first=image_cfg.target_metadata_base;
        if(image_cfg.gamma_base<post_input_first) post_input_first=image_cfg.gamma_base;
        post_input_first[5:0]=0;
        post_input_last={1'b0,image_cfg.target_raw_base}+65'(image_cfg.target_raw_bytes)-65'd1;
        post_metadata_last={1'b0,image_cfg.target_metadata_base}+65'(image_cfg.target_metadata_bytes)-65'd1;
        post_gamma_last={1'b0,image_cfg.gamma_base}+65'(image_cfg.gamma_bytes)-65'd1;
        if(post_metadata_last>post_input_last) post_input_last=post_metadata_last;
        if(post_gamma_last>post_input_last) post_input_last=post_gamma_last;
        post_input_last[5:0]=6'h3f;
        post_input_bytes=post_input_last+65'd1-{1'b0,post_input_first};
        checked_image=image_cfg;
        if(!mixed_offer) begin
            checked_image.text_source_base=0;checked_image.text_source_bytes=0;
            checked_image.text_target_base=0;checked_image.text_target_bytes=0;checked_image.text_source_unit=0;
        end
        bad_text_extent=mixed_offer && (image_cfg.text_source_base[5:0]!=0 || image_cfg.text_target_base[5:0]!=0 ||
            image_cfg.text_source_bytes<(64'(committed_tokens)<<14) || image_cfg.text_target_bytes<(64'(committed_tokens)<<13) ||
            !disjoint(image_cfg.text_source_base,image_cfg.text_source_bytes,image_cfg.text_target_base,image_cfg.text_target_bytes) ||
            (committed_tokens>image_end && 12'(committed_tokens)+12'd575-12'(kept)>1023) ||
            {1'b0,image_cfg.target_tag_base}+33'(committed_tokens)-33'd1>33'h0ffffffff ||
            post_input_last[64] || post_input_bytes[64] || image_cfg.feature_base[5:0]!=0 ||
            image_cfg.feature_bytes[5:0]!=0 || image_cfg.feature_bytes<64'(kept)*64'd768 ||
            !disjoint(compact_base,64'(kept)<<11,post_input_first,post_input_bytes[63:0]) ||
            !disjoint(image_cfg.feature_base,image_cfg.feature_bytes,post_input_first,post_input_bytes[63:0]));
        if(mixed_offer) begin
            for(int i=0;i<OtherRanges;i++) begin
                if(!disjoint(image_cfg.text_source_base,image_cfg.text_source_bytes,other_base[i],other_bytes[i]) ||
                   !disjoint(image_cfg.text_target_base,image_cfg.text_target_bytes,other_base[i],other_bytes[i])) bad_text_extent=1;
                if(i!=11 && !disjoint(image_cfg.feature_base,image_cfg.feature_bytes,other_base[i],other_bytes[i])) bad_text_extent=1;
                if(i!=10 && !disjoint(compact_base,64'(kept)<<11,other_base[i],other_bytes[i])) bad_text_extent=1;
            end
            for(int g=0;g<32;g++) begin
                int shift;
                shift=int'($signed(image_cfg.output_units[9*g+:9]))-int'($signed(image_cfg.text_source_unit))-6;
                if(shift<0 || shift>31) bad_text_extent=1;
            end
        end
        unknown_image=0;
        // synthesis translate_off
        unknown_image=$isunknown(checked_image);
        // synthesis translate_on
        valid_image=!unknown_image && !bad_text_extent && committed_first_slot==0 && image_end<=committed_tokens &&
            kept!=0 && kept<=576 && image_cfg.attention_tag==batch_done_tag &&
            image_cfg.generation==batch_done_generation &&
            // POST still needs gamma after each scalar writer runs.
            image_cfg.gamma_bytes==6144 && image_cfg.gamma_base[2:0]==0 &&
            disjoint(image_cfg.spool_base,8448,image_cfg.gamma_base,image_cfg.gamma_bytes) &&
            disjoint(image_cfg.code_base,2048,image_cfg.gamma_base,image_cfg.gamma_bytes) &&
            disjoint(image_cfg.o_base,image_cfg.o_bytes,image_cfg.gamma_base,image_cfg.gamma_bytes) &&
            disjoint(image_cfg.target_raw_base,image_cfg.target_raw_bytes,image_cfg.gamma_base,image_cfg.gamma_bytes) &&
            disjoint(image_cfg.target_metadata_base,image_cfg.target_metadata_bytes,image_cfg.gamma_base,image_cfg.gamma_bytes) &&
            // The frame cache survives POST normalization for unprocessed text.
            disjoint(compact_base,64'(kept)<<11,cache_base,cache_bytes) &&
            disjoint(image_cfg.feature_base,image_cfg.feature_bytes,cache_base,cache_bytes) &&
            disjoint(compact_base,64'(kept)<<11,model_base,model_bytes) &&
            disjoint(image_cfg.feature_base,image_cfg.feature_bytes,model_base,model_bytes) &&
            disjoint(compact_base,64'(kept)<<11,image_cfg.o_weight_base,image_cfg.o_weight_bytes) &&
            disjoint(image_cfg.feature_base,image_cfg.feature_bytes,image_cfg.o_weight_base,image_cfg.o_weight_bytes);
        row_post_job='0;
        row_post_job.text_source_base=saved.text_source_base; row_post_job.text_source_bytes=saved.text_source_bytes;
        row_post_job.text_target_base=saved.text_target_base; row_post_job.text_target_bytes=saved.text_target_bytes;
        row_post_job.text_source_unit=saved.text_source_unit;
        row_post_job.image_start=image_start; row_post_job.row_count=kept;
        row_post_job.target_epoch=epoch; row_post_job.target_tag_base=saved.target_tag_base;
        row_post_job.raw_base=saved.raw_base; row_post_job.raw_bytes=saved.raw_bytes;
        row_post_job.metadata_base=saved.metadata_base; row_post_job.metadata_bytes=saved.metadata_bytes;
        row_post_job.target_raw_base=saved.target_raw_base; row_post_job.target_raw_bytes=saved.target_raw_bytes;
        row_post_job.target_metadata_base=saved.target_metadata_base; row_post_job.target_metadata_bytes=saved.target_metadata_bytes;
        row_post_job.O_base=saved.o_base; row_post_job.O_bytes=saved.o_bytes;
    end

    always_ff @(posedge clk) begin
        if(cfg_valid && cfg_ready && valid_batch && !committed_valid) begin
            cache_base<=cfg_cache_base; cache_bytes<=cfg_cache_bytes;
            model_base<=cfg_weight_base; model_bytes<=cfg_weight_bytes;
        end
    end
    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n) batch_inflight<=0;
        else if(cfg_valid && cfg_ready && valid_batch) batch_inflight<=1;
        else if(batch_done_valid && batch_done_ready) batch_inflight<=0;
    end

    // Read the retained descriptor from the very store that POST later consumes.
    // The low tag identifies the PRE input rank. A merge may change that rank
    // and original root independently; neither may be replaced with the output rank.
    assign descriptor_delta={1'b0,desc_rsp_data[31:0]}-{1'b0,pre_tag};
    always_comb begin
        descriptor_bad=desc_rsp_error || desc_rsp_data[63:61]!=3'b010 ||
            desc_rsp_data[51:42]!=rank || desc_rsp_data[41:32]>=576 ||
            descriptor_delta[32] || descriptor_delta>=33'(input_rows) ||
            (new_image && descriptor_delta!=33'(desc_rsp_data[41:32])) ||
            (rank!=0 && (desc_rsp_data[41:32]<=root || descriptor_delta<=33'(previous_pre_rank))) ||
            11'(image_start)+11'(desc_rsp_data[41:32])>1023;
        row_bad=row_done_error || !post_owned || raw_acks!=128 || metadata_ack==text_row ||
            row_done_tag!=expected_row_tag || row_done_epoch!=epoch || row_done_query!=compact_query ||
            row_done_rank!=(text_row ? text_slot:rank) || row_done_root!=(text_row ? original_position[9:0]:root) ||
            raw_address!=(text_row ? saved.text_target_base:saved.target_raw_base)+(64'(compact_query)<<13) ||
            metadata_address!=(text_row ? 64'd0:saved.target_metadata_base+(64'(rank)<<4));
        // synthesis translate_off
        if($isunknown({desc_rsp_data,desc_rsp_error})) descriptor_bad=1;
        if($isunknown({row_done_error,post_owned,raw_acks,metadata_ack,row_done_tag,row_done_epoch,
                       row_done_query,row_done_rank,row_done_root,raw_address,metadata_address})) row_bad=1;
        // synthesis translate_on
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            phase<=AwaitPre; failed<=0; scalar_rows<=0; text_rows_pending<=0;
            text_row<=0; text_slot<=0; mixed_active<=0; image_rows_written<=0; text_rows_written<=0;
            fail_reason<=tri_oracle_image_post_types_v1::NoFailure;
            rank<=0; root<=0; previous_pre_rank<=0; image_start<=0; input_rows<=0; kept<=0;
            new_image<=0; layer<=0; epoch<=0; pre_tag<=0; compact_base<=0; saved<='0;
        end else begin
            if(phase!=AwaitPre && phase!=MixedComplete && !failed && (cancel || epoch_fault || frame_reset || bias_fault || ff_epoch_fault)) begin
                failed<=1;
                fail_reason<=(phase==RowWait && row_done_valid && row_bad) ? tri_oracle_image_post_types_v1::PublicationFailure :
                    tri_oracle_image_post_types_v1::Interrupted;
            end
            if(mixed_done_valid && mixed_done_ready) begin
                mixed_active<=0;
                if(phase==MixedComplete) phase<=AwaitPre;
            end
            if(!stop_new) case(phase)
                AwaitPre: if(pre_cfg_valid && pre_cfg_ready) begin
                    pre_tag<=pre_cfg_tag_base; layer<=pre_cfg_layer; epoch<=pre_cfg_epoch;
                    new_image<=pre_cfg_new_image; image_start<=pre_cfg_image_start;
                    input_rows<=pre_cfg_input_rows; compact_base<=pre_cfg_compact_output_base;
                    text_rows_pending<=0; text_row<=0; text_slot<=0; phase<=Pre;
                end
                Pre: if(pre_done_valid && pre_done_ready) begin
                    if(pre_done_error || pre_done_tag_base!=pre_tag || pre_done_layer!=layer ||
                        pre_done_epoch!=epoch || pre_done_input_count!=input_rows ||
                        pre_done_kept_count==0 || pre_done_kept_count>input_rows) failed<=1;
                    else begin kept<=pre_done_kept_count; phase<=Prepare; end
                end
                Prepare: if(cfg_valid && cfg_ready && !valid_batch) failed<=1;
                    else if(image_cfg_valid && image_cfg_ready) begin
                        saved<=checked_image; mixed_active<=mixed_offer;
                        image_rows_written<=0; text_rows_written<=0; text_row<=0;
                        if(!valid_image) begin failed<=1; fail_reason<=tri_oracle_image_post_types_v1::AllocationFailure; end
                        else begin
                            rank<=0; root<=0; previous_pre_rank<=0;
                            text_rows_pending<=committed_tokens-11'(kept);
                            scalar_rows<=1; phase<=DescriptorOffer;
                        end
                    end
                DescriptorOffer: if(desc_req_ready) phase<=DescriptorWait;
                DescriptorWait: if(desc_rsp_valid) begin
                    if(descriptor_bad || !sizes_idle) begin failed<=1; fail_reason<=tri_oracle_image_post_types_v1::DescriptorFailure; end
                    else begin root<=desc_rsp_data[41:32]; previous_pre_rank<=descriptor_delta[9:0]; phase<=SizeWalk; end
                end
                TextBegin: if(sizes_idle) phase<=SizeWalk;
                SizeWalk: if(sizes_prepared) begin
                    if(sizes_error || origin_bad || origin_seen==prefix_row || size_position!=original_position) begin
                        failed<=1; fail_reason<=tri_oracle_image_post_types_v1::SizeFailure;
                    end
                    else phase<=RowOffer;
                end
                RowOffer: if(row_ready) phase<=RowWait;
                RowWait: if(row_done_valid) begin
                    if(row_bad || !sizes_release_ready) begin failed<=1; fail_reason<=tri_oracle_image_post_types_v1::PublicationFailure; end
                    else if(!text_row) begin
                        image_rows_written<=image_rows_written+1'b1;
                        if(rank+1'b1!=kept) begin rank<=rank+1'b1; phase<=DescriptorOffer; end
                        else if(mixed_active) begin
                            text_row<=1; text_slot<=image_start==0 ? image_end[9:0] : 10'd0; phase<=TextBegin;
                        end else begin scalar_rows<=0; phase<=PostOffer; end
                    end else begin
                        text_rows_written<=text_rows_written+1'b1; text_rows_pending<=text_rows_pending-1'b1;
                        if(text_rows_pending==1) begin scalar_rows<=0; phase<=PostOffer; end
                        else begin
                            text_slot<=11'(text_slot)+11'd1==11'(image_start) ? image_end[9:0] : text_slot+1'b1;
                            phase<=TextBegin;
                        end
                    end
                end
                PostOffer: if(post_cfg_fire) phase<=Normalize;
                Normalize: if(normal_post_done_valid && normal_post_ready) begin
                    if(post_done_error || post_done_tag_base!=saved.target_tag_base ||
                        post_done_layer!=layer || post_done_epoch!=epoch || post_done_count!=kept ||
                        post_done_code_base!=compact_base || post_done_feature_base!=saved.feature_base ||
                        post_done_bundle_id!=saved.bundle_id || (mixed_active && text_rows_pending!=0)) begin
                        failed<=1; fail_reason<=tri_oracle_image_post_types_v1::NormalizerFailure;
                    end
                    else phase<=Consumers;
                end
                Consumers: if(store_release_valid && store_release_ready)
                    phase<=text_rows_pending==0 ? Retire : MixedRetained;
                Retire: if(retire_ready) phase<=WaitRetire;
                WaitRetire: if(!committed_valid && qkv_ready) phase<=mixed_active ? MixedComplete : AwaitPre;
                default: ;
            endcase
        end
    end

    // Counters advance only on verified publications. Errors keep the cache
    // and memory fenced until reset. A stalled final receipt remains stable.
    assign mixed_done_valid=SUPPORT_TEXT && mixed_active && (failed || phase==MixedComplete);
    assign mixed_done_error=mixed_done_valid && failed;
    assign mixed_done_error_code=mixed_done_error ? fail_reason : tri_oracle_image_post_types_v1::NoFailure;
    assign mixed_done_tag=saved.attention_tag; assign mixed_done_generation=saved.generation;
    assign mixed_done_layer=layer; assign mixed_done_epoch=epoch;
    assign mixed_done_image_rows=image_rows_written; assign mixed_done_text_rows=text_rows_written;
    assign mixed_done_target_base=saved.text_target_base;

    // PRE retains its five physical size banks while the image rows execute.
    // Its authenticated descriptor supplies both compact rank and original position.
    // Only the subsequent consumer can issue external size queries on this lease.
    always_comb begin
        size_port_request='0;
        if (downstream) size_port_request=consumer_size_request;
        else if (phase==SizeWalk) begin
            size_port_request.query_valid=query_banks;
            size_port_request.query_position=bank_position;
            size_port_request.out_ready=accept_count;
        end
    end
    assign next_size_response=downstream && !SUPPORT_FF ? size_port_response : '0;
    assign next_size_out_origin=downstream && !SUPPORT_FF ? bank_origin : '0;
    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            origin_seen<=0; origin_bad<=0; previous_bank_origin<=0;
        end else if ((phase==DescriptorWait && desc_rsp_valid) || phase==TextBegin) begin
            origin_seen<=0; origin_bad<=0; previous_bank_origin<=0;
        end else if (phase==SizeWalk && size_port_response.out_valid && accept_count) begin
            if ((origin_seen && bank_origin<=previous_bank_origin) || bank_origin>root ||
                (size_port_response.out_last && bank_origin!=root)) origin_bad<=1;
            // synthesis translate_off
            if ($isunknown(bank_origin)) origin_bad<=1;
            // synthesis translate_on
            origin_seen<=1; previous_bank_origin<=bank_origin;
        end
    end
    tri_oracle_resolved_row_sizes row_sizes (
        .clk,.rst_n,.idle(sizes_idle),.row_image_start(image_start),
        .begin_row(!stop_new && ((phase==DescriptorWait && desc_rsp_valid && !descriptor_bad) || (phase==TextBegin && sizes_idle))),
        .prepare_tag(saved.attention_tag),.prepare_generation(saved.generation),
        .prepare_layer(layer),.prepare_epoch(epoch),.prepare_query(compact_query),
        .position_valid(phase==SizeWalk),.position_ready(),.position(original_position),.position_error(1'b0),
        .prepared(sizes_prepared),.prepared_error(sizes_error),.prepared_position(size_position),
        .release_valid(phase==RowWait && row_done_valid),.release_ready(sizes_release_ready),
        .native_query_valid(query_banks),.native_query_ready(size_port_response.query_ready),
        .native_query_position(bank_position),.native_size_valid(size_port_response.out_valid),
        .native_size_ready(accept_count),.native_size_count(size_port_response.out_count),
        .native_size_last(size_port_response.out_last),.native_error(size_port_response.error),.*
    );

    // The normalizer grants PRE admission to POST only with its row source
    // retired and the physical buses quiet. The final row Done is itself
    // after the scalar metadata response. These are the mux transfer points.
    assign parent_rd_valid=scalar_rows ? frame_read : norm_read;
    assign parent_rsp_ready=scalar_rows ? frame_read_ready : norm_read_ready;
    assign parent_rd_address=scalar_rows ? frame_address : norm_address;
    assign parent_rd_length=scalar_rows ? frame_length : norm_length;
    assign softmax_request=ff_owner ? '0 : parent_softmax;
    assign head_request=ff_owner ? '0 : parent_head_request;

    if (SUPPORT_FF) begin : ff_path
        logic handoff_post_ready;
        logic [3:0][63:0] retained_base,retained_bytes;
        wire parent_quiet=!batch_inflight && !scalar_rows && !projection_owned && !post_owned &&
            !cache_write_valid && !cache_write_rsp_valid && !operand_req_valid && !operand_rsp_valid &&
            !memory_read_valid && !memory_rsp_valid && !softmax_response.out_valid && !head_response[70] &&
            !vector_req_valid && !vector_rsp_valid && !feature_req_valid && !feature_data_valid && !feature_rsp_valid;
        // Joint publication: the public observer and the FF program accept the
        // same held POST result on the same clock edge. Neither can retire it early.
        assign post_done_valid=normal_post_done_valid && handoff_post_ready;
        assign normal_post_ready=post_done_ready && handoff_post_ready;
        assign retained_base={saved.text_target_base,saved.text_source_base,model_base,cache_base};
        assign retained_bytes={mixed_active ? saved.text_target_bytes : 64'd0,
                               mixed_active ? saved.text_source_bytes : 64'd0,model_bytes,cache_bytes};
        assign classifier_rst_n=ff_owner ? fabric_request.rst_n : parent_classifier_rst_n;
        tri_oracle_retained_ff_handoff_v1 handoff(
            .clk,.rst_n,.cancel,.parent_fault,
            .program_valid(ff_program_valid),.program_ready(ff_program_ready),.program_frame(ff_program_frame),
            .post_cfg_permitted,.post_cfg_pending(phase==PostOffer),.post_cfg_fire,
            .post_raw_base(saved.target_raw_base),.post_raw_bytes(saved.target_raw_bytes),
            .post_metadata_base(saved.target_metadata_base),.post_metadata_bytes(saved.target_metadata_bytes),
            .post_done_valid(normal_post_done_valid && post_done_ready),.post_done_ready(handoff_post_ready),
            .post_done_error,.post_done_tag_base,.post_done_layer,.post_done_epoch,.post_done_count,
            .post_done_code_base,.post_done_feature_base,.post_done_bundle(post_done_bundle_id),
            .retained_base,.retained_bytes,.store_context_owned,.store_release_valid,.store_release_ready,
            .parent_engines_idle(parent_quiet),.physical_compute_rst_n(fabric_request.rst_n),
            .physical_aux_unowned_response((!ff_owner && ff_strip_response[110]) ||
                (ff_owner && (head_response[70] || softmax_response.out_valid || operand_rsp_valid ||
                              memory_rsp_valid || cache_write_rsp_valid || vector_rsp_valid || feature_rsp_valid))),
            .ff_owner,.new_grant_permitted,.epoch_fault(ff_epoch_fault),
            .next_c_request(consumer_c_request),.next_c_response(consumer_c_response),
            .next_size_request(consumer_size_request),.next_size_response(downstream ? size_port_response : '0),
            .next_size_out_origin(bank_origin),
            .next_req_valid(consumer_req_valid),.next_req_write(consumer_req_write),.next_req_word(consumer_req_word),
            .next_req_data(consumer_req_data),.next_rsp_ready(consumer_rsp_ready),.next_release_valid(consumer_release_valid),
            .next_req_ready(downstream && desc_req_ready),.next_rsp_valid(downstream && desc_rsp_valid),
            .next_rsp_data(desc_rsp_data),.next_rsp_error(desc_rsp_error),.next_release_ready(downstream && normal_release_ready),
            .parent_backend_request(parent_backend),.parent_backend_response,.fabric_request,.fabric_response,
            .parent_strip_request('0),.parent_strip_response(),.physical_strip_request(ff_strip_request),
            .physical_strip_response(ff_strip_response),
            .parent_read_valid(parent_rd_valid),.parent_read_ready(parent_rd_ready),
            .parent_read_address(parent_rd_address),.parent_read_length(parent_rd_length),
            .parent_rsp_valid,.parent_rsp_ready,.parent_rsp_last,.parent_rsp_error,.parent_rsp_data,
            .read_valid(rd_req_valid),.read_ready(rd_req_ready),.read_address(rd_address),.read_length(rd_length),
            .read_rsp_valid(rd_rsp_valid),.read_rsp_ready(rd_rsp_ready),.read_rsp_last(rd_last),
            .read_rsp_error(rd_error),.read_rsp_data(rd_data),
            .parent_write_valid(parent_wr_valid),.parent_write_ready(parent_wr_ready),
            .parent_write_address(parent_wr_address),.parent_write_length(parent_wr_length),
            .parent_data_valid,.parent_data_ready,.parent_last,.parent_data,.parent_strobe(8'hff),
            .parent_ack_valid,.parent_ack_ready,.parent_ack_error,
            .write_valid(wr_req_valid),.write_ready(wr_req_ready),.write_address(wr_address),.write_length(wr_length),
            .data_valid(wr_data_valid),.data_ready(wr_data_ready),.data_last(wr_last),.data(wr_data),.strobe(wr_strobe),
            .ack_valid(wr_rsp_valid),.ack_error(wr_error),.ack_ready(wr_rsp_ready),
            .row_done_valid(ff_row_done_valid),.row_done_ready(ff_row_done_ready),.row_done_error(ff_row_done_error),
            .row_done_tag(ff_row_done_tag),.row_done_rank(ff_row_done_rank),.frame_done_valid(ff_frame_done_valid),
            .frame_done_ready(ff_frame_done_ready),.frame_done_error(ff_frame_done_error),.completed_rows(ff_completed_rows),
            .active(),.idle(),.scratch_ACK(),.raw_ACK(),.metadata_ACK(),.ACK_rank()
        );
    end else begin : external_consumer
        assign post_cfg_permitted=1'b1;
        assign new_grant_permitted=1'b1;
        assign normal_post_ready=post_done_ready;
        assign post_done_valid=normal_post_done_valid;
        assign consumer_c_request=next_c_request;
        assign consumer_size_request=next_size_request;
        assign {consumer_req_valid,consumer_req_write,consumer_req_word,consumer_req_data,
                consumer_rsp_ready,consumer_release_valid}=
               {next_req_valid,next_req_write,next_req_word,next_req_data,next_rsp_ready,next_release_valid};
        assign fabric_request=parent_backend;
        assign parent_backend_response=fabric_response;
        assign classifier_rst_n=parent_classifier_rst_n;
        assign {rd_req_valid,rd_address,rd_length,rd_rsp_ready}=
               {parent_rd_valid,parent_rd_address,parent_rd_length,parent_rsp_ready};
        assign {parent_rd_ready,parent_rsp_valid,parent_rsp_data,parent_rsp_last,parent_rsp_error}=
               {rd_req_ready,rd_rsp_valid,rd_data,rd_last,rd_error};
        assign {wr_req_valid,wr_address,wr_length,wr_data_valid,wr_data,wr_last,wr_rsp_ready}=
               {parent_wr_valid,parent_wr_address,parent_wr_length,parent_data_valid,parent_data,parent_last,parent_ack_ready};
        assign {parent_wr_ready,parent_data_ready,parent_ack_valid,parent_ack_error}=
               {wr_req_ready,wr_data_ready,wr_rsp_valid,wr_error};
        assign wr_strobe=8'hff;
        assign {ff_program_ready,ff_owner,ff_epoch_fault,ff_row_done_valid,ff_row_done_error,
                ff_row_done_tag,ff_row_done_rank,ff_frame_done_valid,ff_frame_done_error,ff_completed_rows,ff_strip_request}='0;
    end

    tri_oracle_retained_frame_output #(.PREDICT_HEADS(PREDICT_HEADS),.SUPPORT_TEXT(SUPPORT_TEXT)) attention (
        .cfg_valid(cfg_valid && phase==Prepare && !stop_new && valid_batch && bias_prepared),.cfg_ready(qkv_ready),
        .cfg_shift_biases(resolved_biases),
        .cfg_activation_base(activation_address[63:0]),.cfg_activation_bytes(activation_bytes[63:0]),
        // Cancelling an idle, already-published row can retire the QKV frame.
        // Only interrupt an incumbent operation; the upper fault latch fences
        // all new commands and later text still owns a committed cache.
        .cancel((cancel || failed) && (batch_inflight || (phase==RowWait && !row_done_valid && !failed))),
        .reset_required(frame_reset),.retire_request(phase==Retire),.retire_request_ready(retire_ready),
        .row_valid(phase==RowOffer && row_ready && !stop_new),.row_ready,.row_cfg_error,
        .row_tag(saved.attention_tag),.row_generation(saved.generation),.row_epoch(epoch),.row_layer(layer),
        .row_query(compact_query),.row_query_position(original_position),.row_streaming(saved.streaming),
        .row_spool_base(saved.spool_base),.row_code_base(saved.code_base),.row_score_shifts(saved.score_shifts),
        .row_value_exponents(saved.value_exponents),.row_weight_units(saved.weight_units),.row_output_units(saved.output_units),
        .row_post_job,.row_o_weight_base(saved.o_weight_base),.row_o_weight_bytes(saved.o_weight_bytes),
        .row_done_valid,.row_done_ready(phase==RowWait),.row_done_tag,.row_done_query,.row_done_epoch,.row_done_error,
        .all_contexts_collected(),.row_done_unit(),.error_code(),.post_owned,.post_done_rank(row_done_rank),
        .post_done_root(row_done_root),.post_raw_address(raw_address),.post_metadata_address(metadata_address),
        .post_unit(),.post_epsilon(),.post_raw_acks(raw_acks),.post_metadata_ack(metadata_ack),
        .fabric_request(parent_backend),.fabric_response(parent_backend_response),.classifier_rst_n(parent_classifier_rst_n),
        .softmax_request(parent_softmax),.softmax_response(ff_owner ? '0 : softmax_response),
        .head_request(parent_head_request),.head_response(ff_owner ? '0 : head_response),
        .wr_req_valid(parent_wr_valid),.wr_req_ready(parent_wr_ready),.wr_address(parent_wr_address),.wr_length(parent_wr_length),
        .wr_data_valid(parent_data_valid),.wr_data_ready(parent_data_ready),.wr_data(parent_data),.wr_last(parent_last),
        .wr_rsp_valid(parent_ack_valid),.wr_rsp_ready(parent_ack_ready),.wr_error(parent_ack_error),
        .rd_req_valid(frame_read),.rd_req_ready(scalar_rows && parent_rd_ready),.rd_address(frame_address),
        .rd_length(frame_length),.rd_rsp_valid(scalar_rows && parent_rsp_valid),.rd_rsp_ready(frame_read_ready),
        .rd_data(parent_rsp_data),.rd_last(parent_rsp_last),.rd_error(parent_rsp_error),.*
    );

    assign downstream=phase==Consumers;
    assign next_req_ready=!SUPPORT_FF && downstream && desc_req_ready;
    assign next_rsp_valid=!SUPPORT_FF && downstream && desc_rsp_valid;
    assign next_rsp_error=!SUPPORT_FF && desc_rsp_error;
    assign next_rsp_data=SUPPORT_FF ? '0 : desc_rsp_data;
    assign next_release_ready=!SUPPORT_FF && downstream && normal_release_ready;
    assign next_c_response=SUPPORT_FF ? '0 : consumer_c_response;
    assign post_cfg_fire=phase==PostOffer && post_cfg_permitted && post_cfg_ready && !stop_new;
    tri_oracle_pre_post_normalizer_frame_next_c_fenced_v1 normalizer (
        .new_grant_permitted,.next_c_request(consumer_c_request),.next_c_response(consumer_c_response),
        .post_done_valid(normal_post_done_valid),.post_done_ready(normal_post_ready),
        .abort_valid(cancel || failed),.idle(normalizer_idle),.port_idle(normalizer_port_idle),
        .cfg_valid(pre_cfg_valid && phase==AwaitPre && !stop_new),.cfg_ready(pre_ready),
        .cfg_new_image(pre_cfg_new_image),.cfg_minimum_matches(pre_cfg_minimum_matches),.cfg_tag_base(pre_cfg_tag_base),
        .cfg_layer(pre_cfg_layer),.cfg_epoch(pre_cfg_epoch),.cfg_image_start(pre_cfg_image_start),
        .cfg_input_rows(pre_cfg_input_rows),.cfg_raw_frame_base(pre_cfg_raw_frame_base),
        .cfg_raw_frame_bytes(pre_cfg_raw_frame_bytes),.cfg_metadata_base(pre_cfg_metadata_base),
        .cfg_metadata_bytes(pre_cfg_metadata_bytes),.cfg_gamma_base(pre_cfg_gamma_base),
        .cfg_gamma_bytes(pre_cfg_gamma_bytes),.cfg_compact_output_base(pre_cfg_compact_output_base),
        .cfg_gamma_exponent(pre_cfg_gamma_exponent),.done_valid(pre_done_valid),.done_ready(pre_done_ready),
        .done_error(pre_done_error),.done_input_count(pre_done_input_count),.done_kept_count(pre_done_kept_count),
        .done_tag_base(pre_done_tag_base),.done_epoch(pre_done_epoch),.done_layer(pre_done_layer),
        .read_req_valid(norm_read),.read_req_ready(!scalar_rows && parent_rd_ready),.read_req_address(norm_address),
        .read_req_length(norm_length),.read_rsp_valid(!scalar_rows && parent_rsp_valid),.read_rsp_ready(norm_read_ready),
        .read_rsp_error(parent_rsp_error),.read_rsp_data(parent_rsp_data),.read_rsp_last(parent_rsp_last),
        .next_req_valid((phase==Prepare && bias_read) || phase==DescriptorOffer || (downstream && consumer_req_valid)),
        .next_req_ready(desc_req_ready),
        .next_req_write(downstream && consumer_req_write),.next_req_data(consumer_req_data),
        .next_req_word(downstream ? consumer_req_word : phase==Prepare ? bias_word : 10'd256+rank),
        .next_rsp_valid(desc_rsp_valid),.next_rsp_error(desc_rsp_error),.next_rsp_data(desc_rsp_data),
        .next_rsp_ready((phase==Prepare && bias_accept_response) || phase==DescriptorWait || (downstream && consumer_rsp_ready)),
        .next_release_valid(downstream && consumer_release_valid),.next_release_ready(normal_release_ready),
        .next_size_request(size_port_request),.next_size_response(size_port_response),.next_size_out_origin(bank_origin),
        .post_cfg_valid(phase==PostOffer && post_cfg_permitted && !stop_new),.post_cfg_ready,.post_cfg_tag_base(saved.target_tag_base),
        .post_cfg_raw_frame_base(saved.target_raw_base),.post_cfg_raw_frame_bytes(saved.target_raw_bytes),
        .post_cfg_metadata_base(saved.target_metadata_base),.post_cfg_metadata_bytes(saved.target_metadata_bytes),
        .post_cfg_gamma_base(saved.gamma_base),.post_cfg_gamma_bytes(saved.gamma_bytes),
        .post_cfg_feature_base(saved.feature_base),.post_cfg_feature_bytes(saved.feature_bytes),
        .post_cfg_gamma_exponent(saved.gamma_exponent),.post_cfg_bundle_id(saved.bundle_id),.*
    );
endmodule
`default_nettype wire
