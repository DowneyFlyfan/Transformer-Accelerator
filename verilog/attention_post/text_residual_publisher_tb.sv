`timescale 1ns/1ps
`default_nettype none

// Start each row at the archived, calibrated attention input. Expected output
// arrays never drive a response. One real tensor engine and physical fabric
// compute every O dot for both the prefix and suffix compact query.
module text_residual_publisher_tb;
    localparam logic [63:0] CTX=64'h10000000, W=64'h20000000, O=64'h30000000;
    localparam logic [63:0] SRC=64'h40000000, DST=64'h50000000;
    localparam logic [15:0] EPOCH=16'h42f1;
    logic clk=0, rst_n=0;
    always #5 clk=~clk;
    int sample=0, fault_mode=0;
    wire [15:0] query = sample == 0 ? 16'd0 : 16'd246;
    wire [31:0] tag = 32'h19000000 + 32'(query);
    wire [63:0] source_slot = SRC + (64'(query)<<14);
    wire [63:0] target_slot = DST + (64'(query)<<13);
    logic [287:0] units[5]; // weights, outputs, q0 context, q246 context, source
    logic [63:0] contexts[512], sources[4096], weights[524288], archived_O[256];
    bit written_O[256];
    logic start=0, start_ready, projected_valid, projected_ready, projected_error;
    logic [31:0] projected_tag, done_tag;
    logic [15:0] projected_query, projected_epoch, done_query, done_epoch;
    logic [63:0] projected_base, done_target_base;
    logic [287:0] projected_units;
    logic done_valid, done_ready=0, done_error, busy, fault, reset_required;
    logic [7:0] done_acks;
    tri_oracle_fabric_owner_types::request_t fabric_request;
    tri_oracle_fabric_owner_types::response_t fabric_response;
    tri_oracle_wac_softmax_types::response_t unused_softmax;

    typedef struct packed {
        logic rh, rr, wh, wd, wl, ack;
        logic [4:0] rn, wn;
        logic [63:0] ra, wa, data;
    } request_t;
    request_t p, t, bus;
    logic read_pending, write_pending, ack_pending;
    logic [63:0] rbase, wbase, response_data, staged[8];
    int cycles=0, rindex, rcount, windex, wcount, delay_ack;
    int text_reads=0, projection_acks=0, text_acks=0, native_jobs=0, native_packets=0;
    int fd_dot, fd_code, fd_line;
    wire read_ready = rst_n && !read_pending && cycles%5 != 1;
    wire read_valid = read_pending;
    wire read_last = rindex == rcount-1;
    wire write_ready = rst_n && !write_pending && !ack_pending && cycles%5 != 3;
    wire data_ready = write_pending && cycles%11 != 4;
    wire ack_valid = ack_pending && delay_ack==0;
    wire bad_ack = fault_mode==1 && sample==1 && busy && text_acks==127;


`define TEXT_TEST_MEMORY(request, selected) \
    .rd_req_valid(request.rh), .rd_req_ready((selected) && read_ready), \
    .rd_address(request.ra), .rd_length(request.rn), .rd_rsp_ready(request.rr), \
    .rd_rsp_valid((selected) && read_valid), .rd_data(response_data), .rd_last(read_last), .rd_error(1'b0), \
    .wr_req_valid(request.wh), .wr_req_ready((selected) && write_ready), .wr_address(request.wa), .wr_length(request.wn), \
    .wr_data_valid(request.wd), .wr_data_ready((selected) && data_ready), .wr_data(request.data), .wr_last(request.wl), \
    .wr_rsp_valid((selected) && ack_valid), .wr_rsp_ready(request.ack), .wr_error(bad_ack)

`ifdef TRI_ORACLE_TEST_MIXED_OUTPUT_ROW
    `include "verilog/attention_post/text_shared_output_row_checks.svh"
    `define TEXT_PROJECTOR mixed.projector
`else
    assign bus=busy ? t : p;
    wire [31:0] expected_done_tag=tag;
    wire [15:0] expected_done_epoch=EPOCH;
    `define TEXT_PROJECTOR projector
    tri_oracle_spool_output_projection_v1 projector (
        .clk,.rst_n,.cancel(1'b0),.owner_held(1'b1),
        .spool_done_valid(start),.spool_done_ready(start_ready),.spool_done_error(1'b0),
        .spool_done_tag(tag),.spool_done_query(query),.spool_done_epoch(EPOCH),.spool_done_unit($signed(units[2+sample][9:0])),
        .cfg_code_base(CTX),.cfg_code_bytes(64'd2048),.cfg_weight_base(W),.cfg_weight_bytes(64'd4194304),
        .cfg_output_base(O),.cfg_output_bytes(64'd2048),.cfg_weight_units(units[0]),.cfg_output_units(units[1]),
        .done_valid(projected_valid),.done_ready(projected_ready),.done_error(projected_error),
        .done_tag(projected_tag),.done_query(projected_query),.done_epoch(projected_epoch),
        .done_code_base(projected_base),.done_output_units(projected_units),
        .busy(),.fault(),.reset_required(),.fabric_request,.fabric_response, `TEXT_TEST_MEMORY(p, !busy)
    );
    tri_oracle_text_residual_publisher_v1 publisher (
        .clk,.rst_n,.cancel(1'b0),.owner_held(1'b1),
        .projection_done_valid(projected_valid),.projection_done_ready(projected_ready),.projection_done_error(projected_error),
        .projection_done_tag(projected_tag),.projection_done_query(projected_query),.projection_done_epoch(projected_epoch),
        .projection_done_code_base(projected_base),.projection_done_output_units(projected_units),
        .cfg_tag(tag),.cfg_query(query),.cfg_epoch(EPOCH),.cfg_projection_base(O),
        .cfg_frame_tokens(16'd281),.cfg_image_start(16'd5),.cfg_image_rows(16'd241),
        .cfg_source_base(SRC),.cfg_source_bytes(64'd4603904),.cfg_target_base(DST),.cfg_target_bytes(64'd2301952),
        .cfg_source_unit($signed(units[4][9:0])),.done_valid,.done_ready,.done_error,.done_tag,.done_query,
        .done_epoch,.done_target_base,.done_acks,.busy,.fault,.reset_required, `TEXT_TEST_MEMORY(t, busy)
    );
`endif
`undef TEXT_TEST_MEMORY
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

    task automatic check(input logic good, input string explanation);
        if (good !== 1'b1) $fatal(1,"TEXT_RESULT cycle=%0d q=%0d %s",cycles,query,explanation);
    endtask
    task automatic emit_word(input int fd, input logic [63:0] value);
        for (int b=0; b<8; b++) $fwrite(fd,"%c",value[b*8+:8]);
    endtask
    function automatic logic [63:0] load_word(input logic [63:0] addr);
        if (addr>=CTX && addr<CTX+2048) return contexts[256*sample+int'((addr-CTX)>>3)];
        if (addr>=W && addr<W+4194304) return weights[int'((addr-W)>>3)];
        if (addr>=O && addr<O+2048) return archived_O[int'((addr-O)>>3)];
        if (addr>=source_slot && addr<source_slot+16384) return sources[2048*sample+int'((addr-source_slot)>>3)];
        return 'x;
    endfunction
    assign response_data = read_pending ? load_word(rbase+64'(rindex)*8) : 0;

    assert property (@(posedge clk) disable iff (!rst_n) bus.rh && !read_ready |=> bus.rh && $stable({bus.ra,bus.rn}))
        else $fatal(1,"TEXT_UNSTABLE read header");
    assert property (@(posedge clk) disable iff (!rst_n) bus.wh && !write_ready |=> bus.wh && $stable({bus.wa,bus.wn}))
        else $fatal(1,"TEXT_UNSTABLE write header");
    assert property (@(posedge clk) disable iff (!rst_n) bus.wd && !data_ready |=> bus.wd && $stable({bus.data,bus.wl}))
        else $fatal(1,"TEXT_UNSTABLE write payload");

    always @(posedge clk) if (rst_n) begin : peer
        int index;
        cycles <= cycles+1;
        check(cycles < 5000000,"finite deadline");
        if (bus.rh && read_ready) begin
            check(bus.rn>0 && bus.ra[2:0]==0 && !read_pending,"single aligned read");
            if (busy) begin
                if (text_reads%2==0) begin
                    check(bus.rn==1 && bus.ra==O+64'(text_reads/2)*8,"read this actual projected strip");
                    check(written_O[text_reads/2],"read a physically acknowledged projected code word");
                end else check(bus.rn==8 && bus.ra==source_slot+64'(text_reads/2)*64,"read this compact full-precision strip");
                text_reads <= text_reads+1;
            end else check((bus.ra>=CTX && bus.ra+64'(bus.rn)*8<=CTX+2048) ||
                           (bus.ra>=W && bus.ra+64'(bus.rn)*8<=W+4194304),"actual projection operand");
            rbase<=bus.ra; rcount<=int'(bus.rn); rindex<=0; read_pending<=1;
        end
        if (read_valid && bus.rr) begin
            if (read_last) read_pending<=0;
            else rindex<=rindex+1;
        end
        if (bus.wh && write_ready) begin
            check(bus.wn==8 && bus.wa==(busy ? target_slot+64'(text_acks)*64 : O+64'(projection_acks)*64),
                  "one ordered 64-byte write in the compact destination");
            check(busy ? text_acks<128 : projection_acks<32,"bounded output extent");
            write_pending<=1; wbase<=bus.wa; wcount<=int'(bus.wn); windex<=0;
        end
        if (bus.wd && data_ready) begin
            check(bus.wl===(windex==wcount-1) && !$isunknown(bus.data),"finite real write data and LAST");
            staged[windex]<=bus.data;
            if (bus.wl) begin
                write_pending<=0; ack_pending<=1;
                delay_ack<=busy && text_acks==127 ? 29 : 2;
            end else windex<=windex+1;
        end
        if (ack_pending && delay_ack>0) delay_ack<=delay_ack-1;
        if (ack_valid && bus.ack) begin
            ack_pending<=0;
            if (!busy) projection_acks<=projection_acks+1;
            else if (!bad_ack) text_acks<=text_acks+1;
            if (!bad_ack) for (int i=0; i<8; i++) begin
                if (busy) emit_word(fd_line,staged[i]);
                else begin
                    index=int'((wbase-O)>>3)+i;
                    check(!written_O[index],"single physical O write");
                    archived_O[index]<=staged[i]; written_O[index]<=1;
                    emit_word(fd_code,staged[i]);
                end
            end
        end
        if (`TEXT_PROJECTOR.tensor_cfg_valid && `TEXT_PROJECTOR.tensor_cfg_ready) native_jobs<=native_jobs+1;
        if (`TEXT_PROJECTOR.tensor_out_valid && `TEXT_PROJECTOR.tensor_out_ready) begin
            check(`TEXT_PROJECTOR.tensor_out_count===8'd128 && `TEXT_PROJECTOR.tensor_out_last===1 &&
                  !$isunknown(`TEXT_PROJECTOR.tensor_out_data[4095:0]),"128 finite computed channels");
            native_packets<=native_packets+1;
            for (int i=0; i<128; i++)
                for (int b=0; b<4; b++) $fwrite(fd_dot,"%c",`TEXT_PROJECTOR.tensor_out_data[i*32+b*8+:8]);
        end
        if (projected_valid && projected_ready)
            check(!projected_error && projected_tag==tag && projected_query==query && projected_epoch==EPOCH &&
                  projected_base==O && projected_units===units[1] && projection_acks==32 &&
                  native_jobs==16 && native_packets==16 && !ack_pending && !write_pending && !read_pending,
                  "genuine complete O handoff only after 32 successful writes");
    end

    initial begin : exercise
        string fixture, weight_file;
        check($value$plusargs("FIXTURE=%s",fixture),"fixture directory");
        check($value$plusargs("WEIGHTS=%s",weight_file),"trained weight file");
        void'($value$plusargs("FAULT=%d",fault_mode));
        check(fault_mode==0 || fault_mode==1,"declared mode");
        $readmemh({fixture,"/context.hex"},contexts);
        $readmemh(weight_file,weights);
        $readmemh({fixture,"/source.hex"},sources);
        $readmemh({fixture,"/units.hex"},units);
        fd_dot=$fopen("actual_dots.bin","wb"); fd_code=$fopen("actual_codes.bin","wb"); fd_line=$fopen("actual_lines.bin","wb");
        check(fd_dot && fd_code && fd_line,"actual evidence file descriptors");
        repeat(3) @(negedge clk); rst_n=1;
        for (int row=0; row<2; row++) begin
            @(negedge clk);
            sample=row; text_reads=0; projection_acks=0; text_acks=0; native_jobs=0; native_packets=0;
            foreach (written_O[i]) written_O[i]=0;
`ifdef TRI_ORACLE_TEST_MIXED_OUTPUT_ROW
            configure_mixed();
`endif
            start=1;
            do @(posedge clk); while (!start_ready);
            @(negedge clk); start=0;
            wait(done_valid===1'b1);
            repeat(8) begin
                @(negedge clk);
                check(done_valid && done_tag===expected_done_tag && done_query===query && done_epoch===expected_done_epoch &&
                      done_target_base===target_slot && done_acks===8'(text_acks) &&
                      text_reads==512 && projected_valid===0 && !bus.rh && !bus.wh && !bus.wd &&
                      !read_pending && !write_pending && !ack_pending,"held, quiescent text terminal");
                if (row==1 && fault_mode==1) check(done_error && fault && reset_required && text_acks==127,"last write rejected");
                else check(!done_error && !fault && !reset_required && text_acks==128,"all 128 accepted writes");
            end
            $display("TEXT_ROW query=%0d projection_acks=%0d reads=%0d writes=%0d jobs=%0d packets=%0d error=%0d",
                query,projection_acks,text_reads,text_acks,native_jobs,native_packets,done_error);
            done_ready=1; @(posedge clk); @(negedge clk); done_ready=0;
`ifdef TRI_ORACLE_TEST_MIXED_OUTPUT_ROW
            if(row==1 && fault_mode==1) check(mixed_active && reset_required && !mixed_cfg_ready && !done_valid,"failed production row needs reset");
            else check(!mixed_active && mixed_cfg_ready && !done_valid,"retired production row");
`else
            if (row==1 && fault_mode==1) check(busy && reset_required && !projected_ready && !done_valid,"failed endpoint needs reset");
            else check(!busy && projected_ready && !done_valid,"retired clean endpoint");
`endif
        end
        $fclose(fd_dot); $fclose(fd_code); $fclose(fd_line);
        $display("TEXT_DONE mode=%0d",fault_mode); $finish;
    end
    initial begin
        read_pending=0; write_pending=0; ack_pending=0;
        rbase=0; wbase=0; rindex=0; rcount=0; windex=0; wcount=0; delay_ack=0;
    end
`undef TEXT_PROJECTOR
endmodule
`default_nettype wire
