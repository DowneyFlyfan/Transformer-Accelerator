`timescale 1ns/1ps
// Unqualified frame-stage source. This owns NO C source, metadata store, SRAM,
// merge fabric or compute fabric. Connect its ports to the ONE retained parent,
// physical lease and existing twenty-array fabric. Context is programmed once
// and joined to actual POST cfg/Done handshakes before any FF admission.
module tri_oracle_retained_POST_FF_frame_v4 (
  input logic clk,rst_n,external_cancel_q,
  input logic program_valid,output logic program_ready,
  input tri_oracle_FF_frame_types_v2::frame_t program_frame,
  input logic post_cfg_fire,
  input logic [63:0] post_raw_base,post_raw_bytes,post_metadata_base,post_metadata_bytes,
  input logic post_done_valid,post_done_error,output logic post_done_ready,
  input logic [31:0] post_done_tag_base,input logic [4:0] post_done_layer,
  input logic [15:0] post_done_epoch,input logic [9:0] post_done_count,
  input logic [63:0] post_done_code_base,post_done_feature_base,
  input logic [127:0] post_done_bundle,
  input logic physical_context_owned,parent_fault,backend_selected,backend_quiet,strip_fabric_owned,
  // Observations of the ACTUAL selected fabric reset and external bus owner.
  // Neither may be replaced by a healthy authorization constant.
  input logic physical_compute_rst_n,physical_unowned_response,
  output logic selected,new_grant_permitted,
  output tri_oracle_next_c_types_v1::request_t next_c_request,
  input tri_oracle_next_c_types_v1::response_t next_c_response,
  output tri_oracle_token_size_types::request_t next_size_request,
  input tri_oracle_token_size_types::response_t next_size_response,
  input logic [9:0] next_size_out_origin,
  output logic next_req_valid,next_req_write,next_rsp_ready,next_release_valid,
  output logic [9:0] next_req_word,output logic [63:0] next_req_data,
  input logic next_req_ready,next_rsp_valid,next_rsp_error,next_release_ready,
  input logic [63:0] next_rsp_data,
  output logic req_valid,input logic req_ready,output logic [63:0] req_address,
  output logic [4:0] req_length,input logic rsp_valid,rsp_last,rsp_error,
  input logic [63:0] rsp_data,output logic rsp_ready,
  output logic write_req_valid,input logic write_req_ready,
  output logic [63:0] write_address,output logic [4:0] write_length,
  output logic write_data_valid,input logic write_data_ready,
  output logic [63:0] write_data,output logic [7:0] write_strobe,output logic write_last,
  input logic write_rsp_valid,write_rsp_error,output logic write_rsp_ready,
  output tri_oracle_fabric_owner_types::request_t backend_request,
  input tri_oracle_fabric_owner_types::response_t backend_response,
  output logic [533:0] strip_request,input logic [111:0] strip_response,
  output logic row_done_valid,row_done_error,input logic row_done_ready,
  output logic [31:0] row_done_tag,output logic [9:0] row_done_rank,
  output logic frame_done_valid,frame_done_error,input logic frame_done_ready,
  output logic [9:0] completed_rows,output logic active,idle,epoch_fault,
  output logic scratch_ACK,raw_ACK,metadata_ACK,output logic [9:0] ACK_rank,
  output wire native_batch_owned
);
  import tri_oracle_FF_frame_types_v2::*;
  typedef enum logic [3:0] {Idle,ObservePostCfg,ObservePostDone,AwaitLease,
    OfferFrame,StartBatch,CollectBatch,RunBatch,DropSelection,ReleaseLease,WaitRelease,Stopped} stage_t;
  stage_t state;
  frame_t frame;
  native_cfg_t launch;
  logic poison_q,abort_q,fresh_work,stage_active,lease_required,selected_q,release_offer;
  logic cfg_seen,post_seen,query_offer,query_owned,query_complete;
  logic [9:0] roots_seen;
  logic [19:0] multiplicity;
  logic adapter_cfg_offer,consumer_frame_offer;
  logic n_cfg_offer,p_cfg_offer,n_started,p_started,n_done_seen,p_done_seen;
  logic n_done_success,p_done_success;
  // Both registers are driven by the actual native cfg/Done handshakes.
  assign native_batch_owned=n_started && !n_done_seen;
  logic [9:0] batch_start;
  logic [4:0] batch_tokens;
  logic post_cfg_bad,post_done_bad,root_bad,independent_fault,stage_bad;
  logic a_cfg_ready,a_root_ready,a_batch_valid,a_batch_ready,a_fault,a_idle,a_port_idle;
  batch_t a_batch,c_batch;
  frame_t c_frame;
  logic c_frame_ready,c_batch_ready,c_launch,c_launch_ready,c_fault,c_abort,c_independent,c_active;
  logic c_batch_done,c_batch_error,c_batch_ready_done,c_native_drained;
  logic c_cfg,c_demand,c_retire,c_out_ready,c_selected;
  logic [9:0] c_rank,c_root;
  logic c_out_fire;
  native_cfg_t c_launch_context;
  logic p_cfg_ready,p_done,p_done_ready,p_error,p_fault,p_active,p_port_idle,p_strip_quiet,p_idle;
  logic [31:0] p_tag;
  logic [11:0] p_groups;
  logic [19:0] p_strips;
  logic [6:0] p_masks;
  logic mask_valid,mask_ready,mask_last;
  logic [31:0] mask_tag;
  logic [15:0] mask_start;
  logic [6:0] mask_count;
  logic [1279:0] mask_bits;
  logic n_cfg_ready,n_valid,n_ready,n_last,n_done,n_done_ready,n_error;
  logic [31:0] n_tag,n_done_tag;
  logic [3:0] n_token;
  logic [15:0] n_start;
  logic [7:0] n_count;
  logic [5119:0] n_data;
  logic n_done_fire;
  logic [2:0] rd_valid,rd_ready,rd_rsp_valid,rd_rsp_ready,rd_last,rd_error;
  logic [2:0][63:0] rd_address,rd_data;
  logic [2:0][4:0] rd_length;
  logic [1:0] wr_valid,wr_ready,wr_data_valid,wr_data_ready,wr_last,wr_ACK,wr_ACK_error,wr_ACK_ready;
  logic [1:0][63:0] wr_address,wr_data;
  logic [1:0][4:0] wr_length;
  logic [1:0][7:0] wr_strobe;
  logic rd_fault,wr_fault,rd_unowned,wr_unowned,rd_quiet,wr_quiet;
  logic consumer_done_fire,completion_ACK_seen;
  logic [7:0] poison_inputs;
  tri_oracle_attention_tensor437 unused_attention();
  tri_oracle_wac_softmax_types::request_t no_softmax;
  assign {unused_attention.cfg_valid,unused_attention.cfg_tag,unused_attention.cfg_activation_stride,
    unused_attention.cfg_tokens,unused_attention.cfg_feature_words,unused_attention.cfg_dense_rows,
    unused_attention.cfg_count,unused_attention.cfg_channels,unused_attention.cfg_keep,
    unused_attention.cfg_activation_base,unused_attention.cfg_weight_base,
    unused_attention.out_ready,unused_attention.done_ready}='0;
  assign no_softmax='0;

  // Pure producer projections: only saved/registered state or independent
  // native/RAW endpoints. No Parent C/Size response is read by these blocks.
  always_comb begin
    n_done_ready=n_started && !n_done_seen;
    n_done_fire=n_done===1'b1 && n_done_ready;
    p_done_ready=p_started && !p_done_seen && p_port_idle && p_strip_quiet;
    next_release_valid=(rst_n===1'b1) && release_offer;
  end
  always_comb begin
    independent_fault=rd_fault || wr_fault || c_independent ||
      (selected_q && physical_compute_rst_n!==1'b1) || (physical_unowned_response!==1'b0) ||
      (n_started && !n_done_seen && backend_request.rst_n!==1'b1);
    new_grant_permitted=(rst_n===1'b1) && !poison_q && external_cancel_q===1'b0 && !independent_fault;
  end
  always_comb begin : atomic_next_c_request_builder
    tri_oracle_next_c_types_v1::request_t q;
    q='0;q.selected=selected_q;q.abort_valid=abort_q;
    q.cfg_valid=c_cfg;q.cfg_new_image=0;
    q.cfg_tag_base=frame.common.target_tag_base;q.cfg_layer=frame.common.target_layer;
    q.cfg_epoch=frame.common.target_epoch;q.cfg_image_start=frame.common.image_start;
    q.cfg_input_rows=frame.common.target_count;
    q.cfg_raw_frame_base=frame.common.target_raw_base;q.cfg_raw_frame_bytes=frame.common.target_raw_bytes;
    q.cfg_metadata_base=frame.common.target_metadata_base;q.cfg_metadata_bytes=frame.common.target_metadata_bytes;
    q.cfg_gamma_base=frame.common.target_gamma_base;q.cfg_gamma_bytes=frame.common.target_gamma_bytes;
    q.cfg_gamma_exponent=frame.common.target_gamma_exponent;
    q.row_request_valid=c_demand;q.row_request_original_root=c_root;
    q.row_request_input_rank=c_rank;q.row_request_tag=frame.common.target_tag_base+32'(c_rank);
    q.row_request_layer=frame.common.target_layer;q.row_request_epoch=frame.common.target_epoch;
    q.out_ready=c_out_ready;q.retire_valid=c_retire;
    next_c_request=q;
  end
  always_comb begin : atomic_next_size_request_builder
    tri_oracle_token_size_types::request_t q;
    q='0;
    q.query_valid=query_offer;
    q.query_position=10'd575;
    q.out_ready=query_owned && a_root_ready;
    next_size_request=q;
  end
  always_comb begin
    stage_active=state!=Idle && state!=Stopped;active=stage_active;
    lease_required=selected_q || release_offer;
    idle=rst_n===1'b1 && state==Idle && !poison_q && !selected_q && !release_offer;
    program_ready=rst_n===1'b1 && state==Idle && !poison_q && external_cancel_q===1'b0 && !simulation_unknown(^{program_valid,program_frame});
    post_cfg_bad=simulation_unknown(^{post_raw_base,post_raw_bytes,post_metadata_base,post_metadata_bytes}) ||
      post_raw_base!=frame.common.raw_base || post_raw_bytes!=frame.common.raw_bytes ||
      post_metadata_base!=frame.common.metadata_base || post_metadata_bytes!=frame.common.metadata_bytes;
    post_done_bad=simulation_unknown(^{post_done_error,post_done_tag_base,post_done_layer,post_done_epoch,
      post_done_count,post_done_code_base,post_done_feature_base,post_done_bundle}) || post_done_error!==1'b0 ||
      post_done_tag_base!=frame.common.source_tag || post_done_layer!=frame.common.source_layer ||
      post_done_epoch!=frame.common.source_epoch || post_done_count!=frame.common.kept_count ||
      post_done_code_base!=frame.post_code_base || post_done_feature_base!=frame.post_feature_base ||
      post_done_bundle!=frame.common.bundle;
    // Acknowledge the genuine held POST terminal; do not fabricate a handoff.
    post_done_ready=rst_n===1'b1 && state==ObservePostDone && cfg_seen && !poison_q &&
      external_cancel_q===1'b0 && !post_done_bad;
    selected=selected_q;
    root_bad=query_owned && next_size_response.out_valid===1'b1 &&
      (simulation_unknown(^{next_size_response,next_size_out_origin}) || next_size_response.error!==1'b0 ||
       next_size_response.out_count==0 || roots_seen>=frame.common.kept_count ||
       next_size_response.out_last!=(roots_seen+1==frame.common.kept_count) ||
       (next_size_response.out_last && multiplicity+20'(next_size_response.out_count)!=576));
    stage_bad=(state==Idle && program_valid!==1'b0 && simulation_unknown(^{program_valid,program_frame})) ||
      (stage_active && simulation_unknown(^{post_cfg_fire,post_done_valid,backend_selected,backend_quiet,strip_fabric_owned})) ||
      (state==ObservePostCfg && post_cfg_fire===1'b1 && post_cfg_bad) ||
      (state==ObservePostDone && post_done_valid===1'b1 && post_done_bad) || root_bad ||
      (state==AwaitLease && simulation_unknown(^{next_c_response.row_source_error,next_c_response.idle,
        next_c_response.producer_idle,next_c_response.port_idle,next_c_response.accepted_rows,next_c_response.completed_rows,
        next_c_response.out_valid,next_c_response.read_request_valid,next_c_response.read_response_valid})) ||
      (query_offer && simulation_unknown(^next_size_response.query_ready)) ||
      (query_owned && simulation_unknown(^next_size_response.out_valid)) ||
      (n_cfg_offer && simulation_unknown(^n_cfg_ready)) || (p_cfg_offer && simulation_unknown(^p_cfg_ready)) ||
      (n_done_fire && (n_error!==1'b0 || n_done_tag!=launch.tag)) ||
      (p_done && p_done_ready && (p_error!==1'b0 || p_tag!=launch.tag ||
        p_groups!=12'(176*int'(launch.tokens)) || p_strips!=20'(45056*int'(launch.tokens)) || p_masks!=71)) ||
      (selected_q && (backend_selected!==1'b1 || strip_fabric_owned!==1'b1 || physical_compute_rst_n!==1'b1)) ||
      (physical_unowned_response!==1'b0) ||
      (n_started && !n_done_seen && backend_request.rst_n!==1'b1);
    // The immediate return fence has NO parent response/ready/status/fault input.
    // Frontend/parent failures return through poison_q, never a combinational
    // abort/fault/valid cycle. RAW bridge faults are independent physical inputs.
    poison_inputs={1'b0,stage_bad,rd_fault,wr_fault,a_fault,p_fault,c_fault,(parent_fault!==1'b0)};
    epoch_fault=poison_q || independent_fault;
    c_launch_ready=(state==CollectBatch) && !n_cfg_offer && !p_cfg_offer && !n_started && !p_started && fresh_work;
    c_batch_ready_done=state==RunBatch && n_done_seen && p_done_seen && n_done_success && p_done_success &&
      rd_quiet && wr_quiet && p_port_idle && p_strip_quiet && !poison_q;
    a_batch_ready=c_batch_ready;
    c_out_fire=(next_c_response.out_valid===1'b1) && c_out_ready;
    consumer_done_fire=frame_done_valid===1'b1 && frame_done_ready===1'b1;

  end
  tri_oracle_FF_registered_poison_v1 #(.FaultBits(8)) poison(
    .clk,.rst_n,.active(lease_required),.owner_held(physical_context_owned),.external_cancel_q,
    .fault_observations(poison_inputs),.poison_q,.abort_registered(abort_q),.fresh_work_permitted(fresh_work));

  tri_oracle_row_unit_batch_adapter_v2 adapter(
    .clk,.rst_n,.abort_valid(abort_q),.owner_held(physical_context_owned),
    .cfg_valid(adapter_cfg_offer),.cfg_ready(a_cfg_ready),.cfg_frame(frame),
    .cfg_batch_start(batch_start),.cfg_batch_tokens(batch_tokens),.cfg_batch_tag(frame.common.source_tag+32'(batch_start)),
    .root_valid(query_owned && next_size_response.out_valid),.root_last(next_size_response.out_last),
    .root_origin(next_size_out_origin),.root_count(next_size_response.out_count),.root_ready(a_root_ready),
    .next_req_valid,.next_req_write,.next_req_ready,.next_req_word,.next_req_data,
    .next_rsp_valid,.next_rsp_error,.next_rsp_data,.next_rsp_ready,
    .batch_valid(a_batch_valid),.batch_ready(a_batch_ready),.batch_context(a_batch),
    .epoch_fault(a_fault),.idle(a_idle),.port_idle(a_port_idle));
  tri_oracle_post_feature_prediction_batch_v1 predictor(
    .clk,.rst_n,.abort_valid(abort_q),.owner_held(physical_context_owned),.strip_fabric_owned,
    .cfg_valid(p_cfg_offer),.cfg_ready(p_cfg_ready),.cfg_archive_committed(post_seen),.cfg_frame(frame),.cfg_batch(c_batch),
    .req_valid(rd_valid[2]),.req_ready(rd_ready[2]),.req_address(rd_address[2]),.req_length(rd_length[2]),
    .rsp_valid(rd_rsp_valid[2]),.rsp_ready(rd_rsp_ready[2]),.rsp_last(rd_last[2]),.rsp_error(rd_error[2]),.rsp_data(rd_data[2]),
    .strip_request,.strip_response,.mask_valid,.mask_ready,.mask_last,.mask_tag,.mask_start,.mask_count,.mask_bits,
    .done_valid(p_done),.done_ready(p_done_ready),.done_error(p_error),.done_tag(p_tag),
    .completed_groups(p_groups),.accepted_strips(p_strips),.accepted_masks(p_masks),
    .epoch_fault(p_fault),.active(p_active),.port_idle(p_port_idle),.strip_quiet(p_strip_quiet),.idle(p_idle));
  tri_oracle_external_row_frame native_frame(
    .clk,.rst_n,.cfg_valid(n_cfg_offer),.cfg_ready(n_cfg_ready),
    .cfg_row_enable(launch.row_enable),.cfg_correction_enable(launch.correction_enable),.cfg_row_units_base(launch.row_units_base),
    .cfg_tag(launch.tag),.cfg_tokens(launch.tokens),.cfg_input_features(launch.input_features),
    .cfg_intermediate_features(launch.intermediate_features),.cfg_output_features(launch.output_features),
    .cfg_activation_base(launch.activation_base),.cfg_gate_base(launch.gate_base),.cfg_up_base(launch.up_base),
    .cfg_down_base(launch.down_base),.cfg_intermediate_base(launch.intermediate_base),.cfg_activation_stride(launch.activation_stride),
    .cfg_gate_shifts(launch.gate_shifts),.cfg_up_shifts(launch.up_shifts),.cfg_down_shifts(launch.down_shifts),
    .mask_valid,.mask_ready,.mask_last,.mask_tag,.mask_start,.mask_count,.mask_bits,
    .out_valid(n_valid),.out_ready(n_ready),.out_tag(n_tag),.out_token(n_token),.out_start(n_start),.out_count(n_count),.out_last(n_last),.out_data(n_data),
    .done_valid(n_done),.done_ready(n_done_ready),.done_error(n_error),.done_tag(n_done_tag),
    .req_valid(rd_valid[1]),.req_ready(rd_ready[1]),.req_address(rd_address[1]),.req_length(rd_length[1]),
    .rsp_valid(rd_rsp_valid[1]),.rsp_ready(rd_rsp_ready[1]),.rsp_last(rd_last[1]),.rsp_error(rd_error[1]),.rsp_data(rd_data[1]),
    .wr_req_valid(wr_valid[1]),.wr_req_ready(wr_ready[1]),.wr_address(wr_address[1]),.wr_length(wr_length[1]),
    .wr_data_valid(wr_data_valid[1]),.wr_data_ready(wr_data_ready[1]),.wr_data(wr_data[1]),.wr_strobe(wr_strobe[1]),.wr_data_last(wr_last[1]),
    .wr_rsp_valid(wr_ACK[1]),.wr_rsp_error(wr_ACK_error[1]),.wr_rsp_ready(wr_ACK_ready[1]),
    .attention_enable(1'b0),.attention(unused_attention),.softmax_request(no_softmax),.backend_request,.backend_response);
  tri_oracle_raw32_residual_commit_frame_v4 consumer(
    .clk,.rst_n,.external_cancel_q(abort_q),.owner_held(physical_context_owned),.parent_fault,
    .correction_enable_cfg(frame.correction_enable),
    .frame_valid(consumer_frame_offer),.frame_ready(c_frame_ready),.frame_context(frame),.held_frame(c_frame),
    .batch_valid(a_batch_valid),.batch_ready(c_batch_ready),.batch_context(a_batch),.held_batch(c_batch),
    .batch_launch_valid(c_launch),.batch_launch_ready(c_launch_ready),.batch_launch_context(c_launch_context),
    .in_valid(n_valid),.in_ready(n_ready),.in_tag(n_tag),.in_token(n_token),.in_start(n_start),.in_count(n_count),.in_last(n_last),.in_data(n_data),
    .native_done_fire(n_done_fire),.native_done_error(n_error),.native_done_tag(n_done_tag),
    .req_valid(rd_valid[0]),.req_ready(rd_ready[0]),.req_address(rd_address[0]),.req_length(rd_length[0]),
    .rsp_valid(rd_rsp_valid[0]),.rsp_ready(rd_rsp_ready[0]),.rsp_last(rd_last[0]),.rsp_error(rd_error[0]),.rsp_data(rd_data[0]),
    .physical_unowned_response(rd_unowned || wr_unowned),
    .write_req_valid(wr_valid[0]),.write_req_ready(wr_ready[0]),.write_address(wr_address[0]),.write_length(wr_length[0]),
    .write_data_valid(wr_data_valid[0]),.write_data_ready(wr_data_ready[0]),.write_data(wr_data[0]),.write_strobe(wr_strobe[0]),.write_last(wr_last[0]),
    .write_rsp_valid(wr_ACK[0]),.write_rsp_error(wr_ACK_error[0]),.write_rsp_ready(wr_ACK_ready[0]),
    .c_read_selected(c_selected),.c_cfg_valid(c_cfg),.c_demand_valid(c_demand),.c_retire_valid(c_retire),.c_output_ready(c_out_ready),
    .c_demand_rank(c_rank),.c_demand_root(c_root),.c_cfg_ready(next_c_response.cfg_ready),.c_demand_ready(next_c_response.row_request_ready),.c_retire_ready(next_c_response.retire_ready),
    .c_fault(next_c_response.row_source_error),.c_producer_idle(next_c_response.producer_idle),.c_port_idle(next_c_response.port_idle),.c_idle(next_c_response.idle),
    .c_accepted_rows(next_c_response.accepted_rows),.c_completed_rows(next_c_response.completed_rows),
    .c_output_valid(next_c_response.out_valid),.c_read_request_valid(next_c_response.read_request_valid),.c_read_response_valid(next_c_response.read_response_valid),
    .c_output_fire(c_out_fire),.c_output_last(next_c_response.out_last),.c_output_error(next_c_response.out_error),
    .c_output_tag(next_c_response.out_tag),.c_output_index(next_c_response.out_index),.c_output_count(next_c_response.out_count),
    .row_done_valid,.row_done_error,.row_done_ready,.row_done_tag,.row_done_rank,
    .batch_done_valid(c_batch_done),.batch_done_error(c_batch_error),.batch_done_ready(c_batch_ready_done),
    .frame_done_valid,.frame_done_error,.frame_done_ready,.completed_rows,.active(c_active),.epoch_fault(c_fault),.abort_registered(c_abort),
    .native_input_drained(c_native_drained),.independent_admission_fault(c_independent),.scratch_ACK,.raw_ACK,.metadata_ACK,.ACK_rank);
  tri_oracle_FF_owned_read_v1 #(.Clients(3)) read_owner(
    .clk,.rst_n,.fresh_permitted(new_grant_permitted),.client_valid(rd_valid),.client_ready(rd_ready),.client_address(rd_address),.client_length(rd_length),
    .client_rsp_valid(rd_rsp_valid),.client_rsp_ready(rd_rsp_ready),.client_rsp_last(rd_last),.client_rsp_error(rd_error),.client_rsp_data(rd_data),
    .req_valid,.req_ready,.req_address,.req_length,.rsp_valid,.rsp_last,.rsp_error,.rsp_data,.rsp_ready,.fault(rd_fault),.unowned_response(rd_unowned),.quiet(rd_quiet));
  tri_oracle_FF_owned_write_v1 #(.Clients(2)) write_owner(
    .clk,.rst_n,.fresh_permitted(new_grant_permitted),.client_valid(wr_valid),.client_ready(wr_ready),.client_address(wr_address),.client_length(wr_length),
    .client_data_valid(wr_data_valid),.client_data_ready(wr_data_ready),.client_data(wr_data),.client_strobe(wr_strobe),.client_last(wr_last),
    .client_ACK_valid(wr_ACK),.client_ACK_error(wr_ACK_error),.client_ACK_ready(wr_ACK_ready),
    .req_valid(write_req_valid),.req_ready(write_req_ready),.address(write_address),.length(write_length),
    .data_valid(write_data_valid),.data_ready(write_data_ready),.data(write_data),.strobe(write_strobe),.last(write_last),
    .ACK_valid(write_rsp_valid),.ACK_error(write_rsp_error),.ACK_ready(write_rsp_ready),.fault(wr_fault),.unowned_response(wr_unowned),.quiet(wr_quiet));

  always_ff @(posedge clk or negedge rst_n)begin
    if(!rst_n)begin
      state<=Idle;frame<='0;launch<='0;selected_q<=0;release_offer<=0;cfg_seen<=0;post_seen<=0;completion_ACK_seen<=0;
      query_offer<=0;query_owned<=0;query_complete<=0;roots_seen<=0;multiplicity<=0;
      adapter_cfg_offer<=0;consumer_frame_offer<=0;batch_start<=0;batch_tokens<=0;
      n_cfg_offer<=0;p_cfg_offer<=0;n_started<=0;p_started<=0;n_done_seen<=0;p_done_seen<=0;n_done_success<=0;p_done_success<=0;
    end else begin
      // Every exposed offer is cleared ONLY by its corresponding known ACK.
      if(adapter_cfg_offer && a_cfg_ready===1'b1)adapter_cfg_offer<=0;
      if(consumer_frame_offer && c_frame_ready===1'b1)consumer_frame_offer<=0;
      if(n_cfg_offer && n_cfg_ready===1'b1)begin n_cfg_offer<=0;n_started<=1;end
      if(p_cfg_offer && p_cfg_ready===1'b1)begin p_cfg_offer<=0;p_started<=1;end
      if(n_done_fire)begin n_done_seen<=1;n_done_success<=n_error===1'b0 && n_done_tag==launch.tag;end
      if(p_done && p_done_ready)begin p_done_seen<=1;p_done_success<=p_error===1'b0 && p_tag==launch.tag;end
      if(query_offer && next_size_response.query_ready===1'b1)begin query_offer<=0;query_owned<=1;end
      if(query_owned && next_size_response.out_valid===1'b1 && a_root_ready===1'b1)begin
        roots_seen<=roots_seen+1'b1;multiplicity<=multiplicity+20'(next_size_response.out_count);
        if(next_size_response.out_last===1'b1)begin query_owned<=0;query_complete<=1;end
      end
      // Receipt survives removal of the child's held Done. Quiescence may
      // legitimately arrive later; the ACK must not be lost or fabricated again.
      if(consumer_done_fire && frame_done_error===1'b0)completion_ACK_seen<=1;
      if(release_offer && next_release_ready===1'b1)begin release_offer<=0;state<=WaitRelease;end
      if(fresh_work)begin
        case(state)
          Idle:if(program_valid===1'b1 && program_ready)begin frame<=program_frame;cfg_seen<=0;post_seen<=0;completion_ACK_seen<=0;state<=ObservePostCfg;end
          ObservePostCfg:if(post_cfg_fire===1'b1 && !post_cfg_bad)begin cfg_seen<=1;state<=ObservePostDone;end
          ObservePostDone:if(post_done_valid===1'b1 && post_done_ready)begin post_seen<=1;state<=AwaitLease;end
          AwaitLease:if(physical_context_owned===1'b1 && backend_selected===1'b1 && backend_quiet===1'b1 && strip_fabric_owned===1'b1 &&
            parent_fault===1'b0 && next_c_response.idle===1'b1 && next_c_response.producer_idle===1'b1 && next_c_response.port_idle===1'b1 &&
            next_c_response.read_request_valid===1'b0 && next_c_response.read_response_valid===1'b0 && next_c_response.out_valid===1'b0 &&
            next_c_response.accepted_rows==frame.common.kept_count && next_c_response.completed_rows==frame.common.kept_count)begin
              selected_q<=1;consumer_frame_offer<=1;state<=OfferFrame;
            end
          OfferFrame:if(consumer_frame_offer && c_frame_ready===1'b1)begin
            batch_start<=0;batch_tokens<=frame.common.kept_count>16 ? 16:5'(frame.common.kept_count);
            query_offer<=1;roots_seen<=0;multiplicity<=0;query_complete<=0;adapter_cfg_offer<=1;state<=StartBatch;
          end
          StartBatch:if(adapter_cfg_offer && a_cfg_ready===1'b1)state<=CollectBatch;
          CollectBatch:if(c_launch && c_launch_ready)begin
            launch<=c_launch_context;n_cfg_offer<=1;p_cfg_offer<=1;n_started<=0;p_started<=0;
            n_done_seen<=0;p_done_seen<=0;n_done_success<=0;p_done_success<=0;state<=RunBatch;
          end
          RunBatch:if(c_batch_done && c_batch_ready_done && !c_batch_error)begin
            n_started<=0;p_started<=0;
            if(completed_rows<frame.common.kept_count)begin
              batch_start<=completed_rows;batch_tokens<=frame.common.kept_count-completed_rows>16 ? 16:5'(frame.common.kept_count-completed_rows);
              adapter_cfg_offer<=1;state<=StartBatch;
            end
          end
          default:begin end
        endcase
        // Full-count retirement is performed by the actual C source before
        // consumer Done. Its ACK starts lease release; no new frame can enter
        // until the actual physical owner disappears. This is not full-model
        // retirement or a claim about any later layer.
        if(completion_ACK_seen && state==RunBatch && completed_rows==frame.common.kept_count && query_complete &&
          roots_seen==frame.common.kept_count && multiplicity==576 && next_c_response.idle===1'b1 &&
          next_c_response.accepted_rows==frame.common.kept_count && next_c_response.completed_rows==frame.common.kept_count &&
          rd_quiet && wr_quiet && p_idle && a_idle && backend_quiet===1'b1)begin selected_q<=0;state<=DropSelection;end
        if(state==DropSelection && next_c_response.idle===1'b1 && backend_quiet===1'b1 && rd_quiet && wr_quiet)begin release_offer<=1;state<=ReleaseLease;end
        if(state==WaitRelease && physical_context_owned===1'b0)state<=Idle;
      end
      // Poison never cancels a held offer, fabricates Done, clears a lease, or
      // creates fresh work. Recovery requires the real coupled epoch reset.
    end
  end
endmodule
