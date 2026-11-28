`timescale 1ns/1ps
`default_nettype none

// One committed context row -> real native O projection -> ACKed O codes.
// Caller grants the sole fabric and retains all input/output leases through Done.
// Sixteen 128-channel commands cover every channel exactly once. Native packet
// storage is reused: the tensor producer holds it until both64-byte writes ACK.
// This component publishes O CODES with the held output units, not raw dots or
// context units. RAW residual alignment and POST frame publication are separate.
module tri_oracle_spool_output_projection_v1 (
    input wire logic clk,rst_n,cancel,owner_held,
    input wire logic spool_done_valid,spool_done_error,
    output logic spool_done_ready,
    input wire logic [31:0] spool_done_tag,
    input wire logic [15:0] spool_done_query,spool_done_epoch,
    input wire logic signed [9:0] spool_done_unit,
    input wire logic [63:0] cfg_code_base,cfg_code_bytes,cfg_weight_base,cfg_weight_bytes,
    input wire logic [63:0] cfg_output_base,cfg_output_bytes,
    input wire logic [287:0] cfg_weight_units,cfg_output_units,
    output logic done_valid,done_error,
    input wire logic done_ready,
    output logic [31:0] done_tag,
    output logic [15:0] done_query,done_epoch,
    output logic [63:0] done_code_base,
    output logic [287:0] done_output_units,
    output logic busy,fault,reset_required,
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
    typedef enum logic [3:0] {Idle,Offer,WaitPacket,WriteHeader,WriteData,
        WriteAck,WaitNative,WaitQuiet,Done,Poison} state_t;
    state_t state;
    logic failed,launched,terminal_seen,packet_done,half_packet,read_owned;
    logic [3:0] job;
    logic [2:0] beat;
    logic [5:0] read_remaining;
    logic [63:0] code_base,weight_base,output_base;
    logic signed [9:0] common_unit;
    logic [287:0] weight_units,output_units;
    logic cfg_bad,cfg_unknown,packet_unknown,packet_bad;
    logic [64:0] code_end,weight_end,output_end;
    integer cfg_shift,lane_shift,channel;
    logic tensor_cfg_valid,tensor_cfg_ready,tensor_out_valid,tensor_out_ready,tensor_out_last;
    logic tensor_done_valid,tensor_done_ready,tensor_done_error;
    logic [31:0] tensor_out_tag,tensor_done_tag;
    logic [3:0] tensor_out_token;
    logic [7:0] tensor_cfg_count,tensor_out_count;
    logic [2559:0] tensor_channels,tensor_out_channels;
    logic [5119:0] tensor_out_data;

    function automatic logic overlap(input logic [63:0] a,b,input logic [64:0] ae,be);
        return {1'b0,a}<=be && {1'b0,b}<=ae;
    endfunction
    // Exact sign-magnitude nearest rounding, half away from zero, then S8 clip.
    // A signed32 dot has |dot|<=2^31; shifts33..48 necessarily round to zero.
    function automatic logic [7:0] requantize(input logic signed [31:0] value,input integer shift);
        logic [32:0] magnitude,rounded;
        magnitude=value[31] ? {1'b0,~$unsigned(value)}+33'd1 : {1'b0,value};
        rounded=shift>32 ? 0 : (magnitude+(33'd1<<(shift-1)))>>shift;
        if(!value[31] && rounded>127)return 8'h7f;
        if(value[31] && rounded>128)return 8'h80;
        return value[31] ? -8'(rounded) : 8'(rounded);
    endfunction

    always_comb begin
        cfg_unknown=0;packet_unknown=0;
        // synthesis translate_off
        cfg_unknown=$isunknown({spool_done_tag,spool_done_query,spool_done_epoch,spool_done_unit,
            cfg_code_base,cfg_code_bytes,cfg_weight_base,cfg_weight_bytes,cfg_output_base,cfg_output_bytes,
            cfg_weight_units,cfg_output_units});
        packet_unknown=$isunknown({tensor_out_tag,tensor_out_token,tensor_out_last,tensor_out_count,tensor_out_channels,tensor_out_data});
        // synthesis translate_on
    end
    always_comb begin
        code_end={1'b0,cfg_code_base}+{1'b0,cfg_code_bytes}-1;
        weight_end={1'b0,cfg_weight_base}+{1'b0,cfg_weight_bytes}-1;
        output_end={1'b0,cfg_output_base}+{1'b0,cfg_output_bytes}-1;
        cfg_bad=cfg_unknown || cfg_code_base[5:0]!=0 || cfg_weight_base[2:0]!=0 || cfg_output_base[5:0]!=0 ||
            cfg_code_bytes<2048 || cfg_weight_bytes<4194304 || cfg_output_bytes<2048 ||
            code_end[64] || weight_end[64] || output_end[64] ||
            overlap(cfg_output_base,cfg_code_base,output_end,code_end) ||
            overlap(cfg_output_base,cfg_weight_base,output_end,weight_end);
        cfg_shift=0;
        for(int g=0;g<32;g++)begin
            cfg_shift=int'($signed(cfg_output_units[g*9+:9]))-int'(spool_done_unit)-int'($signed(cfg_weight_units[g*9+:9]));
            if(cfg_shift<1 || cfg_shift>48)cfg_bad=1;
        end
    end
    always_comb begin
        tensor_channels='0;
        for(int i=0;i<128;i++)tensor_channels[i*16+:16]=16'(int'(job)*128+i);
        packet_bad=packet_unknown || tensor_out_tag!=done_tag || tensor_out_token!=0 ||
            tensor_out_count!=128 || tensor_out_last!=1;
        for(int i=0;i<160;i++)
            if(tensor_out_channels[i*16+:16]!=(i<128?16'(int'(job)*128+i):16'd0))packet_bad=1;
    end
    always_comb begin
        wr_data=0;channel=0;lane_shift=0;
        for(int i=0;i<8;i++)begin
            channel=int'(job)*128+int'(half_packet)*64+int'(beat)*8+i;
            lane_shift=int'($signed(output_units[(channel/64)*9+:9]))-int'(common_unit)-
                int'($signed(weight_units[(channel/64)*9+:9]));
            wr_data[i*8+:8]=requantize($signed(tensor_out_data[(int'(half_packet)*64+int'(beat)*8+i)*32+:32]),lane_shift);
        end
    end
    assign busy=state!=Idle;
    assign fault=failed;
    assign reset_required=failed&&launched;
    assign spool_done_ready=rst_n && state==Idle && owner_held===1'b1 && cancel===1'b0;
    assign done_valid=rst_n&&state==Done;
    assign done_error=failed;
    assign done_code_base=output_base;
    assign done_output_units=output_units;
    assign tensor_cfg_valid=rst_n&&state==Offer&&!failed;
    assign tensor_cfg_count=8'd128;
    assign tensor_done_ready=rst_n && state!=Idle && state!=Offer && state!=Done && state!=Poison && !terminal_seen;
    assign tensor_out_ready=rst_n && ((state==WaitNative&&failed) ||
        (state==WriteAck&&wr_rsp_valid&&(half_packet||failed||wr_error!==1'b0)));
    assign wr_req_valid=rst_n&&state==WriteHeader;
    assign wr_address=output_base+64'(job)*128+(half_packet?64'd64:64'd0);
    assign wr_length=5'd8;
    assign wr_data_valid=rst_n&&state==WriteData;
    assign wr_last=beat==7;
    assign wr_rsp_ready=rst_n&&state==WriteAck;

    tri_oracle_external_tensor390 tensor(
        .clk,.rst_n,.cfg_valid(tensor_cfg_valid),.cfg_ready(tensor_cfg_ready),.cfg_paired(1'b0),
        .cfg_tag(done_tag),.cfg_tokens(5'd1),.cfg_feature_words(10'd256),.cfg_dense_rows(17'd2048),
        .cfg_count(tensor_cfg_count),.cfg_channels(tensor_channels),.cfg_keep('1),
        .cfg_activation_base(code_base),.cfg_weight_base(weight_base),.cfg_up_weight_base(64'd0),.cfg_activation_stride(32'd2048),
        .out_valid(tensor_out_valid),.out_ready(tensor_out_ready),.out_tag(tensor_out_tag),.out_token(tensor_out_token),
        .out_last(tensor_out_last),.out_count(tensor_out_count),.out_channels(tensor_out_channels),.out_data(tensor_out_data),
        .done_valid(tensor_done_valid),.done_ready(tensor_done_ready),.done_error(tensor_done_error),.done_tag(tensor_done_tag),
        .req_valid(rd_req_valid),.req_ready(rd_req_ready),.req_address(rd_address),.req_length(rd_length),
        .rsp_valid(rd_rsp_valid),.rsp_ready(rd_rsp_ready),.rsp_last(rd_last),.rsp_error(rd_error),.rsp_data(rd_data),
        .softmax_request('0),.backend_rst_n(fabric_request.rst_n),.load_valid(fabric_request.load_valid),
        .load_error(fabric_response.load_error),.load_core(fabric_request.load_core),.load_kind(fabric_request.load_kind),
        .load_addr(fabric_request.load_addr),.load_data(fabric_request.load_data),.load_row_enable(fabric_request.load_rows),
        .backend_cmd_valid(fabric_request.cmd_valid),.backend_cmd_ready(fabric_response.cmd_ready),
        .backend_clusters(fabric_request.cmd_clusters),.backend_cmd_weight(fabric_request.cmd_weight),
        .backend_cmd_mask(fabric_request.cmd_mask),.backend_cmd_activation(fabric_request.cmd_activation),
        .backend_cmd_output(fabric_request.cmd_output),.backend_cmd_accumulate(fabric_request.cmd_accumulate),
        .backend_cmd_reduce(fabric_request.cmd_reduce),.backend_core_select(fabric_request.core_select),
        .backend_activation_reloaded(fabric_request.activation_reloaded),.backend_out_valid(fabric_response.out_valid),
        .backend_out_ready(fabric_request.out_ready),.backend_out_output(fabric_response.out_output),.backend_out_data(fabric_response.out_data)
    );
    always_ff @(posedge clk or negedge rst_n)begin
        if(!rst_n)begin
            state<=Idle;failed<=0;launched<=0;terminal_seen<=0;packet_done<=0;read_owned<=0;read_remaining<=0;
            job<=0;beat<=0;half_packet<=0;done_tag<=0;done_query<=0;done_epoch<=0;
            code_base<=0;weight_base<=0;output_base<=0;common_unit<=0;weight_units<=0;output_units<=0;
        end else begin
            if(state!=Idle && state!=Done && state!=Poison && (owner_held!==1'b1 || cancel!==1'b0))failed<=1;
            if(rd_req_valid&&rd_req_ready)begin
                if(read_owned || rd_length==0)failed<=1;
                read_owned<=1;read_remaining<={1'b0,rd_length};
            end
            if(rd_rsp_valid&&rd_rsp_ready)begin
                if(!read_owned || rd_error!==1'b0 || rd_last!==(read_remaining==1))failed<=1;
                if(rd_last===1'b1)begin read_owned<=0;read_remaining<=0;end
                else if(read_remaining>0)read_remaining<=read_remaining-1;
            end
            if(tensor_done_valid&&tensor_done_ready)begin
                terminal_seen<=1;
                if(tensor_done_error!==1'b0 || tensor_done_tag!==done_tag || !packet_done)failed<=1;
            end
            case(state)
                Idle: if(spool_done_valid&&spool_done_ready)begin
                    done_tag<=spool_done_tag;done_query<=spool_done_query;done_epoch<=spool_done_epoch;
                    code_base<=cfg_code_base;weight_base<=cfg_weight_base;output_base<=cfg_output_base;
                    common_unit<=spool_done_unit;weight_units<=cfg_weight_units;output_units<=cfg_output_units;
                    job<=0;beat<=0;half_packet<=0;launched<=0;terminal_seen<=0;packet_done<=0;
                    failed<=cfg_bad || spool_done_error!==1'b0;
                    state<=cfg_bad || spool_done_error!==1'b0 ? Done:Offer;
                end
                Offer: if(failed)state<=WaitQuiet;
                    else if(tensor_cfg_valid&&tensor_cfg_ready)begin launched<=1;terminal_seen<=0;packet_done<=0;state<=WaitPacket;end
                WaitPacket: if(terminal_seen)state<=WaitQuiet;
                    else if(tensor_out_valid)begin
                        if(failed || packet_bad)begin failed<=1;state<=WaitNative;end
                        else begin half_packet<=0;beat<=0;state<=WriteHeader;end
                    end
                WriteHeader: if(wr_req_ready)begin beat<=0;state<=WriteData;end
                WriteData: if(wr_data_ready)begin if(beat==7)state<=WriteAck;else beat<=beat+1;end
                WriteAck: if(wr_rsp_valid)begin
                    if(wr_error!==1'b0)failed<=1;
                    if(half_packet || failed || wr_error!==1'b0)begin packet_done<=1;state<=WaitNative;end
                    else begin half_packet<=1;beat<=0;state<=WriteHeader;end
                end
                WaitNative: if(terminal_seen)state<=WaitQuiet;
                WaitQuiet: if(tensor_cfg_ready && !read_owned && rd_rsp_valid===1'b0 && fabric_response.out_valid===5'd0 &&
                    !fabric_request.cmd_valid && !fabric_request.load_valid && fabric_request.out_ready===5'd0)begin
                    if(failed || job==15)state<=Done;
                    else begin job<=job+1;state<=Offer;end
                end
                Done: if(done_ready)state<=failed&&launched ? Poison:Idle;
                default:begin end
            endcase
        end
    end
endmodule
`default_nettype wire
