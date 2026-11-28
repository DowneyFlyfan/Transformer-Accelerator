`timescale 1ns/1ps
`default_nettype none
// The real tensor engine drives the QKV raw-dot port. This peer supplies only
// trained activation/weight memory and checks accepted transport and commands.
// The parent fixture compares the engine's result to its independent raw gold.
module tri_oracle_qkv_real_tensor_provider_tb (
    input logic clk,rst_n,report_commit,
    input int cycles,tensor_jobs,tensor_token,
    input logic [31:0] tag,
    input logic tensor_cfg_valid, output wire logic tensor_cfg_ready,
    input logic [31:0] tensor_cfg_tag, input logic [4:0] tensor_cfg_tokens,
    input logic [7:0] tensor_cfg_count, input logic [2559:0] tensor_cfg_channels,tensor_cfg_keep,
    input logic [63:0] tensor_cfg_activation_base,tensor_cfg_weight_base,
    output wire logic tensor_out_valid,tensor_out_last, input logic tensor_out_ready,
    output wire logic [31:0] tensor_out_tag, output wire logic [3:0] tensor_out_token,
    output wire logic [7:0] tensor_out_count, output wire logic [2559:0] tensor_out_channels,
    output wire logic [4095:0] tensor_out_data,
    output wire logic tensor_done_valid,tensor_done_error, input logic tensor_done_ready,
    output wire logic [31:0] tensor_done_tag,
    output wire tri_oracle_fabric_owner_types::request_t qkv_request,
    input wire tri_oracle_fabric_owner_types::response_t qkv_response,
    output wire logic projection_idle,projection_reads_drained,
    output logic provider_loaded
);
    localparam logic [63:0] ACTIVATION_BASE=64'h10000000, WEIGHT_BASE=64'h20000000;
    string operand_dir, traffic_path;
    integer traffic_fd;
    logic traffic_closed;
    logic [63:0] activation_words[512], weight_words[655360];
    logic dot_req_valid, dot_req_ready, dot_rsp_valid, dot_rsp_ready, dot_rsp_last;
    logic [63:0] dot_req_address, dot_rsp_data, dot_address;
    logic [4:0] dot_req_length;
    logic dot_reading;
    integer dot_remaining, dot_delay, dot_headers, dot_beats;
    integer activation_headers, weight_headers, activation_beats, weight_beats;
    integer tensor_terminals, raw_values, backend_commands;
    logic [5119:0] real_tensor_data;

    task automatic check(input logic condition, input string message);
        if(condition !== 1'b1) $fatal(1,"QKV_REAL_TENSOR_ASSERT cycle=%0d %s",cycles,message);
    endtask
    initial begin
        provider_loaded=0;
        if (!$value$plusargs("QKV_TENSOR_OPERANDS=%s",operand_dir))
            $fatal(1,"+QKV_TENSOR_OPERANDS=<closed activation.hex/weights.hex directory> required");
        $readmemh({operand_dir,"/activation.hex"},activation_words);
        $readmemh({operand_dir,"/weights.hex"},weight_words);
        foreach (activation_words[i]) check(!$isunknown(activation_words[i]),"complete actual activation words");
        foreach (weight_words[i]) check(!$isunknown(weight_words[i]),"complete actual trained weights");
        if (!$value$plusargs("TRAFFIC=%s",traffic_path)) $fatal(1,"+TRAFFIC=<fresh job-local binary> required");
        traffic_fd=$fopen(traffic_path,"wb");
        if (traffic_fd==0) $fatal(1,"cannot create accepted operand-header trace");
        provider_loaded=1;
    end

    assign tensor_out_data=real_tensor_data[4095:0];
    assign dot_req_ready=rst_n && !dot_reading && !dot_rsp_valid && cycles%5!=1;
    assign dot_rsp_last=dot_remaining==1;
    assign dot_rsp_data=!dot_reading ? 64'd0 : dot_address>=WEIGHT_BASE ?
        weight_words[int'((dot_address-WEIGHT_BASE)/8)] :
        activation_words[int'((dot_address-ACTIVATION_BASE)/8)];
    assign projection_idle=tensor_cfg_ready && !tensor_cfg_valid && !tensor_out_valid && !tensor_done_valid;
    assign projection_reads_drained=!dot_req_valid && !dot_reading && !dot_rsp_valid;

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
        .req_valid(dot_req_valid),.req_ready(dot_req_ready),.req_address(dot_req_address),.req_length(dot_req_length),
        .rsp_valid(dot_rsp_valid),.rsp_ready(dot_rsp_ready),.rsp_last(dot_rsp_last),.rsp_error(1'b0),.rsp_data(dot_rsp_data),
        .softmax_request('0),.backend_rst_n(qkv_request.rst_n),
        .load_valid(qkv_request.load_valid),.load_error(qkv_response.load_error),.load_core(qkv_request.load_core),
        .load_kind(qkv_request.load_kind),.load_addr(qkv_request.load_addr),.load_data(qkv_request.load_data),
        .load_row_enable(qkv_request.load_rows),.backend_cmd_valid(qkv_request.cmd_valid),.backend_cmd_ready(qkv_response.cmd_ready),
        .backend_clusters(qkv_request.cmd_clusters),.backend_cmd_weight(qkv_request.cmd_weight),.backend_cmd_mask(qkv_request.cmd_mask),
        .backend_cmd_activation(qkv_request.cmd_activation),.backend_cmd_output(qkv_request.cmd_output),
        .backend_cmd_accumulate(qkv_request.cmd_accumulate),.backend_cmd_reduce(qkv_request.cmd_reduce),
        .backend_core_select(qkv_request.core_select),.backend_activation_reloaded(qkv_request.activation_reloaded),
        .backend_out_valid(qkv_response.out_valid),.backend_out_ready(qkv_request.out_ready),
        .backend_out_output(qkv_response.out_output),.backend_out_data(qkv_response.out_data)
    );

    always @(posedge clk) begin
        integer head,token,job_id,tile_id,ordinal,core_id,row_id,part_id,word_id;
        logic [63:0] expected_operand_address;
        if (!rst_n) begin
            dot_reading<=0;dot_rsp_valid<=0;dot_address<=0;dot_remaining<=0;dot_delay<=0;
            dot_headers<=0;dot_beats<=0;activation_headers<=0;weight_headers<=0;activation_beats<=0;weight_beats<=0;
            tensor_terminals<=0;raw_values<=0;backend_commands<=0;traffic_closed<=0;
        end else begin
            if(tensor_cfg_valid && tensor_cfg_ready)
                check(dot_headers==tensor_jobs*2080 && projection_reads_drained,"one drained tensor operand job");
            if(tensor_out_valid && tensor_out_ready) raw_values<=raw_values+128;
            if (tensor_done_valid && tensor_done_ready) begin
                check(tensor_done_error===1'b0 && tensor_done_tag===tag && tensor_token==2
                      && dot_headers==tensor_jobs*2080 && !dot_reading && !dot_rsp_valid,"actual tensor terminal/drained operand transport");
                tensor_terminals<=tensor_terminals+1;
            end
            if(qkv_request.cmd_valid && qkv_response.cmd_ready) backend_commands<=backend_commands+1;
            if(dot_req_valid && dot_req_ready) begin
                check(dot_headers<41600 && !dot_reading && dot_req_length===5'd16,"exact bounded accepted operand burst");
                job_id=dot_headers/2080;tile_id=(dot_headers%2080)/1040;ordinal=dot_headers%1040;
                if(ordinal<16)begin
                    token=ordinal/8;part_id=(ordinal%8)/2;word_id=(ordinal%2)*16;
                    expected_operand_address=ACTIVATION_BASE+64'(token)*2048+64'(part_id)*512+64'(tile_id)*256+64'(word_id)*8;
                    activation_headers<=activation_headers+1;
                end else begin
                    ordinal=ordinal-16;core_id=ordinal/64;row_id=(ordinal%64)/2;word_id=(ordinal%2)*16;
                    head=job_id*128+(core_id/4)*32+row_id;part_id=core_id%4;
                    expected_operand_address=WEIGHT_BASE+64'(head)*2048+64'(part_id)*512+64'(tile_id)*256+64'(word_id)*8;
                    weight_headers<=weight_headers+1;
                end
                check(dot_req_address===expected_operand_address,"exact independently predicted operand-header ordinal/address");
                for(int byte_id=7;byte_id>=0;byte_id--) $fwrite(traffic_fd,"%c",dot_req_address[byte_id*8+:8]);
                $fwrite(traffic_fd,"%c",8'(dot_req_length));
                check($ftell(traffic_fd)==9*(dot_headers+1),"one complete binary record for actual accepted header");
                dot_headers<=dot_headers+1;dot_reading<=1;dot_address<=dot_req_address;dot_remaining<=16;dot_delay<=2;
            end
            if(dot_reading && !dot_rsp_valid)begin
                if(dot_delay>0)dot_delay<=dot_delay-1;else dot_rsp_valid<=1;
            end
            if(dot_rsp_valid && dot_rsp_ready)begin
                check(dot_reading && dot_remaining>0 && dot_rsp_last===(dot_remaining==1),"real operand accepted beat/LAST owner");
                dot_beats<=dot_beats+1;
                if(dot_address<WEIGHT_BASE)activation_beats<=activation_beats+1;else weight_beats<=weight_beats+1;
                if(dot_remaining==1)begin dot_reading<=0;dot_rsp_valid<=0;dot_remaining<=0;end
                else begin dot_address<=dot_address+8;dot_remaining<=dot_remaining-1;end
            end
            if(report_commit)begin
                check(projection_idle && projection_reads_drained && tensor_terminals==20
                      && backend_commands==2560 && raw_values==5120 && dot_headers==41600 && dot_beats==665600
                      && activation_headers==640 && activation_beats==10240 && weight_headers==40960 && weight_beats==655360,
                      "real tensor complete exact traffic and backend closure");
                check(!traffic_closed && $ftell(traffic_fd)==374400,"complete accepted-header trace before close");
                $fflush(traffic_fd);$fclose(traffic_fd);traffic_closed<=1;
                $display("REAL_QKV_TENSOR_TRAFFIC_PASS headers=%0d beats=%0d activation_headers=%0d activation_beats=%0d weight_headers=%0d weight_beats=%0d raw_values=%0d backend_commands=%0d",dot_headers,dot_beats,activation_headers,activation_beats,weight_headers,weight_beats,raw_values,backend_commands);
            end
        end
    end
endmodule
`default_nettype wire
