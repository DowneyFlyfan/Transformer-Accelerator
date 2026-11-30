`timescale 1ns/1ps
`default_nettype none
// Real tensor -> ACK-backed retained cache -> production shared owner ->
// actual attention broker/spool. Reference arrays only compare actual results;
// operand and response providers use captured operands or acknowledged writes.
module retained_frame_attention_e2e_tb;
    logic clk,rst_n,cancel;
    logic cfg_valid;
    logic cfg_ready;
    logic [10:0] cfg_frame_tokens;
    logic [31:0] cfg_tag,cfg_generation;
    logic [4:0] cfg_layer,cfg_tokens;
    logic [15:0] cfg_epoch;
    logic [9:0] cfg_slot;
    logic [63:0] cfg_activation_base,cfg_activation_bytes,cfg_weight_base,cfg_weight_bytes,cfg_cache_base,cfg_cache_bytes;
    logic [239:0] cfg_shifts;
    logic [95:0] cfg_shift_biases;
    logic [359:0] cfg_head_units;
    logic angle_valid,angle_last;
    logic angle_ready;
    logic [511:0] angle_cos,angle_sin;
    logic operand_req_valid;
    logic operand_req_ready;
    logic [63:0] operand_req_address;
    logic [4:0] operand_req_length;
    logic operand_rsp_valid,operand_rsp_last,operand_rsp_error;
    logic [63:0] operand_rsp_data;
    logic operand_rsp_ready;
    logic cache_write_valid;
    logic cache_write_ready;
    logic [63:0] cache_write_address;
    logic [511:0] cache_write_data;
    logic [4:0] cache_write_length;
    logic cache_write_rsp_valid,cache_write_rsp_error;
    logic cache_write_rsp_ready;
    logic memory_read_valid;
    logic memory_read_ready;
    logic [63:0] memory_read_address;
    logic [4:0] memory_read_length;
    logic memory_rsp_valid,memory_rsp_last,memory_rsp_error;
    logic [63:0] memory_rsp_data;
    logic memory_rsp_ready;
    logic batch_done_valid,batch_done_error;
    logic batch_done_ready;
    logic [31:0] batch_done_tag,batch_done_generation;
    logic committed_valid;
    logic [9:0] committed_first_slot;
    logic [10:0] committed_tokens;
    logic frame_ready,projection_owned,reset_required;
    logic retire_request;
    logic retire_request_ready;
    logic row_valid;
    logic row_ready,row_cfg_error;
    logic [31:0] row_tag,row_generation,row_streaming;
    logic [4:0] row_layer;
    logic [15:0] row_epoch,row_query;
    logic [10:0] row_query_position;
    logic [223:0] row_score_shifts;
    logic [35:0] row_value_exponents;
    logic [63:0] row_spool_base,row_code_base;
    logic [287:0] row_weight_units,row_output_units;
    logic all_contexts_collected,row_done_valid,row_done_error;
    logic row_done_ready;
    logic [7:0] error_code;
    logic [31:0] row_done_tag;
    logic [15:0] row_done_query,row_done_epoch;
    logic signed [9:0] row_done_unit;
    logic size_req_valid;
    logic size_req_ready;
    logic [15:0] size_req_query;
    logic [10:0] size_req_position;
    logic [31:0] size_req_tag,size_req_generation;
    logic [4:0] size_req_layer;
    logic [15:0] size_req_epoch;
    logic [9:0] size_req_slot;
    logic size_rsp_valid;
    logic size_rsp_ready;
    logic size_rsp_error;
    logic [31:0] size_rsp_tag,size_rsp_generation;
    logic [4:0] size_rsp_layer;
    logic [15:0] size_rsp_query,size_rsp_epoch;
    logic [10:0] size_rsp_position;
    logic [9:0] size_rsp_slot,size_rsp_size;
    tri_oracle_fabric_owner_types::request_t fabric_request;
    tri_oracle_fabric_owner_types::response_t fabric_response;
    tri_oracle_wac_softmax_types::request_t softmax_request;
    tri_oracle_wac_softmax_types::response_t softmax_response;
    logic wr_req_valid;
    logic wr_req_ready;
    logic [63:0] wr_address;
    logic [4:0] wr_length;
    logic wr_data_valid;
    logic wr_data_ready;
    logic [63:0] wr_data;
    logic wr_last,wr_rsp_ready;
    logic wr_rsp_valid,wr_error;
    logic rd_req_valid;
    logic rd_req_ready;
    logic [63:0] rd_address;
    logic [4:0] rd_length;
    logic rd_rsp_valid;
    logic rd_rsp_ready;
    logic [63:0] rd_data;
    logic rd_last,rd_error;

    localparam int SLOTS=281,HEADS=40;
    localparam logic [63:0] ACT=64'h10000000,WEIGHT=64'h20000000,CACHE=64'h30000000;
    localparam logic [63:0] SCRATCH=64'h400,CODES=64'h4000;
    localparam logic [31:0] TAG=32'h1902ca11,GENERATION=32'h19000001;
    localparam logic [15:0] EPOCH=16'h03e2;
    string fixture,row_dir,trace_path,code_path;
    int total_tokens,batch_limit,query_position,first,tokens,angle_index,active_rank;
    int cycles=0,headers=0,operand_beats=0,commands=0,jobs=0,terminals=0,raw_values=0;
    int writes=0,acks=0,cache_reads=0,cache_beats=0,cache_results=0,size_reads=0;
    int first_header,first_beat,first_command,first_job,first_write,tensor_token;
    int rows_checked=0, requested_rows=1, frame_cache_reads=0, frame_size_reads=0;
    int rows_started=0,probabilities=0,probability_lasts=0,retire_acks=0;
    int trace_fd,code_fd,write_index,cache_words_left,operand_left=0;
    logic [63:0] activation[SLOTS*256],weights[655360];
    logic [511:0] cosines[SLOTS],sines[SLOTS],expected[HEADS*SLOTS],stored[HEADS*SLOTS];
    logic [2047:0] raw[HEADS*SLOTS],raw_gold[32];
    logic [359:0] constants[2];
    logic [5:0] biases[SLOTS];
    logic [287:0] row_config[6];
    logic [7:0] code_gold[2048];
    logic [15:0] sizes[SLOTS];
    bit stored_valid[HEADS*SLOTS],seen_keys[32][SLOTS],seen_values[32][SLOTS];
    int queries[32];
    logic [2559:0] channels;
    logic [63:0] operand_cursor;
    logic [511:0] pending_cache_write;
    logic [63:0] cache_cursor;
    logic [63:0] scratch_memory[2304],pending_scratch[16];
    bit scratch_written[2304];
    logic writing=0,write_reply=0,reading=0;
    int scratch_write_base,scratch_write_len,scratch_write_beat,scratch_read_base,scratch_read_len,scratch_read_beat;
    int output_words=0;
    // The broker clears each archive bit after emitting that head. Preserve
    // the earlier full-archive watermark rather than requiring it at Done.
    logic saw_all_contexts=0;
    logic [31:0] context_heads_seen=0;
    int accepted_contexts=0;

