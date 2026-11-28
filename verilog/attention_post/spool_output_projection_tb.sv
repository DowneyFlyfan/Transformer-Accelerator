`timescale 1ns/1ps
`default_nettype none

// Saved attention accumulator boundary; everything after that boundary is real:
// calibrated spool, acknowledged archive, tensor390 and one physical fabric.
// Reference arrays are used only by passive comparisons, never by the provider.
module tri_oracle_spool_output_projection_tb;
    localparam logic [63:0] RAW_BASE=64'h10000000, CODE_BASE=64'h10004000;
    localparam logic [63:0] WEIGHT_BASE=64'h20000000, OUTPUT_BASE=64'h30000000;
    logic clk=0,rst_n=0;
    always #5 clk=~clk;
    logic cfg_valid,cfg_ready,cfg_error,context_valid,context_ready;
    logic [4:0] context_head;
    logic signed [8:0] context_unit;
    logic [2047:0] context_data;
    logic broker_done_valid,broker_done_ready;
    logic spool_done_valid,spool_done_ready,spool_done_error;
    logic [31:0] spool_done_tag;
    logic [15:0] spool_done_query,spool_done_epoch;
    logic signed [9:0] spool_done_unit;
    logic [287:0] configuration[4];
    logic [2047:0] heads[32];
    logic [63:0] weights[524288];
    logic [31:0] expected_raw[2048];
    logic [7:0] expected_codes[2048];
    byte unsigned scratch[8448],codes[2048],outputs[2048],staged[128];
    bit scratch_written[8448],codes_written[2048],outputs_written[2048];
    logic s_wr_req,s_wr_ready,s_wr_valid,s_wr_data_ready,s_wr_last,s_wr_rsp,s_wr_rsp_ready,s_wr_error;
    logic [63:0] s_wr_address,s_wr_data;
    logic [4:0] s_wr_length;
    logic s_rd_req,s_rd_ready,s_rd_rsp,s_rd_rsp_ready,s_rd_last,s_rd_error;
    logic [63:0] s_rd_address,s_rd_data;
    logic [4:0] s_rd_length;
    logic p_wr_req,p_wr_ready,p_wr_valid,p_wr_data_ready,p_wr_last,p_wr_rsp,p_wr_rsp_ready,p_wr_error;
    logic [63:0] p_wr_address,p_wr_data;
    logic [4:0] p_wr_length;
    logic p_rd_req,p_rd_ready,p_rd_rsp,p_rd_rsp_ready,p_rd_last,p_rd_error;
    logic [63:0] p_rd_address,p_rd_data;
    logic [4:0] p_rd_length;
    logic done_valid,done_ready,done_error,busy,fault,reset_required;
    logic [31:0] done_tag;
    logic [15:0] done_query,done_epoch;
    logic [63:0] done_code_base;
    logic [287:0] done_output_units;
    tri_oracle_fabric_owner_types::request_t fabric_request;
    tri_oracle_fabric_owner_types::response_t fabric_response;
    tri_oracle_wac_softmax_types::response_t unused_softmax;
    logic write_owned,ack_owned,write_projection,read_owned,read_projection;
    logic [63:0] write_address,read_address;
    integer write_length,write_beat,read_length,read_beat,ack_delay,read_delay;
    integer cycles,mode,spool_code_ack_bytes,output_ack_bytes,output_ack_count;
    integer raw_values,native_jobs,native_terminals,operand_headers,operand_beats,done_held;
    integer final_ack_edge,first_native_edge;
    integer raw_fd,code_fd,traffic_fd;
    string fixture,weight_file;

    function automatic void check(input logic condition,input string message);
        if(condition!==1'b1)$fatal(1,"SPOOL_O_ASSERT cycle=%0d mode=%0d %s",cycles,mode,message);
    endfunction
    function automatic logic [63:0] memory_word(input logic [63:0] address);
        logic [63:0] result;
        result=0;
        if(address>=WEIGHT_BASE && address<WEIGHT_BASE+4194304)begin
            check(address[2:0]===0,"aligned weight read");
            return weights[int'((address-WEIGHT_BASE)>>3)];
        end
        for(int lane=0;lane<8;lane++)begin
            if(address>=RAW_BASE && address+lane<RAW_BASE+8448)begin
                check(scratch_written[int'(address-RAW_BASE)+lane],"read actual ACKed raw context");
                result[lane*8+:8]=scratch[int'(address-RAW_BASE)+lane];
            end else if(address>=CODE_BASE && address+lane<CODE_BASE+2048)begin
                check(codes_written[int'(address-CODE_BASE)+lane],"read actual ACKed calibrated code");
                result[lane*8+:8]=codes[int'(address-CODE_BASE)+lane];
            end else $fatal(1,"SPOOL_O_UNKNOWN_READ %h",address);
        end
        return result;
    endfunction

    tri_oracle_context_spool spool(
        .clk,.rst_n,.cfg_valid,.cfg_ready,.cfg_error,.cfg_tag(32'h19002800),.cfg_query(16'd280),.cfg_epoch(16'h42f1),
        .cfg_spool_base(RAW_BASE),.cfg_code_base(CODE_BASE),.cfg_weight_units(configuration[1]),.cfg_output_units(configuration[2]),
        .context_valid,.context_ready,.context_tag(32'h19002800),.context_query(16'd280),.context_epoch(16'h42f1),
        .context_head,.context_unit,.context_data,.broker_done_valid,.broker_done_ready,.broker_done_error(1'b0),
        .done_valid(spool_done_valid),.done_ready(spool_done_ready),.done_error(spool_done_error),
        .done_tag(spool_done_tag),.done_query(spool_done_query),.done_epoch(spool_done_epoch),.done_unit(spool_done_unit),
        .wr_req_valid(s_wr_req),.wr_req_ready(s_wr_ready),.wr_address(s_wr_address),.wr_length(s_wr_length),
        .wr_data_valid(s_wr_valid),.wr_data_ready(s_wr_data_ready),.wr_data(s_wr_data),.wr_last(s_wr_last),
        .wr_rsp_valid(s_wr_rsp),.wr_rsp_ready(s_wr_rsp_ready),.wr_error(s_wr_error),
        .rd_req_valid(s_rd_req),.rd_req_ready(s_rd_ready),.rd_address(s_rd_address),.rd_length(s_rd_length),
        .rd_rsp_valid(s_rd_rsp),.rd_rsp_ready(s_rd_rsp_ready),.rd_data(s_rd_data),.rd_last(s_rd_last),.rd_error(s_rd_error)
    );
    tri_oracle_spool_output_projection_v1 dut(
        .clk,.rst_n,.cancel(1'b0),.owner_held(1'b1),
        .spool_done_valid,.spool_done_ready,.spool_done_error,.spool_done_tag,.spool_done_query,.spool_done_epoch,.spool_done_unit,
        .cfg_code_base(CODE_BASE),.cfg_code_bytes(64'd2048),.cfg_weight_base(WEIGHT_BASE),.cfg_weight_bytes(64'd4194304),
        .cfg_output_base(OUTPUT_BASE),.cfg_output_bytes(64'd2048),
        .cfg_weight_units(configuration[1]),.cfg_output_units(configuration[2]),
        .done_valid,.done_ready,.done_error,.done_tag,.done_query,.done_epoch,.done_code_base,.done_output_units,.busy,.fault,.reset_required,
        .rd_req_valid(p_rd_req),.rd_req_ready(p_rd_ready),.rd_address(p_rd_address),.rd_length(p_rd_length),
        .rd_rsp_valid(p_rd_rsp),.rd_rsp_ready(p_rd_rsp_ready),.rd_data(p_rd_data),.rd_last(p_rd_last),.rd_error(p_rd_error),
        .wr_req_valid(p_wr_req),.wr_req_ready(p_wr_ready),.wr_address(p_wr_address),.wr_length(p_wr_length),
        .wr_data_valid(p_wr_valid),.wr_data_ready(p_wr_data_ready),.wr_data(p_wr_data),.wr_last(p_wr_last),
        .wr_rsp_valid(p_wr_rsp),.wr_rsp_ready(p_wr_rsp_ready),.wr_error(p_wr_error),.fabric_request,.fabric_response
    );
    tri_oracle_compute_fabric #(.AGGREGATOR_SIGN_BANK(1),.AGGREGATOR_MERGE_TABLE(1),.LOCAL_TOKEN_SIZES(1),
        .LOCAL_TOKEN_MERGE(1),.CORE_STRIP_PREDICTOR(1),.CORE_HEAD_PREDICTOR(1)) fabric(
        .clk,.rst_n(fabric_request.rst_n),.load_valid(fabric_request.load_valid),.load_core(fabric_request.load_core),
        .load_kind(fabric_request.load_kind),.load_addr(fabric_request.load_addr),.load_data(fabric_request.load_data),
        .load_row_enable(fabric_request.load_rows),.load_error(fabric_response.load_error),
        .cmd_valid(fabric_request.cmd_valid),.cmd_ready(fabric_response.cmd_ready),.cmd_clusters(fabric_request.cmd_clusters),
        .cmd_weight(fabric_request.cmd_weight),.cmd_mask(fabric_request.cmd_mask),.cmd_activation(fabric_request.cmd_activation),
        .cmd_output(fabric_request.cmd_output),.cmd_accumulate(fabric_request.cmd_accumulate),.cmd_reduce(fabric_request.cmd_reduce),
        .core_score_select(fabric_request.core_select),.activation_reloaded(fabric_request.activation_reloaded),
        .out_valid(fabric_response.out_valid),.out_ready(fabric_request.out_ready),.out_output(fabric_response.out_output),
        .out_data(fabric_response.out_data),.softmax_request('0),.softmax_response(unused_softmax),
        .merge_sign_data('0),.merge_sign_control('0),.merge_sign_counts(),.merge_table_request('0),.merge_table_word(),
        .token_sizes_request('0),.token_sizes_response(),.merge_request('0),.merge_response(),
        .strip_rst_n(fabric_request.rst_n),.strip_request('0),.strip_response(),.head_request('0),.head_response()
    );

    always_comb begin
        s_wr_ready=rst_n && !busy && !write_owned && !ack_owned && cycles%5!=1;
        p_wr_ready=rst_n && busy && !write_owned && !ack_owned && cycles%5!=1;
        s_wr_data_ready=rst_n && write_owned && !write_projection && cycles%7!=2;
        p_wr_data_ready=rst_n && write_owned && write_projection && cycles%7!=2;
        s_wr_rsp=rst_n && ack_owned && !write_projection && ack_delay==0;
        p_wr_rsp=rst_n && ack_owned && write_projection && ack_delay==0;
        s_wr_error=0;p_wr_error=mode==1 && output_ack_count==3;
        s_rd_ready=rst_n && !busy && !read_owned && cycles%6!=2;
        p_rd_ready=rst_n && busy && !read_owned && cycles%6!=2;
        s_rd_rsp=rst_n && read_owned && !read_projection && read_delay==0;
        p_rd_rsp=rst_n && read_owned && read_projection && read_delay==0;
        s_rd_data=0;p_rd_data=0;
        if(read_owned)begin
            if(read_projection)p_rd_data=memory_word(read_address+64'(read_beat)*8);
            else s_rd_data=memory_word(read_address+64'(read_beat)*8);
        end
        s_rd_last=read_beat==read_length-1;p_rd_last=s_rd_last;
        s_rd_error=0;p_rd_error=0;
    end
    always @(posedge clk) begin : acknowledged_memory_and_observers
        logic [63:0] address,data;
        if(!rst_n)begin
            cycles<=0;write_owned<=0;ack_owned<=0;read_owned<=0;
            write_projection<=0;read_projection<=0;write_beat<=0;read_beat<=0;
            ack_delay<=0;read_delay<=0;spool_code_ack_bytes<=0;output_ack_bytes<=0;output_ack_count<=0;
            raw_values<=0;native_jobs<=0;native_terminals<=0;operand_headers<=0;operand_beats<=0;
            first_native_edge<=0;final_ack_edge<=0;done_held<=0;
            foreach(scratch_written[i])scratch_written[i]=0;
            foreach(codes_written[i])codes_written[i]=0;
            foreach(outputs_written[i])outputs_written[i]=0;
        end else begin
            cycles<=cycles+1;check(cycles<5000000,"finite clock deadline");
            if((s_wr_req&&s_wr_ready)||(p_wr_req&&p_wr_ready))begin
                check(!write_owned&&!ack_owned,"one physical write owner");
                write_projection<=busy;write_address<=busy?p_wr_address:s_wr_address;
                write_length<=int'(busy?p_wr_length:s_wr_length);write_beat<=0;write_owned<=1;
                if(busy)check(p_wr_length===5'd8 && p_wr_address===OUTPUT_BASE+64'(output_ack_count)*64,
                    "every real O output write exact address/order");
            end
            if((s_wr_valid&&s_wr_data_ready)||(p_wr_valid&&p_wr_data_ready))begin
                data=write_projection?p_wr_data:s_wr_data;
                check(write_owned && (write_projection?p_wr_last:s_wr_last)===(write_beat==write_length-1),"write data owner/LAST");
                for(int i=0;i<8;i++)staged[write_beat*8+i]=data[i*8+:8];
                if(write_beat==write_length-1)begin write_owned<=0;ack_owned<=1;ack_delay<=write_projection&&output_ack_count==31?23:3;end
                else write_beat<=write_beat+1;
            end
            if(ack_owned&&ack_delay>0)ack_delay<=ack_delay-1;
            if((s_wr_rsp&&s_wr_rsp_ready)||(p_wr_rsp&&p_wr_rsp_ready))begin
                check(ack_owned,"one owned ACK");ack_owned<=0;
                if(!write_projection || !p_wr_error)for(int i=0;i<write_length*8;i++)begin
                    address=write_address+64'(i);
                    if(write_projection)begin
                        check(address>=OUTPUT_BASE&&address<OUTPUT_BASE+2048,"O write extent");
                        check(!outputs_written[int'(address-OUTPUT_BASE)],"one O write per byte");
                        outputs[int'(address-OUTPUT_BASE)]=staged[i];outputs_written[int'(address-OUTPUT_BASE)]=1;
                        $fwrite(code_fd,"%c",staged[i]);
                        check(staged[i]===expected_codes[int'(address-OUTPUT_BASE)],"every ACKed O code independent integer reference");
                    end else if(address>=RAW_BASE&&address<RAW_BASE+8448)begin scratch[int'(address-RAW_BASE)]=staged[i];scratch_written[int'(address-RAW_BASE)]=1;end
                    else if(address>=CODE_BASE&&address<CODE_BASE+2048)begin codes[int'(address-CODE_BASE)]=staged[i];codes_written[int'(address-CODE_BASE)]=1;end
                    else $fatal(1,"UNKNOWN_WRITE_ADDRESS");
                end
                if(write_projection)begin
                    output_ack_count<=output_ack_count+1;
                    if(!p_wr_error)output_ack_bytes<=output_ack_bytes+write_length*8;
                    final_ack_edge<=cycles;
                    $display("SPOOL_O_WRITE_ACK index=%0d address=%016h bytes=%0d error=%b",output_ack_count,write_address,write_length*8,p_wr_error);
                    $fflush();
                end else if(write_address>=CODE_BASE&&write_address<CODE_BASE+2048)spool_code_ack_bytes<=spool_code_ack_bytes+write_length*8;
            end
            if((s_rd_req&&s_rd_ready)||(p_rd_req&&p_rd_ready))begin
                check(!read_owned,"one read owner");read_owned<=1;read_projection<=busy;
                read_address<=busy?p_rd_address:s_rd_address;read_length<=int'(busy?p_rd_length:s_rd_length);
                read_beat<=0;read_delay<=2;
                if(busy)begin
                    operand_headers<=operand_headers+1;
                    for(int b=7;b>=0;b--) $fwrite(traffic_fd,"%c",p_rd_address[b*8+:8]);
                    $fwrite(traffic_fd,"%c",8'(p_rd_length));
                    check($ftell(traffic_fd)==9*(operand_headers+1),"complete actual operand header transcript");
                end
            end
            if(read_owned&&read_delay>0)read_delay<=read_delay-1;
            if((s_rd_rsp&&s_rd_rsp_ready)||(p_rd_rsp&&p_rd_rsp_ready))begin
                check(read_owned,"owned read response");
                if(read_projection)operand_beats<=operand_beats+1;
                // Exercise actual per-beat stalls in the first four native
                // bursts; subsequent bursts stream. Request and write stalls
                // remain active throughout the complete trained computation.
                if(read_beat==read_length-1)read_owned<=0;else begin read_beat<=read_beat+1;read_delay<=read_projection&&operand_headers>4?0:cycles%3;end
            end
            if(dut.tensor_cfg_valid&&dut.tensor_cfg_ready)begin
                check(spool_code_ack_bytes==2048&&!write_owned&&!ack_owned,"actual complete code ACK archive before O");
                check(dut.tensor_cfg_count===8'd128,"aligned actual O job128");
                native_jobs<=native_jobs+1;if(native_jobs==0)first_native_edge<=cycles;
            end
            if(dut.tensor_out_valid&&dut.tensor_out_ready)begin
                for(int i=0;i<128;i++)begin
                    check(dut.tensor_out_data[i*32+:32]===expected_raw[native_terminals*128+i],"all actual raw tensor dots");
                    for(int b=0;b<4;b++)$fwrite(raw_fd,"%c",dut.tensor_out_data[i*32+b*8+:8]);
                end
                check($ftell(raw_fd)==4*(raw_values+128),"complete actual raw-dot transcript");
                raw_values<=raw_values+128;
            end
            if(dut.tensor_done_valid&&dut.tensor_done_ready)begin check(!dut.tensor_done_error,"actual tensor healthy terminal");native_terminals<=native_terminals+1;end
            if(done_valid&&!done_ready)begin
                done_held<=done_held+1;
                if(mode==0)check(output_ack_bytes==2048&&output_ack_count==32&&raw_values==2048&&native_terminals==16&&cycles>final_ack_edge,
                    "success strictly after all actual terminals and final ACK");
            end
        end
    end
    initial begin
        cfg_valid=0;context_valid=0;broker_done_valid=0;done_ready=0;context_head=0;context_unit=0;context_data=0;
        mode=0;void'($value$plusargs("MODE=%d",mode));check(mode==0||mode==1,"declared finite mode");
        if(!$value$plusargs("FIXTURE=%s",fixture)||!$value$plusargs("WEIGHTS=%s",weight_file))$fatal(1,"fixture arguments required");
        raw_fd=$fopen("actual_O_raw.bin","wb");code_fd=$fopen("actual_O_codes.bin","wb");traffic_fd=$fopen("actual_O_traffic.bin","wb");
        check(raw_fd!=0&&code_fd!=0&&traffic_fd!=0,"fresh output transcripts");
        $readmemh({fixture,"/head_context.hex"},heads);$readmemh({fixture,"/config.hex"},configuration);
        $readmemh({fixture,"/expected_raw.hex"},expected_raw);$readmemh({fixture,"/expected_codes.hex"},expected_codes);$readmemh(weight_file,weights);
        repeat(4)@(negedge clk);rst_n=1;@(negedge clk);cfg_valid=1;
        do @(posedge clk);while(!cfg_ready);@(negedge clk);cfg_valid=0;
        for(int head=0;head<32;head++)begin
            @(negedge clk);context_head=5'(head);context_data=heads[head];context_unit=$signed(configuration[0][head*9+:9]);context_valid=1;
            do @(posedge clk);while(!context_ready);@(negedge clk);context_valid=0;
        end
        @(negedge clk);broker_done_valid=1;do @(posedge clk);while(!broker_done_ready);@(negedge clk);broker_done_valid=0;
        wait(done_valid);repeat(9)@(negedge clk);
        check(done_tag===32'h19002800&&done_query===16'd280&&done_epoch===16'h42f1,"held publication identity");
        check(done_code_base===OUTPUT_BASE&&done_output_units===configuration[2],"held genuine O codebase and all32 signed9 output units");
        if(mode==0)begin
            check(done_error===0&&fault===0&&reset_required===0&&output_ack_bytes==2048&&native_jobs==16,"healthy real seam endpoint");
            for(int i=0;i<2048;i++)check(outputs_written[i]&&outputs[i]===expected_codes[i],"all physical output bytes");
        end else check(done_error===1&&fault===1&&reset_required===1&&output_ack_bytes<2048,"failed actual write ACK prevents publication");
        done_ready=1;@(posedge clk);@(negedge clk);done_ready=0;
        $fclose(raw_fd);$fclose(code_fd);$fclose(traffic_fd);
        $display("SPOOL_O_PASS mode=%0d common_unit=%0d jobs=%0d terminals=%0d raw_values=%0d output_ACKs=%0d output_bytes=%0d operand_headers=%0d operand_beats=%0d held_done=%0d",mode,$signed(configuration[3][9:0]),native_jobs,native_terminals,raw_values,output_ack_count,output_ack_bytes,operand_headers,operand_beats,done_held);
        $finish;
    end
endmodule
`default_nettype wire
