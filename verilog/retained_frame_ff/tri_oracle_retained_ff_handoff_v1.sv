`timescale 1ns/1ps
`default_nettype none
// Attach once to the real retained parent, outside its shared normalizer. The
// parent keeps its scalar read port when FF owns the array: next-C reads use
// that port concurrently with FF's own reads. No second fabric or store exists.
module tri_oracle_retained_ff_handoff_v1 (
  input logic clk,rst_n,cancel,parent_fault,
  input logic program_valid,output logic program_ready,
  input tri_oracle_FF_frame_types_v2::frame_t program_frame,
  output logic post_cfg_permitted,input logic post_cfg_pending,post_cfg_fire,
  input logic [63:0] post_raw_base,post_raw_bytes,post_metadata_base,post_metadata_bytes,
  input logic post_done_valid,post_done_error,output logic post_done_ready,
  input logic [31:0] post_done_tag_base,input logic [4:0] post_done_layer,
  input logic [15:0] post_done_epoch,input logic [9:0] post_done_count,
  input logic [63:0] post_done_code_base,post_done_feature_base,
  input logic [127:0] post_done_bundle,
  // Cache, QKV weights and optional text source/destination leases at POST cfg.
  input logic [3:0][63:0] retained_base,retained_bytes,
  input logic store_context_owned,store_release_valid,store_release_ready,
  input logic parent_engines_idle,physical_compute_rst_n,physical_aux_unowned_response,
  output logic ff_owner,new_grant_permitted,epoch_fault,
  output tri_oracle_next_c_types_v1::request_t next_c_request,
  input tri_oracle_next_c_types_v1::response_t next_c_response,
  output tri_oracle_token_size_types::request_t next_size_request,
  input tri_oracle_token_size_types::response_t next_size_response,
  input logic [9:0] next_size_out_origin,
  output logic next_req_valid,next_req_write,next_rsp_ready,next_release_valid,
  output logic [9:0] next_req_word,output logic [63:0] next_req_data,
  input logic next_req_ready,next_rsp_valid,next_rsp_error,next_release_ready,
  input logic [63:0] next_rsp_data,
  input tri_oracle_fabric_owner_types::request_t parent_backend_request,
  output tri_oracle_fabric_owner_types::response_t parent_backend_response,
  output tri_oracle_fabric_owner_types::request_t fabric_request,
  input tri_oracle_fabric_owner_types::response_t fabric_response,
  input logic [533:0] parent_strip_request,output logic [111:0] parent_strip_response,
  output logic [533:0] physical_strip_request,input logic [111:0] physical_strip_response,
  input logic parent_read_valid,output logic parent_read_ready,input logic [63:0] parent_read_address,
  input logic [4:0] parent_read_length,output logic parent_rsp_valid,parent_rsp_last,parent_rsp_error,
  output logic [63:0] parent_rsp_data,input logic parent_rsp_ready,
  output logic read_valid,input logic read_ready,output logic [63:0] read_address,output logic [4:0] read_length,
  input logic read_rsp_valid,read_rsp_last,read_rsp_error,input logic [63:0] read_rsp_data,output logic read_rsp_ready,
  input logic parent_write_valid,output logic parent_write_ready,input logic [63:0] parent_write_address,
  input logic [4:0] parent_write_length,input logic parent_data_valid,parent_last,output logic parent_data_ready,
  input logic [63:0] parent_data,input logic [7:0] parent_strobe,
  output logic parent_ack_valid,parent_ack_error,input logic parent_ack_ready,
  output logic write_valid,input logic write_ready,output logic [63:0] write_address,output logic [4:0] write_length,
  output logic data_valid,data_last,input logic data_ready,output logic [63:0] data,output logic [7:0] strobe,
  input logic ack_valid,ack_error,output logic ack_ready,
  output logic row_done_valid,row_done_error,input logic row_done_ready,
  output logic [31:0] row_done_tag,output logic [9:0] row_done_rank,
  output logic frame_done_valid,frame_done_error,input logic frame_done_ready,
  output logic [9:0] completed_rows,output logic active,idle,
  output logic scratch_ACK,raw_ACK,metadata_ACK,output logic [9:0] ACK_rank
);
  logic armed,cfg_seen,release_seen,locked,stage_ready,stage_post_ready,stage_fault;
  logic stage_new_grant,read_fault,write_fault,read_unowned,write_unowned,read_quiet,write_quiet;
  logic native_owned,backend_quiet,boundary_quiet,guard_bad,scratch_bad;
  logic [3:0][63:0] write_base,write_bytes;
  logic [3:0][64:0] write_end,retained_end;
  wire [9:0] max_batch_tokens=program_frame.common.kept_count>16 ? 10'd16 : program_frame.common.kept_count;
  logic ff_read_valid,ff_read_ready,ff_rsp_valid,ff_rsp_last,ff_rsp_error,ff_rsp_ready;
  logic [63:0] ff_read_address,ff_rsp_data,ff_write_address,ff_data;
  logic [4:0] ff_read_length,ff_write_length;
  logic ff_write_valid,ff_write_ready,ff_data_valid,ff_data_ready,ff_last,ff_ack_valid,ff_ack_error,ff_ack_ready;
  logic [7:0] ff_strobe;
  logic [533:0] ff_strip;
  logic [111:0] ff_strip_response;
  tri_oracle_fabric_owner_types::request_t ff_backend;
  tri_oracle_fabric_owner_types::response_t ff_response;
  // Program writes are held from the admitted frame, independent of later
  // programmer pin changes. Optional text leases have an extent of zero.
  always_ff @(posedge clk) if(program_valid && program_ready) begin
    write_base<={program_frame.intermediate_base,program_frame.common.down_scratch_base,
                 program_frame.common.target_raw_base,program_frame.common.target_metadata_base};
    write_bytes<={program_frame.intermediate_bytes,program_frame.common.down_scratch_bytes,
                  program_frame.common.target_raw_bytes,program_frame.common.target_metadata_bytes};
    scratch_bad<=program_frame.common.kept_count==0 || program_frame.common.kept_count>576 ||
      program_frame.common.down_scratch_bytes<64'(max_batch_tokens)*64'd8192 ||
      program_frame.intermediate_bytes<64'(max_batch_tokens)*(program_frame.correction_enable ? 64'd11264 : 64'd5632);
  end
  always_comb begin
    guard_bad=scratch_bad || retained_bytes[0]==0 || retained_bytes[1]==0;
    for(int i=0;i<4;i++)begin
      write_end[i]={1'b0,write_base[i]}+{1'b0,write_bytes[i]}-1'b1;
      retained_end[i]={1'b0,retained_base[i]}+{1'b0,retained_bytes[i]}-1'b1;
      if(write_bytes[i]==0 || write_end[i][64] || (retained_bytes[i]!=0 && retained_end[i][64]))guard_bad=1;
    end
    for(int i=0;i<4;i++)
      for(int j=0;j<4;j++)
        if(retained_bytes[j]!=0 && {1'b0,write_base[i]}<=retained_end[j] &&
           {1'b0,retained_base[j]}<=write_end[i])guard_bad=1;
    // synthesis translate_off
    if($isunknown({scratch_bad,retained_base,retained_bytes,write_base,write_bytes}))guard_bad=1;
    // synthesis translate_on
  end
  assign program_ready=stage_ready && !armed && !cfg_seen && !ff_owner && !epoch_fault;
  assign post_cfg_permitted=armed && !cfg_seen && !epoch_fault && guard_bad===1'b0;
  assign backend_quiet=!native_owned && !fabric_request.load_valid && !fabric_request.cmd_valid &&
                       fabric_response.out_valid=='0;
  assign boundary_quiet=parent_engines_idle && backend_quiet && read_quiet && write_quiet &&
                        !parent_read_valid && !parent_write_valid && !parent_data_valid &&
                        physical_compute_rst_n && physical_strip_request=='0;
  assign post_done_ready=cfg_seen && !ff_owner && !epoch_fault && boundary_quiet && stage_post_ready;
  assign epoch_fault=locked || stage_fault || parent_fault || read_fault || write_fault;
  assign new_grant_permitted=stage_new_grant && !locked && !parent_fault;
  always_ff @(posedge clk or negedge rst_n) begin
    if(!rst_n)begin armed<=0;cfg_seen<=0;ff_owner<=0;release_seen<=0;locked<=0;end
    else begin
      if(program_valid && program_ready)armed<=1;
      if(post_cfg_fire)begin
        if(post_cfg_permitted!==1'b1)locked<=1;
        else begin armed<=0;cfg_seen<=1;end
      end
      if(armed && post_cfg_pending && guard_bad!==1'b0)locked<=1;
      if((cancel && (armed || cfg_seen || ff_owner)) || parent_fault || read_fault || write_fault || stage_fault)
        locked<=1;
      if(post_done_valid && post_done_ready)begin
        if(store_context_owned!==1'b1 || post_done_error!==1'b0)locked<=1;
        else ff_owner<=1;
      end
      if(ff_owner && next_release_valid && next_release_ready)release_seen<=1;
      if(ff_owner && store_release_valid && store_release_ready)begin
        if((release_seen || (next_release_valid && next_release_ready)) && read_quiet && write_quiet &&
           backend_quiet && !epoch_fault)begin
          ff_owner<=0;cfg_seen<=0;release_seen<=0;
        end else locked<=1;
      end
    end
  end
  tri_oracle_fabric_owner_mux backend_mux(.rst_n,.projection_owned(ff_owner),
    .attention_request(parent_backend_request),.projection_request(ff_backend),.fabric_request,.fabric_response,
    .attention_response(parent_backend_response),.projection_response(ff_response));
  assign physical_strip_request=ff_owner ? ff_strip : parent_strip_request;
  assign ff_strip_response=ff_owner ? physical_strip_response : '0;
  assign parent_strip_response=ff_owner ? '0 : physical_strip_response;

  tri_oracle_FF_owned_read_v1 #(.Clients(2)) reads(.clk,.rst_n,.fresh_permitted(!epoch_fault),
    .client_valid({ff_read_valid && ff_owner,parent_read_valid}),.client_ready({ff_read_ready,parent_read_ready}),
    .client_address({ff_read_address,parent_read_address}),.client_length({ff_read_length,parent_read_length}),
    .client_rsp_valid({ff_rsp_valid,parent_rsp_valid}),.client_rsp_ready({ff_rsp_ready,parent_rsp_ready}),
    .client_rsp_last({ff_rsp_last,parent_rsp_last}),.client_rsp_error({ff_rsp_error,parent_rsp_error}),
    .client_rsp_data({ff_rsp_data,parent_rsp_data}),.req_valid(read_valid),.req_ready(read_ready),
    .req_address(read_address),.req_length(read_length),.rsp_valid(read_rsp_valid),.rsp_last(read_rsp_last),
    .rsp_error(read_rsp_error),.rsp_data(read_rsp_data),.rsp_ready(read_rsp_ready),
    .fault(read_fault),.unowned_response(read_unowned),.quiet(read_quiet));
  tri_oracle_FF_owned_write_v1 #(.Clients(2)) writes(.clk,.rst_n,.fresh_permitted(!epoch_fault),
    .client_valid({ff_write_valid && ff_owner,parent_write_valid}),.client_ready({ff_write_ready,parent_write_ready}),
    .client_address({ff_write_address,parent_write_address}),.client_length({ff_write_length,parent_write_length}),
    .client_data_valid({ff_data_valid,parent_data_valid}),.client_last({ff_last,parent_last}),
    .client_data_ready({ff_data_ready,parent_data_ready}),.client_data({ff_data,parent_data}),.client_strobe({ff_strobe,parent_strobe}),
    .client_ACK_valid({ff_ack_valid,parent_ack_valid}),.client_ACK_error({ff_ack_error,parent_ack_error}),
    .client_ACK_ready({ff_ack_ready,parent_ack_ready}),.req_valid(write_valid),.req_ready(write_ready),
    .address(write_address),.length(write_length),.data_valid,.data_ready,.data,.strobe,.last(data_last),
    .ACK_valid(ack_valid),.ACK_error(ack_error),.ACK_ready(ack_ready),.fault(write_fault),
    .unowned_response(write_unowned),.quiet(write_quiet));
  tri_oracle_retained_POST_FF_frame_v4 stage(.clk,.rst_n,.external_cancel_q(cancel || locked),
    .program_valid(program_valid && !armed && !cfg_seen && !ff_owner && !epoch_fault),.program_ready(stage_ready),.program_frame,
    .post_cfg_fire,.post_raw_base,.post_raw_bytes,.post_metadata_base,.post_metadata_bytes,
    .post_done_valid(post_done_valid && (boundary_quiet || post_done_error)),.post_done_error,
    .post_done_ready(stage_post_ready),.post_done_tag_base,.post_done_layer,.post_done_epoch,.post_done_count,
    .post_done_code_base,.post_done_feature_base,.post_done_bundle,
    .physical_context_owned(store_context_owned),.parent_fault(parent_fault || locked),
    .backend_selected(ff_owner),.backend_quiet,.strip_fabric_owned(ff_owner),.physical_compute_rst_n,
    .physical_unowned_response(read_unowned || write_unowned || physical_aux_unowned_response),
    .selected(),.new_grant_permitted(stage_new_grant),.next_c_request,.next_c_response,
    .next_size_request,.next_size_response,.next_size_out_origin,.next_req_valid,.next_req_write,
    .next_rsp_ready,.next_release_valid,.next_req_word,.next_req_data,.next_req_ready,
    .next_rsp_valid,.next_rsp_error,.next_release_ready,.next_rsp_data,
    .req_valid(ff_read_valid),.req_ready(ff_read_ready),.req_address(ff_read_address),.req_length(ff_read_length),
    .rsp_valid(ff_rsp_valid),.rsp_last(ff_rsp_last),.rsp_error(ff_rsp_error),.rsp_data(ff_rsp_data),.rsp_ready(ff_rsp_ready),
    .write_req_valid(ff_write_valid),.write_req_ready(ff_write_ready),.write_address(ff_write_address),.write_length(ff_write_length),
    .write_data_valid(ff_data_valid),.write_data_ready(ff_data_ready),.write_data(ff_data),.write_strobe(ff_strobe),.write_last(ff_last),
    .write_rsp_valid(ff_ack_valid),.write_rsp_error(ff_ack_error),.write_rsp_ready(ff_ack_ready),
    .backend_request(ff_backend),.backend_response(ff_response),.strip_request(ff_strip),.strip_response(ff_strip_response),
    .row_done_valid,.row_done_error,.row_done_ready,.row_done_tag,.row_done_rank,.frame_done_valid,.frame_done_error,
    .frame_done_ready,.completed_rows,.active,.idle,.epoch_fault(stage_fault),.scratch_ACK,.raw_ACK,.metadata_ACK,
    .ACK_rank,.native_batch_owned(native_owned));
endmodule
`default_nettype wire