`ifdef TRI_ORACLE_RETAINED_E2E_LIVE_SIZES
    logic [10:0] positions[281];
    logic [9:0] causal_sizes[39621];
    logic [2047:0] all_row_raw[8992];
    logic [511:0] all_row_codes[8992];
    logic [9:0] all_row_units[281];
    logic [31:0] done_tag,done_generation;
    logic frame_complete;
    logic [10:0] row_position;
    int fault_mode=0,nonunit_sizes=0;
    string causal_directory,comparison_directory;
    assign done_tag=batch_done_tag;
    assign done_generation=batch_done_generation;
    assign frame_complete=frame_ready;
    `include "verilog/attention_post/retained_frame_attention_online_sizes.svh"
`endif

    tri_oracle_fabric_owner_types::request_t physical_drive;
    tri_oracle_fabric_owner_types::response_t physical_return;
    logic classifier_reset_n;
    logic [399:0] physical_head_request;
    logic [72:0] physical_head_response;
    logic [1023:0] cfg_head_alphas;
    assign physical_drive=fabric_request;
    assign fabric_response=physical_return;
`ifdef TRI_ORACLE_RETAINED_E2E_PREDICT_MASK
    localparam bit PREDICT_HEADS=1;
    `include "verilog/attention_post/retained_frame_head_prediction.svh"
`else
    localparam bit PREDICT_HEADS=0;
    assign cfg_head_alphas='0;
    assign row_streaming=row_config[0][31:0];
