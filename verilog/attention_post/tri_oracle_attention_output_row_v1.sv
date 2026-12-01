`timescale 1ns/1ps
`default_nettype none

// Registered, one-row composition of the verified O projector and RAW writer.
// A genuine successful O Done, full output units and ACKed archive address are
// captured before the RAW child is configured. One scalar read/write port and
// one external physical fabric are used. Caller keeps all allocations immutable
// and the fabric/row lease held until completion; this grants no full POSTframe.
// A late cancelled/unowned, already exposed child cfg is held until actual
// receiver acceptance or coupled reset. It is never withdrawn/fake-ACKed.
module tri_oracle_attention_output_row_v1 #(parameter bit SUPPORT_TEXT=0) (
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
    typedef struct packed {
        logic rq,rrsp,wq,wv,wlast,wrsp;
        logic [63:0] ra,wa,wd;
        logic [4:0] rlen,wlen;
    } publisher_bus_t;
    publisher_bus_t image_bus,text_bus,selected_bus;
    logic cfg_is_text,saved_text,image_cfg_ready,image_done_valid,text_cfg_ready,text_done_valid,text_error;
    logic [31:0] text_tag;
    logic [15:0] text_query,text_epoch,projected_query;
    logic [63:0] text_address;
    logic [7:0] text_acks;
    assign cfg_is_text=SUPPORT_TEXT && (cfg_query<16'(cfg_job.image_start) ||
        17'(cfg_query)>=17'(cfg_job.image_start)+17'(cfg_job.row_count));

    assign cfg_ready=rst_n&&state==Idle&&owner_held===1'b1&&cancel===1'b0;
    assign busy=state!=Idle;assign fault=failed;assign reset_required=failed&&launched;
    assign done_valid=rst_n&&state==Done;assign done_error=failed;
    assign done_rank=saved.raw_rank;assign done_root=saved.original_root;
    assign done_tag=saved.target_tag_base+32'(saved.raw_rank)+
        ((saved_text && query<16'(saved.image_start)) ? 32'(saved.row_count) : 32'd0);
    assign done_query=query;assign done_epoch=saved.target_epoch;
    assign done_raw_address=saved_text ? saved.text_target_base+(64'(query)<<13) :
        saved.target_raw_base+(64'(saved.image_start)+64'(saved.raw_rank))*8192;
    assign done_metadata_address=saved_text ? 64'd0 : saved.target_metadata_base+64'(saved.raw_rank)*16;
    assign binding_bad=spool_done_tag!==saved.source_tag || spool_done_query!==query ||
        spool_done_epoch!==saved.source_epoch || spool_done_error!==1'b0;
    assign spool_done_ready=rst_n&&state==WaitSpool&&O_spool_ready;
    assign O_spool_valid=state==WaitSpool&&spool_done_valid&&!binding_bad&&!failed&&cancel===1'b0&&owner_held===1'b1;
    assign O_done_ready=rst_n&&state==Project;
    assign raw_cfg_valid=rst_n&&state==RawOffer;
    assign raw_done_ready=rst_n&&state==RawActive;
    assign raw_selected=state==RawOffer||state==RawActive;
    assign raw_cfg_ready=saved_text ? text_cfg_ready : image_cfg_ready;
    assign raw_done_valid=saved_text ? text_done_valid : image_done_valid;
    assign selected_bus=saved_text ? text_bus : image_bus;
    assign {raw_rq,raw_rsp_ready,raw_wq,raw_wv,raw_wlast,raw_wsp_ready,
            raw_ra,raw_wa,raw_wd,raw_rlen,raw_wlen}=selected_bus;
    // A held cfg offer is not withdrawn by sticky poison. If external cancel
    // resolves, the real receiver may ACK it, after which sticky poison aborts
    // and drains that accepted child. Persistent refusal requires coupledreset.
    assign raw_cancel=cancel || (state==RawActive&&failed);
    always_comb begin
        completed_O_context=saved;
        completed_O_context.source_tag=O_done_tag;
        completed_O_context.source_epoch=O_done_epoch;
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
        .clk,.rst_n,.cancel(raw_cancel),.owner_held,.cfg_valid(raw_cfg_valid&&!saved_text),.cfg_ready(image_cfg_ready),.cfg_job(raw_context),.held_job(),
        .row_done_valid(image_done_valid),.row_done_ready(raw_done_ready&&!saved_text),.row_done_error(raw_done_error),
        .row_done_tag(raw_done_tag),.row_done_rank(raw_done_rank),.row_done_root(raw_done_root),
        .selected_unit(raw_selected_unit),.selected_epsilon(raw_epsilon),.raw_ACK_count(raw_ACKs),.metadata_ACK(raw_metadata_ACK),
        .busy(raw_busy),.fault(raw_fault),.reset_required(raw_reset),
        .rd_req_valid(image_bus.rq),.rd_req_ready(raw_rr&&!saved_text),.rd_address(image_bus.ra),.rd_length(image_bus.rlen),
        .rd_rsp_valid(raw_rs&&!saved_text),.rd_rsp_ready(image_bus.rrsp),.rd_data(raw_rd),.rd_last(raw_rl),.rd_error(raw_re),
        .wr_req_valid(image_bus.wq),.wr_req_ready(raw_wr&&!saved_text),.wr_address(image_bus.wa),.wr_length(image_bus.wlen),
        .wr_data_valid(image_bus.wv),.wr_data_ready(raw_wready&&!saved_text),.wr_data(image_bus.wd),.wr_last(image_bus.wlast),
        .wr_rsp_valid(raw_ws&&!saved_text),.wr_rsp_ready(image_bus.wrsp),.wr_error(raw_we)
    );
    if(SUPPORT_TEXT) begin : text_path
        tri_oracle_text_residual_publisher_v1 publisher(
            .clk,.rst_n,.cancel(raw_cancel),.owner_held,
            .projection_done_valid(raw_cfg_valid&&saved_text),.projection_done_ready(text_cfg_ready),.projection_done_error(1'b0),
            .projection_done_tag(raw_context.source_tag),.projection_done_query(projected_query),.projection_done_epoch(raw_context.source_epoch),
            .projection_done_code_base(raw_context.O_base),.projection_done_output_units(raw_context.O_units),
            .cfg_tag(saved.source_tag),.cfg_query(query),.cfg_epoch(saved.source_epoch),.cfg_projection_base(saved.O_base),
            .cfg_frame_tokens(16'(saved.frame_tokens)),.cfg_image_start(16'(saved.image_start)),.cfg_image_rows(16'(saved.row_count)),
            .cfg_source_base(saved.text_source_base),.cfg_source_bytes(saved.text_source_bytes),.cfg_source_unit(saved.text_source_unit),
            .cfg_target_base(saved.text_target_base),.cfg_target_bytes(saved.text_target_bytes),
            .done_valid(text_done_valid),.done_ready(raw_done_ready&&saved_text),.done_error(text_error),.done_tag(text_tag),
            .done_query(text_query),.done_epoch(text_epoch),.done_target_base(text_address),.done_acks(text_acks),.busy(),.fault(),.reset_required(),
            .rd_req_valid(text_bus.rq),.rd_req_ready(raw_rr&&saved_text),.rd_address(text_bus.ra),.rd_length(text_bus.rlen),
            .rd_rsp_valid(raw_rs&&saved_text),.rd_rsp_ready(text_bus.rrsp),.rd_data(raw_rd),.rd_last(raw_rl),.rd_error(raw_re),
            .wr_req_valid(text_bus.wq),.wr_req_ready(raw_wr&&saved_text),.wr_address(text_bus.wa),.wr_length(text_bus.wlen),
            .wr_data_valid(text_bus.wv),.wr_data_ready(raw_wready&&saved_text),.wr_data(text_bus.wd),.wr_last(text_bus.wlast),
            .wr_rsp_valid(raw_ws&&saved_text),.wr_rsp_ready(text_bus.wrsp),.wr_error(raw_we)
        );
    end else begin : image_only
        assign text_bus='0;
        assign {text_cfg_ready,text_done_valid,text_error,text_tag,text_query,text_epoch,text_address,text_acks}='0;
    end
    always_ff @(posedge clk or negedge rst_n)begin
        if(!rst_n)begin
            state<=Idle;saved<='0;raw_context<='0;query<=0;code_base<=0;code_bytes<=0;weight_base<=0;weight_bytes<=0;weight_units<=0;
            failed<=0;launched<=0;memory_owned<=0;selected_unit<=0;selected_epsilon<=0;raw_ACK_count<=0;metadata_ACK<=0;
            saved_text<=0;projected_query<=0;
        end else begin
            if(state!=Idle&&state!=Done&&state!=Poison&&(cancel!==1'b0||owner_held!==1'b1))failed<=1;
            case(state)
                Idle: if(cfg_valid&&cfg_ready)begin
                    saved<=cfg_job;saved_text<=cfg_is_text;query<=cfg_query;code_base<=cfg_code_base;code_bytes<=cfg_code_bytes;
                    weight_base<=cfg_weight_base;weight_bytes<=cfg_weight_bytes;weight_units<=cfg_weight_units;
                    selected_unit<=0;selected_epsilon<=0;raw_ACK_count<=0;metadata_ACK<=0;launched<=0;memory_owned<=0;
                    if(cfg_is_text ? (cfg_query>=16'(cfg_job.frame_tokens) || cfg_query!=16'(cfg_job.raw_rank)) :
                        ({1'b0,cfg_query}!=(17'(cfg_job.image_start)+17'(cfg_job.raw_rank))))begin failed<=1;state<=Done;end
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
                    end else begin raw_context<=completed_O_context;projected_query<=O_done_query;state<=RawOffer;end
                end
                RawOffer: if(raw_cfg_valid&&raw_cfg_ready)state<=RawActive;
                RawActive: if(raw_done_valid&&raw_done_ready)begin
                    if(saved_text) begin
                        raw_ACK_count<=9'(text_acks);
                        if(failed||cancel!==1'b0||owner_held!==1'b1||text_error!==1'b0||
                           text_tag!==saved.source_tag||text_query!==query||text_epoch!==saved.source_epoch||
                           text_address!==done_raw_address||text_acks!==8'd128) failed<=1;
                    end else begin
                        selected_unit<=raw_selected_unit;selected_epsilon<=raw_epsilon;raw_ACK_count<=raw_ACKs;metadata_ACK<=raw_metadata_ACK;
                        if(failed||cancel!==1'b0||owner_held!==1'b1||raw_done_error!==1'b0||raw_done_tag!==(saved.target_tag_base+32'(saved.raw_rank))||
                            raw_done_rank!==saved.raw_rank||raw_done_root!==saved.original_root||raw_ACKs!==9'd128||raw_metadata_ACK!==1'b1)failed<=1;
                    end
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
