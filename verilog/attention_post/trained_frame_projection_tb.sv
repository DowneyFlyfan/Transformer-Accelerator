`timescale 1ns/1ps
`default_nettype none
module trained_frame_projection_tb;
    localparam integer SLOTS=281, HEADS=40;
    localparam logic [63:0] ACT=64'h10000000, WEIGHT=64'h20000000, CACHE=64'h30000000;
    localparam logic [31:0] TAG=32'h1902_ca11;
    localparam logic [15:0] EPOCH=16'h03e2;
    logic clk=0, rst_n=0;
    always #5 clk=~clk;
    integer start_slot, stop_slot, first, tokens, cycles=0;
    integer headers=0, beats=0, commands=0, jobs=0, terminals=0, raw_values=0;
    integer writes=0, acks=0, read_headers=0, read_beats=0, replies=0, angle_index=0;
    integer first_write, first_header, first_beat, first_command, first_job, tensor_token;
    string fixture, trace_path;
    integer trace_fd;
    logic [63:0] activation[SLOTS*256], weights[655360];
    logic [511:0] cosines[SLOTS], sines[SLOTS], expected[HEADS*SLOTS], stored[HEADS*SLOTS];
    logic [2047:0] raw[HEADS*SLOTS];
    bit stored_valid[HEADS*SLOTS];
    logic [359:0] constants[2];
    logic [5:0] biases[SLOTS];
    logic [95:0] batch_bias;
    logic [2559:0] channels;
    tri_oracle_fabric_owner_types::request_t fabric_request;
    tri_oracle_fabric_owner_types::response_t fabric_response;
    logic cfg_valid=0,cfg_ready, angle_valid=0,angle_ready,angle_last;
    logic [511:0] angle_cos,angle_sin;
    logic operand_req_valid,operand_req_ready,operand_rsp_valid,operand_rsp_ready,operand_rsp_last;
    logic [63:0] operand_req_address,operand_rsp_data,operand_cursor;
    logic [4:0] operand_req_length;
    integer operand_left=0;
    logic cache_write_valid,cache_write_ready,cache_write_rsp_valid=0,cache_write_rsp_ready;
    logic [63:0] cache_write_address,memory_read_address;
    logic [511:0] cache_write_data,write_payload,read_payload,read_result_data;
    logic [4:0] cache_write_length,memory_read_length;
    integer write_index,read_beat;
    logic done_valid,done_error,done_ready=0,committed_valid,fault,reset_required,busy;
    logic [31:0] done_tag,done_generation,read_result_tag,read_result_generation;
    logic [9:0] committed_first_slot,read_result_slot,read_slot=0;
    logic [10:0] committed_tokens;
    logic [5:0] read_head=0,read_result_head;
    logic [4:0] read_result_layer;
    logic [15:0] read_result_epoch;
    logic signed [8:0] read_result_unit;
    logic retire_valid=0,retire_ready,read_valid=0,read_ready,read_result_valid,read_result_error;
    logic read_result_ready=0,memory_read_valid,memory_read_ready,memory_rsp_valid=0,memory_rsp_ready,memory_rsp_last;
    logic [63:0] memory_rsp_data;
    wire [31:0] generation=32'h19000001+start_slot;
    assign angle_last=angle_index==tokens-1;
    assign angle_cos=angle_valid ? cosines[first+angle_index] : '0;
    assign angle_sin=angle_valid ? sines[first+angle_index] : '0;
    assign operand_req_ready=rst_n && operand_left==0 && cycles%5!=1;
    assign operand_rsp_valid=operand_left>0;
    assign operand_rsp_last=operand_left==1;
    assign operand_rsp_data=!operand_rsp_valid ? 64'd0 : operand_cursor>=WEIGHT ?
        weights[int'((operand_cursor-WEIGHT)>>3)] : activation[int'((operand_cursor-ACT)>>3)];
    assign cache_write_ready=rst_n && !cache_write_rsp_valid && cycles%7!=2;
    assign memory_read_ready=rst_n && !memory_rsp_valid;
    assign memory_rsp_data=read_payload[read_beat*64+:64];
    assign memory_rsp_last=read_beat==7;

    tri_oracle_qkv_tensor_cache_path #(.FRAME_APPEND(1)) dut (
        .clk,.rst_n,.cancel(1'b0),.cfg_valid,.cfg_ready,.cfg_tag(TAG),.cfg_generation(generation),
        .cfg_layer(5'd19),.cfg_tokens(5'(tokens)),.cfg_epoch(EPOCH),.cfg_slot(10'(first)),
        .cfg_activation_base(ACT+64'(first)*2048),.cfg_activation_bytes(64'(tokens)*2048),
        .cfg_weight_base(WEIGHT),.cfg_weight_bytes(64'd5242880),.cfg_cache_base(CACHE),.cfg_cache_bytes(64'd2621440),
        .cfg_shifts(constants[0][239:0]),.cfg_shift_biases(batch_bias),.cfg_head_units(constants[1]),
        .angle_valid,.angle_last,.angle_ready,.angle_cos,.angle_sin,
        .operand_req_valid,.operand_req_ready,.operand_req_address,.operand_req_length,
        .operand_rsp_valid,.operand_rsp_last,.operand_rsp_error(1'b0),.operand_rsp_data,.operand_rsp_ready,
        .fabric_request,.fabric_response,.cache_write_valid,.cache_write_ready,.cache_write_address,.cache_write_data,
        .cache_write_length,.cache_write_rsp_valid,.cache_write_rsp_error(1'b0),.cache_write_rsp_ready,
        .done_valid,.done_error,.done_ready,.done_tag,.done_generation,.committed_valid,.committed_first_slot,.committed_tokens,
        .retire_valid,.retire_ready,.read_valid,.read_ready,.read_tag(TAG),.read_generation(generation),
        .read_layer(5'd19),.read_epoch(EPOCH),.read_head,.read_slot,.read_result_valid,.read_result_ready,
        .read_result_error,.read_result_tag,.read_result_generation,.read_result_layer,.read_result_epoch,
        .read_result_head,.read_result_slot,.read_result_unit,.read_result_data,
        .memory_read_valid,.memory_read_ready,.memory_read_address,.memory_read_length,.memory_rsp_valid,
        .memory_rsp_last,.memory_rsp_error(1'b0),.memory_rsp_data,.memory_rsp_ready,.fault,.reset_required,.busy
    );
    tri_oracle_compute_fabric #(
        .AGGREGATOR_SIGN_BANK(1), .AGGREGATOR_MERGE_TABLE(1), .LOCAL_TOKEN_SIZES(1),
        .LOCAL_TOKEN_MERGE(1), .CORE_STRIP_PREDICTOR(1), .CORE_HEAD_PREDICTOR(1)
    ) fabric (
        .clk, .rst_n(fabric_request.rst_n), .load_valid(fabric_request.load_valid), .load_core(fabric_request.load_core),
        .load_kind(fabric_request.load_kind), .load_addr(fabric_request.load_addr), .load_data(fabric_request.load_data),
        .load_row_enable(fabric_request.load_rows), .load_error(fabric_response.load_error),
        .cmd_valid(fabric_request.cmd_valid), .cmd_ready(fabric_response.cmd_ready), .cmd_clusters(fabric_request.cmd_clusters),
        .cmd_weight(fabric_request.cmd_weight), .cmd_mask(fabric_request.cmd_mask), .cmd_activation(fabric_request.cmd_activation),
        .cmd_output(fabric_request.cmd_output), .cmd_accumulate(fabric_request.cmd_accumulate), .cmd_reduce(fabric_request.cmd_reduce),
        .core_score_select(fabric_request.core_select), .activation_reloaded(fabric_request.activation_reloaded),
        .out_valid(fabric_response.out_valid), .out_ready(fabric_request.out_ready), .out_output(fabric_response.out_output),
        .out_data(fabric_response.out_data), .softmax_request('0), .softmax_response(),
        .merge_sign_data('0), .merge_sign_control('0), .merge_sign_counts(),
        .merge_table_request('0), .merge_table_word(), .token_sizes_request('0), .token_sizes_response(),
        .merge_request('0), .merge_response(), .strip_rst_n(fabric_request.rst_n), .strip_request('0), .strip_response(),
        .head_request('0), .head_response()
    );

    task automatic check(input logic condition, input string reason);
        if (condition !== 1'b1)
            $fatal(1,"TRAINED_FRAME_ASSERT first=%0d cycle=%0d job=%0d token=%0d %s",first,cycles,jobs,tensor_token,reason);
    endtask

    always @(posedge clk) if (rst_n) begin
        integer head,slot,index,ordinal;
        logic [63:0] burst_end;
        cycles<=cycles+1;
        check(!fault && !reset_required && cycles<200000000,"healthy bounded execution");
        if (operand_req_valid && operand_req_ready) begin
            burst_end=operand_req_address+64'(operand_req_length)*8;
            check(!$isunknown({operand_req_address,operand_req_length}) && operand_req_length inside {[1:16]}
                  && operand_req_address[2:0]==0 && burst_end>operand_req_address
                  && ((operand_req_address>=ACT+64'(first)*2048 && burst_end<=ACT+64'(first+tokens)*2048)
                    || (operand_req_address>=WEIGHT && burst_end<=WEIGHT+5242880)),"bounded accepted trained operand header");
            for(int b=7;b>=0;b--) $fwrite(trace_fd,"%c",operand_req_address[b*8+:8]);
            $fwrite(trace_fd,"%c",8'(operand_req_length));
            headers<=headers+1; operand_cursor<=operand_req_address; operand_left<=int'(operand_req_length);
        end
        if (operand_rsp_valid && operand_rsp_ready) begin
            check(!$isunknown(operand_rsp_data),"initialized operand payload");
            operand_left<=operand_left-1; operand_cursor<=operand_cursor+8; beats<=beats+1;
        end
        if (fabric_request.cmd_valid && fabric_response.cmd_ready) commands<=commands+1;
        if (dut.tensor_cfg_valid && dut.tensor_cfg_ready) begin
            ordinal=jobs-first_job;
            check(ordinal>=0 && ordinal<20 && dut.tensor_cfg_tag===TAG && dut.tensor_cfg_tokens===5'(tokens)
                  && dut.tensor_cfg_count===8'd128 && dut.tensor_cfg_activation_base===ACT+64'(first)*2048
                  && dut.tensor_cfg_weight_base===WEIGHT && dut.tensor_cfg_keep==='1,"tensor command and trained operand bases");
            for(int lane=0;lane<160;lane++)
                check(dut.tensor_cfg_channels[lane*16+:16]===(lane<128 ? 16'(128*ordinal+lane) : 16'd0),"selected output channel");
            channels<=dut.tensor_cfg_channels; tensor_token<=0; jobs<=jobs+1;
        end
        if (dut.tensor_out_valid && dut.tensor_out_ready) begin
            check(dut.tensor_out_channels===channels && dut.tensor_out_count===8'd128 && dut.tensor_out_tag===TAG
                  && dut.tensor_out_token===4'(tensor_token) && dut.tensor_out_last===(tensor_token==tokens-1),"tensor output identity");
            for(int lane=0;lane<128;lane++) begin
                head=(jobs-first_job-1)*2+lane/64;
                check(dut.tensor_out_data[lane*32+:32]===raw[head*SLOTS+first+tensor_token][(lane%64)*32+:32],
                    $sformatf("trained raw dot head=%0d slot=%0d lane=%0d",head,first+tensor_token,lane%64));
            end
            tensor_token<=tensor_token+1; raw_values<=raw_values+128;
        end
        if (dut.tensor_done_valid && dut.tensor_done_ready) begin
            check(dut.tensor_done_error===0 && dut.tensor_done_tag===TAG && tensor_token==tokens && operand_left==0,
                  "drained tensor completion");
            terminals<=terminals+1;
            $display("TRAINED_PAIR first=%0d ordinal=%0d dots=%0d",first,terminals-first_job,raw_values);
        end
        if(cache_write_valid && cache_write_ready) begin
            ordinal=writes-first_write;
            head=(ordinal/(2*tokens))*2+ordinal%2; slot=first+(ordinal%(2*tokens))/2; index=head*SLOTS+slot;
            check(head<HEADS && !stored_valid[index] && cache_write_length===5'd8
                  && cache_write_address===CACHE+64'(head)*65536+64'(slot)*64,"cache writer address and order");
            check(cache_write_data===expected[index],$sformatf("calibrated vector head=%0d slot=%0d",head,slot));
            write_payload<=cache_write_data; write_index<=index; cache_write_rsp_valid<=1; writes<=writes+1;
        end
        if(cache_write_rsp_valid && cache_write_rsp_ready) begin
            stored[write_index]<=write_payload; stored_valid[write_index]<=1;
            acks<=acks+1; cache_write_rsp_valid<=0;
        end
        if(memory_read_valid && memory_read_ready) begin
            index=int'(read_head)*SLOTS+int'(read_slot);
            check(committed_valid && stored_valid[index] && memory_read_length===5'd8
                  && memory_read_address===CACHE+64'(read_head)*65536+64'(read_slot)*64,"actual read from acknowledged cache");
            read_payload<=stored[index]; read_beat<=0; memory_rsp_valid<=1; read_headers<=read_headers+1;
        end
        if(memory_rsp_valid && memory_rsp_ready) begin
            read_beats<=read_beats+1;
            if(read_beat==7) memory_rsp_valid<=0;
            else read_beat<=read_beat+1;
        end
    end

    task automatic fetch(input integer head,slot);
        @(negedge clk); read_head=6'(head); read_slot=10'(slot); read_valid=1;
        do @(posedge clk); while(!read_ready);
        @(negedge clk); read_valid=0;
        wait(read_result_valid===1'b1); @(negedge clk);
        check(!read_result_error && read_result_tag===TAG && read_result_generation===generation
              && read_result_head===read_head && read_result_slot===read_slot
              && read_result_layer===5'd19 && read_result_epoch===EPOCH && read_result_unit===$signed(constants[1][head*9+:9])
              && read_result_data===expected[head*SLOTS+slot],"generation, signed unit and all 64 acknowledged readback bytes");
        read_result_ready=1; @(negedge clk); read_result_ready=0; replies++;
    endtask

    initial begin
        if (!$value$plusargs("FIXTURE=%s",fixture) || !$value$plusargs("TRACE=%s",trace_path)
                 || !$value$plusargs("FIRST=%d",start_slot) || !$value$plusargs("STOP=%d",stop_slot))
            $fatal(1,"Supply fixture directory, trace path and half-open slot interval.");
        check(start_slot>=0 && start_slot%16==0 && start_slot<stop_slot && stop_slot<=SLOTS
            && (stop_slot==SLOTS || stop_slot%16==0),"complete trained batches");
        $readmemh({fixture,"/activation.hex"},activation); $readmemh({fixture,"/weights.hex"},weights);
        $readmemh({fixture,"/angles_cos.hex"},cosines); $readmemh({fixture,"/angles_sin.hex"},sines);
        $readmemh({fixture,"/expected.hex"},expected); $readmemh({fixture,"/raw.hex"},raw);
        $readmemh({fixture,"/constants.hex"},constants); $readmemh({fixture,"/bias.hex"},biases);
        trace_fd=$fopen(trace_path,"wb"); check(trace_fd!=0,"fresh accepted-header trace");
        first=start_slot; tokens=0; repeat(5) @(negedge clk); rst_n=1;
        for(first=start_slot;first<stop_slot;first+=16) begin
            tokens=(stop_slot-first>16) ? 16 : stop_slot-first;
            first_write=writes; first_header=headers; first_beat=beats; first_command=commands; first_job=jobs;
            batch_bias='0;
            for(int i=0;i<tokens;i++) batch_bias[6*i+:6]=biases[first+i];
            @(negedge clk); cfg_valid=1; do @(posedge clk); while(!cfg_ready);
            @(negedge clk); cfg_valid=0; angle_valid=1;
            for(angle_index=0;angle_index<tokens;angle_index++) begin
                do @(posedge clk); while(!angle_ready);
                @(negedge clk);
            end
            angle_valid=0;
            wait(done_valid===1'b1); @(negedge clk);
            check(!done_error && done_tag===TAG && done_generation===generation && writes-first_write==40*tokens
                  && writes==acks && !cache_write_rsp_valid && jobs-first_job==20 && terminals==jobs && commands>first_command,
                  "all raw jobs and cache acknowledgments before batch completion");
            done_ready=1; @(negedge clk); done_ready=0;
            check(committed_valid && committed_first_slot===10'(start_slot)
                    && committed_tokens===11'(first+tokens-start_slot),"retained frame membership");
            $fflush(trace_fd);
            $display("TRAINED_BATCH first=%0d tokens=%0d headers=%0d beats=%0d commands=%0d",first,tokens,headers-first_header,beats-first_beat,commands-first_command);
        end
        for(int head=0;head<HEADS;head++)
            for(int slot=start_slot;slot<stop_slot;slot++) fetch(head,slot);
        check(replies==40*(stop_slot-start_slot) && replies==acks && read_headers==replies && read_beats==8*replies
              && raw_values==64*replies && $ftell(trace_fd)==9*headers,"complete raw, stored, public readback and trace coverage");
        @(negedge clk); retire_valid=1; do @(posedge clk); while(!retire_ready);
        @(negedge clk); retire_valid=0;
        check(!committed_valid && !busy && !fault && !reset_required,"generation retired");
        $fclose(trace_fd);
        $display("TRAINED_FRAME_PASS first=%0d stop=%0d dots=%0d writes=%0d reads=%0d cycles=%0d",start_slot,stop_slot,raw_values,acks,replies,cycles);
        $finish;
    end
endmodule
`default_nettype wire