`endif

    tri_oracle_retained_frame_attention #(.PREDICT_HEADS(PREDICT_HEADS)) dut (
        .classifier_rst_n(classifier_reset_n),.head_request(physical_head_request),.head_response(physical_head_response),.*
    );
    tri_oracle_compute_fabric #(
        .AGGREGATOR_SIGN_BANK(1), .AGGREGATOR_MERGE_TABLE(1), .LOCAL_TOKEN_SIZES(1),
        .LOCAL_TOKEN_MERGE(1), .CORE_STRIP_PREDICTOR(1), .CORE_HEAD_PREDICTOR(1)
    ) fabric (
        .clk, .rst_n(physical_drive.rst_n), .load_valid(physical_drive.load_valid), .load_core(physical_drive.load_core),
        .load_kind(physical_drive.load_kind), .load_addr(physical_drive.load_addr), .load_data(physical_drive.load_data),
        .load_row_enable(physical_drive.load_rows), .load_error(physical_return.load_error),
        .cmd_valid(physical_drive.cmd_valid), .cmd_ready(physical_return.cmd_ready), .cmd_clusters(physical_drive.cmd_clusters),
        .cmd_weight(physical_drive.cmd_weight), .cmd_mask(physical_drive.cmd_mask), .cmd_activation(physical_drive.cmd_activation),
        .cmd_output(physical_drive.cmd_output), .cmd_accumulate(physical_drive.cmd_accumulate), .cmd_reduce(physical_drive.cmd_reduce),
        .core_score_select(physical_drive.core_select), .activation_reloaded(physical_drive.activation_reloaded),
        .out_valid(physical_return.out_valid), .out_ready(physical_drive.out_ready), .out_output(physical_return.out_output),
        .out_data(physical_return.out_data), .softmax_request(softmax_request), .softmax_response(softmax_response),
`ifdef TRI_ORACLE_RETAINED_E2E_LIVE_SIZES
        .merge_sign_data(live_sign_data), .merge_sign_control('0), .merge_sign_counts(),
        .merge_table_request('0), .merge_table_word(), .token_sizes_request(live_count_request), .token_sizes_response(live_count_response),
        .merge_request(live_merge_request), .merge_response(live_merge_response),
`else
        .merge_sign_data('0), .merge_sign_control('0), .merge_sign_counts(),
        .merge_table_request('0), .merge_table_word(), .token_sizes_request('0), .token_sizes_response(),
        .merge_request('0), .merge_response(),
`endif
        .strip_rst_n(classifier_reset_n), .strip_request('0), .strip_response(),
        .head_request(physical_head_request), .head_response(physical_head_response)
    );

    always #5 clk=~clk;
    task automatic check(input logic ok,input string why);
        if(ok!==1'b1)$fatal(1,"RETAINED_FRAME_E2E_ASSERT cycle=%0d batch=%0d jobs=%0d %s",cycles,first,jobs,why);
    endtask
    function automatic bit selected(input int head,key);
        return key>=0 && key<=active_rank && (!row_config[0][head] || active_rank<64 || key<32 || key>active_rank-32);
    endfunction
    function automatic int selected_count(input int head);
        return row_config[0][head] && active_rank>=64 ? 64:active_rank+1;
    endfunction
    assign cfg_frame_tokens=11'(total_tokens);
    assign cfg_tag=TAG;assign cfg_generation=GENERATION;assign cfg_layer=19;assign cfg_epoch=EPOCH;
    assign cfg_slot=10'(first);assign cfg_tokens=5'(tokens);
    assign cfg_activation_base=ACT+64'(first)*2048;assign cfg_activation_bytes=64'(tokens)*2048;
    assign cfg_weight_base=WEIGHT;assign cfg_weight_bytes=5242880;
    assign cfg_cache_base=CACHE;assign cfg_cache_bytes=2621440;
    assign cfg_shifts=constants[0][239:0];assign cfg_head_units=constants[1];
    assign angle_last=angle_index==tokens-1;
    assign angle_cos=angle_valid ? cosines[first+angle_index]:'0;
    assign angle_sin=angle_valid ? sines[first+angle_index]:'0;
    assign operand_req_ready=rst_n && operand_left==0 && cycles%5!=1;
    assign operand_rsp_valid=operand_left>0;assign operand_rsp_last=operand_left==1;
    assign operand_rsp_data=!operand_rsp_valid ? 64'd0:operand_cursor>=WEIGHT ?
        weights[int'((operand_cursor-WEIGHT)>>3)]:activation[int'((operand_cursor-ACT)>>3)];
    assign operand_rsp_error=0;
    assign cache_write_ready=rst_n && !cache_write_rsp_valid && cycles%7!=2;
    assign cache_write_rsp_error=0;
    assign memory_read_ready=rst_n && !memory_rsp_valid && cycles%4!=2;
    assign memory_rsp_data=memory_rsp_valid ?
        stored[int'((cache_cursor-CACHE)>>16)*SLOTS+int'(cache_cursor[15:6])][64*int'(cache_cursor[5:3])+:64] : 64'd0;
    assign memory_rsp_last=cache_words_left==1;
    assign memory_rsp_error=0;
    assign row_tag=TAG;assign row_generation=GENERATION;assign row_layer=19;assign row_epoch=EPOCH;
    assign row_query=16'(active_rank);
`ifdef TRI_ORACLE_RETAINED_E2E_LIVE_SIZES
    assign row_query_position=row_position;
`else
    assign row_query_position=11'(query_position);
`endif
    assign row_score_shifts=row_config[1][223:0];
    assign row_value_exponents=row_config[2][35:0];assign row_weight_units=row_config[3];assign row_output_units=row_config[4];
    assign row_spool_base=SCRATCH;assign row_code_base=CODES;
`ifndef TRI_ORACLE_RETAINED_E2E_LIVE_SIZES
    assign size_req_ready=!size_rsp_valid && cycles%5!=2;assign size_rsp_error=0;
`endif
    assign wr_req_ready=!writing && !write_reply;assign wr_data_ready=writing && cycles%4!=0;
    assign wr_rsp_valid=write_reply;assign wr_error=0;
    assign rd_req_ready=!reading;assign rd_rsp_valid=reading;
    assign rd_data=scratch_memory[scratch_read_base+scratch_read_beat];assign rd_last=scratch_read_beat==scratch_read_len-1;
    assign rd_error=0;

    always @(posedge clk) if(rst_n)begin
        int head,slot,index,ordinal;
        logic [63:0] burst_end;
        cycles<=cycles+1;
        check(cycles<200000000 && !reset_required,"bounded healthy production owner/cache/row");
        if(all_contexts_collected===1'b1)saw_all_contexts<=1;
        if(dut.row.broker.broker_context_valid && dut.row.broker.broker_context_ready)begin
            check((saw_all_contexts || all_contexts_collected===1'b1) &&
                !$isunknown(dut.row.broker.broker_context_head) &&
                !context_heads_seen[dut.row.broker.broker_context_head],"complete archive before unique actual context transfer");
            context_heads_seen[dut.row.broker.broker_context_head]<=1;
            accepted_contexts<=accepted_contexts+1;
        end
        if(row_valid && row_ready)begin
            check(frame_ready && !projection_owned && committed_tokens===11'(total_tokens) &&
                  committed_first_slot===0 && acks==40*total_tokens && !row_cfg_error && rows_started==rows_checked,
                  "only complete ACK-backed frame admits a row");
            rows_started<=rows_started+1;
        end
        if(!committed_valid || committed_tokens<11'(total_tokens))
            check(!frame_ready && !row_ready,"partial/unpublished frame cannot admit attention");
        if(operand_req_valid && operand_req_ready)begin
            burst_end=operand_req_address+64'(operand_req_length)*8;
            check(projection_owned && !$isunknown({operand_req_address,operand_req_length}) &&
                operand_req_length inside {[1:16]} && operand_req_address[2:0]==0 && burst_end>operand_req_address &&
                ((operand_req_address>=ACT+64'(first)*2048 && burst_end<=ACT+64'(first+tokens)*2048) ||
                (operand_req_address>=WEIGHT && burst_end<=WEIGHT+5242880)),"accepted real operand range and owner");
            for(int b=7;b>=0;b--)$fwrite(trace_fd,"%c",operand_req_address[b*8+:8]);
            $fwrite(trace_fd,"%c",8'(operand_req_length));
            headers<=headers+1;operand_cursor<=operand_req_address;operand_left<=int'(operand_req_length);
        end
        if(operand_rsp_valid && operand_rsp_ready)begin
            check(operand_left>0 && !$isunknown(operand_rsp_data),"owned initialized operand response");
            operand_cursor<=operand_cursor+8;operand_left<=operand_left-1;operand_beats<=operand_beats+1;
        end
        if(fabric_request.cmd_valid && fabric_response.cmd_ready)commands<=commands+1;
        if(dut.projection.tensor_cfg_valid && dut.projection.tensor_cfg_ready)begin
            ordinal=jobs-first_job;
            check(projection_owned && ordinal inside {[0:19]} && dut.projection.tensor_cfg_tag===TAG &&
                dut.projection.tensor_cfg_tokens===5'(tokens) && dut.projection.tensor_cfg_count===128 &&
                dut.projection.tensor_cfg_activation_base===ACT+64'(first)*2048 &&
                dut.projection.tensor_cfg_weight_base===WEIGHT && dut.projection.tensor_cfg_keep==='1,
                "actual tensor command bound to batch");
            for(int lane=0;lane<160;lane++)check(dut.projection.tensor_cfg_channels[lane*16+:16]===
                (lane<128 ? 16'(128*ordinal+lane):16'd0),"exact tensor selected channel");
            channels<=dut.projection.tensor_cfg_channels;tensor_token<=0;jobs<=jobs+1;
        end
        if(dut.projection.tensor_out_valid && dut.projection.tensor_out_ready)begin
            check(projection_owned && dut.projection.tensor_out_channels===channels &&
                dut.projection.tensor_out_count===128 && dut.projection.tensor_out_tag===TAG &&
                dut.projection.tensor_out_token===4'(tensor_token) &&
                dut.projection.tensor_out_last===(tensor_token==tokens-1),"actual tensor output identity");
            for(int lane=0;lane<128;lane++)begin
                head=(jobs-first_job-1)*2+lane/64;
                check(dut.projection.tensor_out_data[lane*32+:32]===raw[head*SLOTS+first+tensor_token][(lane%64)*32+:32],
                    $sformatf("actual trained raw dot head=%0d slot=%0d lane=%0d",head,first+tensor_token,lane%64));
            end
            tensor_token<=tensor_token+1;raw_values<=raw_values+128;
        end
        if(dut.projection.tensor_done_valid && dut.projection.tensor_done_ready)begin
            check(!dut.projection.tensor_done_error && dut.projection.tensor_done_tag===TAG &&
                tensor_token==tokens && operand_left==0,"real native terminal drained");
            terminals<=terminals+1;
        end
        if(cache_write_valid && cache_write_ready)begin
            ordinal=writes-first_write;head=(ordinal/(2*tokens))*2+ordinal%2;slot=first+(ordinal%(2*tokens))/2;
            index=head*SLOTS+slot;
            check(projection_owned && head<40 && !stored_valid[index] && cache_write_length===8 &&
                cache_write_address===CACHE+64'(head)*65536+64'(slot)*64 && cache_write_data===expected[index],
                "actual calibrated vector address/order/data");
            write_index<=index;pending_cache_write<=cache_write_data;cache_write_rsp_valid<=1;writes<=writes+1;
        end
        if(cache_write_rsp_valid && cache_write_rsp_ready)begin
            stored[write_index]<=pending_cache_write;stored_valid[write_index]<=1;
            acks<=acks+1;cache_write_rsp_valid<=0;
        end
        if(dut.row.tensor_req_valid && dut.row.tensor_req_ready)begin
            head=int'(dut.row.tensor_req_head);slot=int'(dut.row.tensor_req_key);
            check(rows_started==rows_checked+1 && frame_ready && !projection_owned && dut.row.tensor_req_tag===TAG &&
                dut.row.tensor_req_query===16'(active_rank) && dut.row.tensor_req_epoch===EPOCH,"broker request frame");
            if(dut.row.tensor_req_kind==0)begin
                check(slot==0,"query sentinel");queries[head]<=queries[head]+1;
            end else if(dut.row.tensor_req_kind==1)begin
                check(selected(head,slot) && !seen_keys[head][slot],"unique selected key request");seen_keys[head][slot]<=1;
            end else begin
                check(dut.row.tensor_req_kind===2 && selected(head,slot) && !seen_values[head][slot],"unique selected value request");
                seen_values[head][slot]<=1;
            end
        end
        if(memory_read_valid && memory_read_ready)begin
            head=int'((memory_read_address-CACHE)/65536);slot=int'(((memory_read_address-CACHE)%65536)/64);
            index=head*SLOTS+slot;
            check(frame_ready && !projection_owned && memory_read_address>=CACHE &&
                head<40 && slot<total_tokens && stored_valid[index] && acks==40*total_tokens,
                "physical cache reads use acknowledged writes");
            if(!dut.prediction_busy)begin
                check(memory_read_address[5:0]==0 && memory_read_length===8 &&
                      dut.read_head===6'(head) && dut.read_slot===10'(slot),"attention cache burst coordinate");
                cache_reads<=cache_reads+1;
            end
            cache_cursor<=memory_read_address;cache_words_left<=int'(memory_read_length);memory_rsp_valid<=1;
        end
        if(memory_rsp_valid && memory_rsp_ready)begin
            if(!dut.prediction_busy)cache_beats<=cache_beats+1;
            cache_words_left<=cache_words_left-1;cache_cursor<=cache_cursor+8;
            if(cache_words_left==1)memory_rsp_valid<=0;
        end
        if(dut.read_result_valid && dut.read_result_ready)begin
            check(!dut.read_result_error && dut.read_result_tag===TAG && dut.read_result_generation===GENERATION &&
                dut.read_result_layer===19 && dut.read_result_epoch===EPOCH &&
                dut.read_result_data===expected[int'(dut.read_result_head)*SLOTS+int'(dut.read_result_slot)] &&
                dut.read_result_unit===$signed(constants[1][int'(dut.read_result_head)*9+:9]),"physical cache return identity/bytes/unit");
            cache_results<=cache_results+1;
        end
`ifndef TRI_ORACLE_RETAINED_E2E_LIVE_SIZES
        if(size_req_valid && size_req_ready)begin
            check(frame_ready && size_req_slot<total_tokens && size_req_query===16'(active_rank) &&
                size_req_position===11'(query_position) && size_req_tag===TAG && size_req_generation===GENERATION &&
                size_req_layer===19 && size_req_epoch===EPOCH,"externally supplied causal Size identity");
            size_rsp_tag<=size_req_tag;size_rsp_generation<=size_req_generation;size_rsp_layer<=size_req_layer;
            size_rsp_query<=size_req_query;size_rsp_position<=size_req_position;size_rsp_epoch<=size_req_epoch;
            size_rsp_slot<=size_req_slot;size_rsp_size<=10'(sizes[size_req_slot]);size_rsp_valid<=1;size_reads<=size_reads+1;
        end
        if(size_rsp_valid && size_rsp_ready)size_rsp_valid<=0;
`endif
        if(softmax_request.out_ready && softmax_response.out_valid)begin
            probabilities<=probabilities+1;if(softmax_response.out_last)probability_lasts<=probability_lasts+1;
        end
        if(wr_req_valid && wr_req_ready)begin
            check(!$isunknown({wr_address,wr_length}) && wr_address[2:0]==0 &&
                ((wr_address>=SCRATCH && wr_address<SCRATCH+8192 && wr_address[6:0]==0 && wr_length==16) ||
                (wr_address>=SCRATCH+8192 && wr_address<SCRATCH+8448 && wr_length==1) ||
                (wr_address>=CODES && wr_address<CODES+2048 && wr_address[4:0]==0 && wr_length==4)),"bounded scratch write");
            writing<=1;scratch_write_base<=int'(wr_address>>3);scratch_write_len<=int'(wr_length);scratch_write_beat<=0;
        end
        if(wr_data_valid && wr_data_ready)begin
            check(!$isunknown(wr_data) && wr_last===(scratch_write_beat==scratch_write_len-1),"known scratch write beat");
            pending_scratch[scratch_write_beat]<=wr_data;scratch_write_beat<=scratch_write_beat+1;
            if(wr_last)begin writing<=0;write_reply<=1;end
        end
        if(wr_rsp_valid && wr_rsp_ready)begin
            for(int w=0;w<scratch_write_len;w++)begin
                check(!scratch_written[scratch_write_base+w],"unique scratch ACK");
                scratch_written[scratch_write_base+w]<=1;scratch_memory[scratch_write_base+w]<=pending_scratch[w];
            end
            if(scratch_write_base>=int'(CODES>>3))output_words<=output_words+scratch_write_len;
            write_reply<=0;
        end
        if(rd_req_valid && rd_req_ready)begin
            check(rd_address>=SCRATCH && rd_address+64'(rd_length)*8<=SCRATCH+8448 &&
                rd_address[2:0]==0 && rd_length inside {[1:16]},"bounded scratch read");
            reading<=1;scratch_read_base<=int'(rd_address>>3);scratch_read_len<=int'(rd_length);scratch_read_beat<=0;
        end
        if(rd_rsp_valid && rd_rsp_ready)begin
            check(scratch_written[scratch_read_base+scratch_read_beat],"only ACK-backed scratch read");
            if(rd_last)reading<=0;else scratch_read_beat<=scratch_read_beat+1;
        end
        if(dut.cache_retire_valid && dut.cache_retire_ready)retire_acks<=retire_acks+1;
    end

    task automatic check_row;
        int pairs,q_reads,raw_word,code_word;
        logic [2047:0] observed;
        pairs=0;q_reads=0;
        for(int h=0;h<32;h++)begin
            pairs+=selected_count(h);q_reads+=(selected_count(h)+31)/32;observed='0;
            check(queries[h]==(selected_count(h)+31)/32,"per-head query reloads");
            check(scratch_written[int'(SCRATCH>>3)+1024+h] &&
                scratch_memory[int'(SCRATCH>>3)+1024+h]==={55'd0,row_config[2][(h/8)*9+:9]},"stored full signed9 value unit");
            for(int k=0;k<SLOTS;k++)check(seen_keys[h][k]===selected(h,k) && seen_values[h][k]===selected(h,k),"exact per-head selected key/value set");
            for(int lane=0;lane<64;lane++)begin
                raw_word=int'(SCRATCH>>3)+32*h+lane/2;code_word=int'(CODES>>3)+8*h+lane/8;
                check(scratch_written[raw_word] && scratch_memory[raw_word][32*(lane%2)+:32]===raw_gold[h][32*lane+:32],"all2048 actual accumulated raw lanes");
                check(scratch_written[code_word] && scratch_memory[code_word][8*(lane%8)+:8]===code_gold[64*h+lane],"all2048 calibrated output bytes");
                observed[lane*32+:32]=scratch_memory[raw_word][32*(lane%2)+:32];
            end
            $display("RETAINED_CONTEXT head=%0d unit=%0d raw=%0512h",h,$signed(row_config[2][(h/8)*9+:9]),observed);
        end
        check(size_reads==pairs && probabilities==pairs && probability_lasts==32 &&
            cache_reads==q_reads+2*pairs && cache_results==cache_reads && cache_beats==8*cache_reads &&
            output_words==256 && row_done_unit===row_config[5][9:0],"all causal reads/probabilities/output extent and unit");
        for(int b=0;b<2048;b++)$fwrite(code_fd,"%c",scratch_memory[int'(CODES>>3)+b/8][8*(b%8)+:8]);
    endtask
    task automatic finish_row;
        do @(negedge clk);while(rows_started==rows_checked);row_valid=0;
        wait(row_done_valid===1'b1);@(negedge clk);
        $display("RETAINED_FRAME_TERMINAL error=%b tag=%08h query=%0d epoch=%04h all_now=%b all_seen=%b contexts=%0d heads=%08h reset=%b operand_left=%0d memory_rsp=%b writing=%b reading=%b write_reply=%b error_code=%02h row_state=%0d broker_state=%0d spool_state=%0d cache_reads=%0d sizes=%0d probabilities=%0d output_words=%0d",
            row_done_error,row_done_tag,row_done_query,row_done_epoch,all_contexts_collected,saw_all_contexts,
            accepted_contexts,context_heads_seen,reset_required,operand_left,memory_rsp_valid,writing,reading,write_reply,
            error_code,dut.row.broker.state,dut.row.broker.broker.state,dut.row.broker.spool.state,cache_reads,size_reads,probabilities,output_words);
        check(!row_done_error && row_done_tag===TAG && row_done_query===16'(active_rank) && row_done_epoch===EPOCH &&
            saw_all_contexts && accepted_contexts==32 && context_heads_seen==='1 && !reset_required && operand_left==0 && !memory_rsp_valid && !writing &&
            !reading && !write_reply,"healthy drained actual attention terminal");
        check_row();repeat(4)begin @(negedge clk);check(row_done_valid && !row_done_error && frame_ready,"row Done held");end
        row_done_ready=1;@(negedge clk);row_done_ready=0;
    endtask

`ifdef TRI_ORACLE_RETAINED_E2E_LIVE_SIZES
    task automatic begin_row_checks;
        // Clear only the testbench observations. Keep the design, committed cache,
        // merge map and size banks live until the entire frame retires.
        queries = '{default:0};
        foreach(seen_keys[h,k]) begin
            seen_keys[h][k]=0;
            seen_values[h][k]=0;
        end
        scratch_written = '{default:0};
        cache_reads=0; cache_beats=0; cache_results=0; size_reads=0;
        probabilities=0; probability_lasts=0; output_words=0; nonunit_sizes=0;
        saw_all_contexts=0; context_heads_seen=0; accepted_contexts=0;
        for(int h=0;h<32;h++)begin
            raw_gold[h]=all_row_raw[active_rank*32+h];
            for(int lane=0;lane<64;lane++)code_gold[h*64+lane]=all_row_codes[active_rank*32+h][lane*8+:8];
        end
        row_config[5][9:0]=all_row_units[active_rank];
    endtask
`endif
    initial begin
        clk=0;rst_n=0;cancel=0;cfg_valid=0;angle_valid=0;batch_done_ready=0;row_valid=0;row_done_ready=0;retire_request=0;
        cache_write_rsp_valid=0;memory_rsp_valid=0;
`ifndef TRI_ORACLE_RETAINED_E2E_LIVE_SIZES
        size_rsp_valid=0;
`endif
        operand_cursor=0;cache_words_left=0;cache_cursor=0;cfg_shift_biases=0;first=0;tokens=0;angle_index=0;
        for(int h=0;h<32;h++)queries[h]=0;
        check($value$plusargs("FRAME=%s",fixture) && $value$plusargs("ROW=%s",row_dir) &&
            $value$plusargs("TRACE=%s",trace_path) && $value$plusargs("OUTPUT=%s",code_path) &&
            $value$plusargs("TOKENS=%d",total_tokens) && $value$plusargs("BATCH=%d",batch_limit) &&
            $value$plusargs("POSITION=%d",query_position),"required fixture/mode paths");
        active_rank=total_tokens-1;
`ifdef TRI_ORACLE_RETAINED_E2E_LIVE_SIZES
        check($value$plusargs("QUERY_RANK=%d",active_rank) && active_rank>=0 && active_rank<281 &&
              total_tokens==281 && batch_limit==16,"full projected frame and declared online query");
        check($value$plusargs("CAUSAL=%s",causal_directory) && $value$plusargs("COMPARISONS=%s",comparison_directory),"online comparison inputs");
        $readmemh({causal_directory,"/positions.hex"},positions);
        $readmemh({causal_directory,"/lookup_gold.hex"},causal_sizes);
        $readmemh({comparison_directory,"/raw.hex"},all_row_raw);
        $readmemh({comparison_directory,"/codes.hex"},all_row_codes);
        $readmemh({comparison_directory,"/units.hex"},all_row_units);
        row_position=0;
`else
        check((total_tokens==2 && batch_limit==1 && query_position==1) ||
            (total_tokens==281 && batch_limit==16 && query_position==615),"declared early/late trained geometry");
`endif
        $readmemh({fixture,"/activation.hex"},activation);$readmemh({fixture,"/weights.hex"},weights);
        $readmemh({fixture,"/angles_cos.hex"},cosines);$readmemh({fixture,"/angles_sin.hex"},sines);
        $readmemh({fixture,"/expected.hex"},expected);$readmemh({fixture,"/raw.hex"},raw);
        $readmemh({fixture,"/constants.hex"},constants);$readmemh({fixture,"/bias.hex"},biases);
        $readmemh({row_dir,"/cfg.hex"},row_config);$readmemh({row_dir,"/trained32_gold.hex"},raw_gold);
        $readmemh({row_dir,"/codes.hex"},code_gold);
`ifdef TRI_ORACLE_RETAINED_E2E_LIVE_SIZES
        if ($test$plusargs("ALL_QUERIES")) requested_rows=total_tokens;
`else
        if(total_tokens==281)$readmemh({row_dir,"/sizes.hex"},sizes);
        else for(int k=0;k<SLOTS;k++)sizes[k]=1;
        for(int k=0;k<total_tokens;k++)check(!$isunknown(sizes[k]) && sizes[k]>0 && sizes[k]<=1023,"positive causal size");
`endif
        trace_fd=$fopen(trace_path,"wb");code_fd=$fopen(code_path,"wb");check(trace_fd!=0 && code_fd!=0,"fresh actual captures");
`ifdef TRI_ORACLE_RETAINED_E2E_PREDICT_MASK
        load_prediction_vectors();
`endif
        repeat(5)@(negedge clk);rst_n=1;
`ifndef TRI_ORACLE_RETAINED_E2E_LIVE_SIZES
        row_valid=1;
`endif
        for(first=0;first<total_tokens;first+=batch_limit)begin
            logic [64:0] held_batch;
            tokens=total_tokens-first>batch_limit ? batch_limit:total_tokens-first;
            first_header=headers;first_beat=operand_beats;first_command=commands;first_job=jobs;first_write=writes;
            cfg_shift_biases='0;for(int t=0;t<tokens;t++)cfg_shift_biases[6*t+:6]=biases[first+t];
            @(negedge clk);cfg_valid=1;do @(posedge clk);while(cfg_ready!==1'b1);
            @(negedge clk);cfg_valid=0;angle_valid=1;
            for(angle_index=0;angle_index<tokens;angle_index++)begin
                do @(posedge clk);while(angle_ready!==1'b1);@(negedge clk);
            end
            angle_valid=0;wait(batch_done_valid===1'b1);@(negedge clk);
            check(!batch_done_error && batch_done_tag===TAG && batch_done_generation===GENERATION &&
                writes-first_write==40*tokens && writes==acks && !cache_write_rsp_valid &&
                jobs-first_job==20 && terminals==jobs && raw_values==64*acks,"real raw/ACK/terminal batch closure");
            held_batch={batch_done_error,batch_done_tag,batch_done_generation};
            repeat(3)begin @(negedge clk);check(batch_done_valid &&
                {batch_done_error,batch_done_tag,batch_done_generation}===held_batch && !frame_ready && projection_owned,
                "held batch Done cannot release attention before ACK");end
            batch_done_ready=1;@(negedge clk);batch_done_ready=0;#1ps;
            check(committed_valid && committed_first_slot===0 && committed_tokens===11'(first+tokens),"exact ACKed prefix");
            if(first+tokens<total_tokens)check(projection_owned && !frame_ready && !row_ready && rows_started==0,
                "first real commit cannot hand off an incomplete frame");
            $fflush(trace_fd);
            $display("RETAINED_FRAME_BATCH first=%0d tokens=%0d headers=%0d beats=%0d commands=%0d raw=%0d acks=%0d",first,tokens,
                headers-first_header,operand_beats-first_beat,commands-first_command,raw_values,writes);
        end
`ifdef TRI_ORACLE_RETAINED_E2E_LIVE_SIZES
        do @(negedge clk);while(frame_ready!==1'b1);
`ifdef TRI_ORACLE_RETAINED_E2E_PREDICT_MASK
        check_retained_heads();
`endif
        build_live_sizes();
`endif
        repeat(requested_rows) begin
`ifdef TRI_ORACLE_RETAINED_E2E_LIVE_SIZES
            if(requested_rows>1) active_rank=rows_checked;
            begin_row_checks();
            prepare_live_row();
            query_position=int'(live_position);
            @(negedge clk);row_valid=1;
`endif
            finish_row();
            $fflush(code_fd);
            frame_cache_reads+=cache_reads;
            frame_size_reads+=size_reads;
`ifdef TRI_ORACLE_RETAINED_E2E_LIVE_SIZES
            release_live_row();
`endif
            rows_checked++;
        end
        do @(negedge clk);while(retire_request_ready!==1'b1);retire_request=1;
        do @(posedge clk);while(retire_request_ready!==1'b1);@(negedge clk);retire_request=0;
        do @(negedge clk);while(projection_owned!==1'b1 || committed_valid!==1'b0);
        check(retire_acks==1 && !frame_ready && !reset_required && rows_started==requested_rows && rows_checked==requested_rows,"one real retirement and clean owner return");
`ifdef TRI_ORACLE_RETAINED_E2E_PREDICT_MASK
        check(pred_row_accepts==requested_rows && !prediction_valid,"all rows consumed live mask before retirement");
        $display("RETAINED_HEAD_MASK_RETIRED rows=%0d",pred_row_accepts);
`endif
        $fclose(trace_fd);$fclose(code_fd);
        $display("RETAINED_FRAME_E2E_PASS tokens=%0d batch=%0d query=%0d raw_dots=%0d cache_acks=%0d cache_reads=%0d sizes=%0d contexts=%0d codes=%0d cycles=%0d",
            total_tokens,batch_limit,active_rank,raw_values,acks,frame_cache_reads,frame_size_reads,
            2048*rows_checked,2048*rows_checked,cycles);$finish;
    end
endmodule
`default_nettype wire
