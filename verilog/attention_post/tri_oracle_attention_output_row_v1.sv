`timescale 1ns/1ps
`default_nettype none

// Registered, one-row composition of the verified O projector and RAW writer.
// A genuine successful O Done, full output units and ACKed archive address are
// captured before the RAW child is configured. One scalar read/write port and
// one external physical fabric are used. Caller keeps all allocations immutable
// and the fabric/row lease held until completion; this grants no full POSTframe.
// A late cancelled/unowned, already exposed child cfg is held until actual
// receiver acceptance or coupled reset. It is never withdrawn/fake-ACKed.
module tri_oracle_attention_output_row_v1 (
    input wire logic clk,rst_n,cancel,owner_held,cfg_valid,
    output logic cfg_ready,
    input wire tri_oracle_attention_raw_row_types_v1::job_t cfg_job,
    input wire logic [15:0] cfg_query,
    input wire logic [63:0] cfg_code_base,cfg_code_bytes,cfg_weight_base,cfg_weight_bytes,
    input wire logic [287:0] cfg_weight_units,
    input wire logic spool_done_valid,spool_done_error,
    output logic spool_done_ready,
    input wire logic [31:0] spool_done_tag,
    input wire logic [15:0] spool_done_query,spool_done_epoch,
    input wire logic signed [9:0] spool_done_unit,
    output logic done_valid,done_error,
    input wire logic done_ready,
    output logic [31:0] done_tag,
    output logic [15:0] done_query,done_epoch,
    output logic [9:0] done_rank,done_root,
    output logic [63:0] done_raw_address,done_metadata_address,
    output logic signed [7:0] selected_unit,
    output logic [63:0] selected_epsilon,
    output logic [8:0] raw_ACK_count,
    output logic metadata_ACK,memory_owned,busy,fault,reset_required,
    output logic rd_req_valid,
    input wire logic rd_req_ready,
    output logic [63:0] rd_address,
    output logic [4:0] rd_length,
    input wire logic rd_rsp_valid,rd_last,rd_error,
    output logic rd_rsp_ready,
    input wire logic [63:0] rd_data,
    output logic wr_req_valid,
    input wire logic wr_req_ready,
    output logic [63:0] wr_address,
    output logic [4:0] wr_length,
    output logic wr_data_valid,
    input wire logic wr_data_ready,
    output logic [63:0] wr_data,
    output logic wr_last,wr_rsp_ready,
    input wire logic wr_rsp_valid,wr_error,
    output wire tri_oracle_fabric_owner_types::request_t fabric_request,
    input wire tri_oracle_fabric_owner_types::response_t fabric_response
);
    import tri_oracle_attention_raw_row_types_v1::*;
    typedef enum logic [2:0] {Idle,WaitSpool,Project,RawOffer,RawActive,Done,Poison} state_t;
    state_t state;
    job_t saved,raw_context,completed_O_context;
    logic failed,launched,raw_selected,binding_bad;
    logic [15:0] query;
    logic [63:0] code_base,code_bytes,weight_base,weight_bytes;
    logic [287:0] weight_units;
    logic O_spool_valid,O_spool_ready,O_done_valid,O_done_ready,O_done_error,O_busy,O_fault,O_reset;
    logic [31:0] O_done_tag;
    logic [15:0] O_done_query,O_done_epoch;
    logic [63:0] O_done_base;
    logic [287:0] O_done_units;
    logic raw_cfg_valid,raw_cfg_ready,raw_done_valid,raw_done_ready,raw_done_error,raw_busy,raw_fault,raw_reset,raw_cancel;
    logic [31:0] raw_done_tag;
    logic [9:0] raw_done_rank,raw_done_root;
    logic signed [7:0] raw_selected_unit;
    logic [63:0] raw_epsilon;
    logic [8:0] raw_ACKs;
    logic raw_metadata_ACK;
    logic O_rq,O_rr,O_rs,O_re,O_rl,O_rsp_ready,raw_rq,raw_rr,raw_rs,raw_re,raw_rl,raw_rsp_ready;
    logic [63:0] O_ra,O_rd,raw_ra,raw_rd;
    logic [4:0] O_rlen,raw_rlen;
    logic O_wq,O_wr,O_wv,O_wready,O_wlast,O_ws,O_we,O_wsp_ready;
    logic raw_wq,raw_wr,raw_wv,raw_wready,raw_wlast,raw_ws,raw_we,raw_wsp_ready;
    logic [63:0] O_wa,O_wd,raw_wa,raw_wd;
    logic [4:0] O_wlen,raw_wlen;

    assign cfg_ready=rst_n&&state==Idle&&owner_held===1'b1&&cancel===1'b0;
    assign busy=state!=Idle;assign fault=failed;assign reset_required=failed&&launched;
    assign done_valid=rst_n&&state==Done;assign done_error=failed;
    assign done_rank=saved.raw_rank;assign done_root=saved.original_root;
    assign done_tag=saved.target_tag_base+32'(saved.raw_rank);assign done_query=query;assign done_epoch=saved.target_epoch;
    assign done_raw_address=saved.target_raw_base+(64'(saved.image_start)+64'(saved.raw_rank))*8192;
    assign done_metadata_address=saved.target_metadata_base+64'(saved.raw_rank)*16;
    assign binding_bad=spool_done_tag!==saved.source_tag || spool_done_query!==query ||
        spool_done_epoch!==saved.source_epoch || spool_done_error!==1'b0;
    assign spool_done_ready=rst_n&&state==WaitSpool&&O_spool_ready;
    assign O_spool_valid=state==WaitSpool&&spool_done_valid&&!binding_bad&&!failed&&cancel===1'b0&&owner_held===1'b1;
    assign O_done_ready=rst_n&&state==Project;
    assign raw_cfg_valid=rst_n&&state==RawOffer;
    assign raw_done_ready=rst_n&&state==RawActive;
    assign raw_selected=state==RawOffer||state==RawActive;
    // A held cfg offer is not withdrawn by sticky poison. If external cancel
    // resolves, the real receiver may ACK it, after which sticky poison aborts
    // and drains that accepted child. Persistent refusal requires coupledreset.
    assign raw_cancel=cancel || (state==RawActive&&failed);
    always_comb begin
        completed_O_context=saved;
        completed_O_context.O_base=O_done_base;
        completed_O_context.O_units=O_done_units;
    end

    // Phase is registered and changes only after actual terminal+quiet barriers.
    // Independent scalar projections avoid response-reading packed builders.
    assign rd_req_valid=raw_selected?raw_rq:O_rq;
    assign rd_address=raw_selected?raw_ra:O_ra;assign rd_length=raw_selected?raw_rlen:O_rlen;
    assign rd_rsp_ready=raw_selected?raw_rsp_ready:O_rsp_ready;
    assign O_rr=!raw_selected&&rd_req_ready;assign raw_rr=raw_selected&&rd_req_ready;
    assign O_rs=!raw_selected&&rd_rsp_valid;assign raw_rs=raw_selected&&rd_rsp_valid;
    assign O_rd=rd_data;assign raw_rd=rd_data;assign O_re=rd_error;assign raw_re=rd_error;assign O_rl=rd_last;assign raw_rl=rd_last;
    assign wr_req_valid=raw_selected?raw_wq:O_wq;
    assign wr_address=raw_selected?raw_wa:O_wa;assign wr_length=raw_selected?raw_wlen:O_wlen;
    assign wr_data_valid=raw_selected?raw_wv:O_wv;assign wr_data=raw_selected?raw_wd:O_wd;assign wr_last=raw_selected?raw_wlast:O_wlast;
    assign wr_rsp_ready=raw_selected?raw_wsp_ready:O_wsp_ready;
    assign O_wr=!raw_selected&&wr_req_ready;assign raw_wr=raw_selected&&wr_req_ready;
    assign O_wready=!raw_selected&&wr_data_ready;assign raw_wready=raw_selected&&wr_data_ready;
    assign O_ws=!raw_selected&&wr_rsp_valid;assign raw_ws=raw_selected&&wr_rsp_valid;
    assign O_we=wr_error;assign raw_we=wr_error;

    tri_oracle_spool_output_projection_v1 projector(
        .clk,.rst_n,.cancel,.owner_held,.spool_done_valid(O_spool_valid),.spool_done_ready(O_spool_ready),
        .spool_done_error,.spool_done_tag,.spool_done_query,.spool_done_epoch,.spool_done_unit,
        .cfg_code_base(code_base),.cfg_code_bytes(code_bytes),.cfg_weight_base(weight_base),.cfg_weight_bytes(weight_bytes),
        .cfg_output_base(saved.O_base),.cfg_output_bytes(saved.O_bytes),.cfg_weight_units(weight_units),.cfg_output_units(saved.O_units),
        .done_valid(O_done_valid),.done_ready(O_done_ready),.done_error(O_done_error),.done_tag(O_done_tag),
        .done_query(O_done_query),.done_epoch(O_done_epoch),.done_code_base(O_done_base),.done_output_units(O_done_units),
        .busy(O_busy),.fault(O_fault),.reset_required(O_reset),
        .rd_req_valid(O_rq),.rd_req_ready(O_rr),.rd_address(O_ra),.rd_length(O_rlen),.rd_rsp_valid(O_rs),.rd_rsp_ready(O_rsp_ready),
        .rd_data(O_rd),.rd_last(O_rl),.rd_error(O_re),.wr_req_valid(O_wq),.wr_req_ready(O_wr),.wr_address(O_wa),.wr_length(O_wlen),
        .wr_data_valid(O_wv),.wr_data_ready(O_wready),.wr_data(O_wd),.wr_last(O_wlast),.wr_rsp_valid(O_ws),
        .wr_rsp_ready(O_wsp_ready),.wr_error(O_we),.fabric_request,.fabric_response
    );
    tri_oracle_attention_raw_row_publisher_v1 publisher(
        .clk,.rst_n,.cancel(raw_cancel),.owner_held,.cfg_valid(raw_cfg_valid),.cfg_ready(raw_cfg_ready),.cfg_job(raw_context),.held_job(),
        .row_done_valid(raw_done_valid),.row_done_ready(raw_done_ready),.row_done_error(raw_done_error),
        .row_done_tag(raw_done_tag),.row_done_rank(raw_done_rank),.row_done_root(raw_done_root),
        .selected_unit(raw_selected_unit),.selected_epsilon(raw_epsilon),.raw_ACK_count(raw_ACKs),.metadata_ACK(raw_metadata_ACK),
        .busy(raw_busy),.fault(raw_fault),.reset_required(raw_reset),
        .rd_req_valid(raw_rq),.rd_req_ready(raw_rr),.rd_address(raw_ra),.rd_length(raw_rlen),.rd_rsp_valid(raw_rs),.rd_rsp_ready(raw_rsp_ready),
        .rd_data(raw_rd),.rd_last(raw_rl),.rd_error(raw_re),.wr_req_valid(raw_wq),.wr_req_ready(raw_wr),.wr_address(raw_wa),.wr_length(raw_wlen),
        .wr_data_valid(raw_wv),.wr_data_ready(raw_wready),.wr_data(raw_wd),.wr_last(raw_wlast),.wr_rsp_valid(raw_ws),
        .wr_rsp_ready(raw_wsp_ready),.wr_error(raw_we)
    );
    always_ff @(posedge clk or negedge rst_n)begin
        if(!rst_n)begin
            state<=Idle;saved<='0;raw_context<='0;query<=0;code_base<=0;code_bytes<=0;weight_base<=0;weight_bytes<=0;weight_units<=0;
            failed<=0;launched<=0;memory_owned<=0;selected_unit<=0;selected_epsilon<=0;raw_ACK_count<=0;metadata_ACK<=0;
        end else begin
            if(state!=Idle&&state!=Done&&state!=Poison&&(cancel!==1'b0||owner_held!==1'b1))failed<=1;
            case(state)
                Idle: if(cfg_valid&&cfg_ready)begin
                    saved<=cfg_job;query<=cfg_query;code_base<=cfg_code_base;code_bytes<=cfg_code_bytes;
                    weight_base<=cfg_weight_base;weight_bytes<=cfg_weight_bytes;weight_units<=cfg_weight_units;
                    selected_unit<=0;selected_epsilon<=0;raw_ACK_count<=0;metadata_ACK<=0;launched<=0;memory_owned<=0;
                    if({1'b0,cfg_query}!=(17'(cfg_job.image_start)+17'(cfg_job.raw_rank)))begin failed<=1;state<=Done;end
                    else begin failed<=0;state<=WaitSpool;end
                end
                WaitSpool: if(spool_done_valid&&spool_done_ready)begin
                    memory_owned<=1;launched<=1;
                    if(binding_bad||failed||cancel!==1'b0||owner_held!==1'b1)begin failed<=1;state<=Done;end
                    else state<=Project;
                end
                Project: if(O_done_valid&&O_done_ready)begin
                    if(failed||cancel!==1'b0||owner_held!==1'b1||O_done_error!==1'b0||O_done_tag!==saved.source_tag||
                        O_done_query!==query||O_done_epoch!==saved.source_epoch||O_done_base!==saved.O_base||O_done_units!==saved.O_units)begin
                        failed<=1;state<=Done;
                    end else begin raw_context<=completed_O_context;state<=RawOffer;end
                end
                RawOffer: if(raw_cfg_valid&&raw_cfg_ready)state<=RawActive;
                RawActive: if(raw_done_valid&&raw_done_ready)begin
                    selected_unit<=raw_selected_unit;selected_epsilon<=raw_epsilon;raw_ACK_count<=raw_ACKs;metadata_ACK<=raw_metadata_ACK;
                    if(failed||cancel!==1'b0||owner_held!==1'b1||raw_done_error!==1'b0||raw_done_tag!==(saved.target_tag_base+32'(saved.raw_rank))||
                        raw_done_rank!==saved.raw_rank||raw_done_root!==saved.original_root||raw_ACKs!==9'd128||raw_metadata_ACK!==1'b1)failed<=1;
                    state<=Done;
                end
                Done: if(done_ready)begin
                    if(failed&&launched)state<=Poison;
                    else begin state<=Idle;memory_owned<=0;end
                end
                default:begin end
            endcase
        end
    end
endmodule
`default_nettype wire
