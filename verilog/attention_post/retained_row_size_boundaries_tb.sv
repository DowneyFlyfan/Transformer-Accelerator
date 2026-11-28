`timescale 1ns/1ps
`default_nettype none
module retained_row_size_boundaries_tb;
    logic clk=0,rst_n=0;
    always #5 clk=~clk;
    logic cfg_valid=0,cfg_ready,map_valid=0,map_ready,map_last=0,frame_valid,map_error;
    logic [31:0] cfg_tag=19,cfg_generation=0,prepare_tag=19,prepare_generation=0;
    logic [4:0] cfg_layer=19,prepare_layer=19;
    logic [15:0] cfg_epoch=91,prepare_epoch=91,prepare_query=0;
    logic [10:0] cfg_frame_tokens=1024,prepared_position;
    logic [9:0] cfg_image_start=448,map_index=0,map_origin=0;
    logic prepare_valid=0,prepare_ready,prepared,prepared_error,release_valid=0,release_ready;
    logic native_query_valid,native_query_ready=0,native_size_valid=0,native_size_ready,native_size_last=0,native_error=0;
    logic [9:0] native_query_position,native_size_count=0;
    logic size_req_valid=0,size_req_ready,size_rsp_valid,size_rsp_ready=0,size_rsp_error;
    logic [31:0] size_req_tag=19,size_req_generation=0,size_rsp_tag,size_rsp_generation;
    logic [4:0] size_req_layer=19,size_rsp_layer;
    logic [15:0] size_req_epoch=91,size_req_query=0,size_rsp_epoch,size_rsp_query;
    logic [10:0] size_req_position=0,size_rsp_position;
    logic [9:0] size_req_slot=0,size_rsp_slot,size_rsp_size;
    tri_oracle_retained_row_sizes dut(.*);
    integer good=0,bad=0;
    task automatic check(input logic ok,input string msg);
        if(ok!==1'b1) $fatal(1,"SIZE_BOUNDARY_FAIL %s",msg);
    endtask
    task automatic load_frame(input bit all_roots);
        @(negedge clk); cfg_image_start=all_roots ? 448 : 0; cfg_generation++; cfg_valid=1;
        do @(posedge clk); while(!cfg_ready);
        @(negedge clk); cfg_valid=0;
        for(int i=0;i<576;i++) begin
            map_valid=1; map_index=10'(i); map_origin=all_roots ? 10'(i) : 0; map_last=i==575;
            do @(posedge clk); while(!map_ready);
            @(negedge clk);
        end
        map_valid=0; prepare_generation=cfg_generation; size_req_generation=cfg_generation;
        check(frame_valid && !map_error,"frame commit");
    endtask
    task automatic prepare(input int rank);
        @(negedge clk); prepare_query=16'(rank); prepare_valid=1;
        do @(posedge clk); while(!prepare_ready);
        @(negedge clk); prepare_valid=0; size_req_query=16'(rank);
    endtask
    task automatic start_walk(input int original_patch);
        while(!native_query_valid) @(negedge clk);
        repeat(2) begin
            check(native_query_valid && native_query_position===10'(original_patch) && !prepared,"held bank request");
            @(negedge clk);
        end
        native_query_ready=1; @(negedge clk); native_query_ready=0;
    endtask
    task automatic count(input int value,input bit last);
        native_size_count=10'(value); native_size_valid=1; native_size_last=last;
        do @(posedge clk); while(!native_size_ready);
        @(negedge clk); native_size_valid=0;
    endtask
    task automatic verdict(input int pos,input bit failed);
        while(!prepared) @(negedge clk);
        check(prepared_error===failed && prepared_position===11'(pos) && !cfg_ready && !prepare_ready,"prepared result");
        size_req_position=11'(pos);
        if(failed) begin check(!size_req_ready,"failed row served a size"); bad++; end
        else good++;
    endtask
    task automatic lookup(input int slot,input int expected);
        size_req_slot=10'(slot); size_req_valid=1;
        do @(posedge clk); while(!size_req_ready);
        @(negedge clk); size_req_valid=0; release_valid=1;
        repeat(3) begin
            check(!release_ready && size_rsp_valid && !size_rsp_error && size_rsp_size===10'(expected) &&
                  {size_rsp_query,size_rsp_tag,size_rsp_generation,size_rsp_epoch,size_rsp_layer,size_rsp_slot,size_rsp_position}===
                  {size_req_query,size_req_tag,size_req_generation,size_req_epoch,size_req_layer,size_req_slot,size_req_position},
                  "pending size response blocks retirement");
            @(negedge clk);
        end
        release_valid=0; size_rsp_ready=1; @(negedge clk); size_rsp_ready=0;
    endtask
    task automatic release_row;
        check(release_ready,"release after lookup drain");
        release_valid=1; @(negedge clk); release_valid=0;
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        load_frame(1); prepare(1023); start_walk(575);
        for(int i=0;i<576;i++) count(1,i==575);
        verdict(1023,0); lookup(0,1); lookup(512,1); lookup(1023,1); release_row();
        load_frame(0); prepare(1023); start_walk(575); count(576,1);
        verdict(1598,0); lookup(0,576); lookup(1,1); lookup(1023,1); release_row();
        prepare(1023); start_walk(575); count(575,1); verdict(1598,1); release_row();
        prepare(1023); start_walk(575); count(0,1); verdict(1598,1); release_row();
        prepare(1023); start_walk(575); count(576,0); count(1,1); verdict(1598,1); release_row();
        load_frame(1); prepare(1023); start_walk(575); count(1,1); verdict(1023,1); release_row();
        prepare(1023); start_walk(575); native_error=1; @(negedge clk); native_error=0;
        verdict(1023,1); release_row();
        prepare(447); verdict(447,0); check(!native_query_valid,"prefix must bypass bank walk"); lookup(447,1); release_row();
        check(good==3 && bad==5,"missing checks");
        $display("ROW_SIZE_BOUNDARIES_PASS healthy=3 rejected=5 lookups=7 roots=576 max_key=1023");
        $finish;
    end
    initial begin
        repeat(14000) @(posedge clk);
        $fatal(1,"SIZE_BOUNDARY_WATCHDOG good=%0d bad=%0d map=%0d frame=%b map_error=%b cfg=%b/%b prepare=%b/%b rank=%0d prepared=%b/%b pos=%0d walk=%b/%b count=%b/%b last=%b lookup=%b/%b response=%b/%b release=%b/%b",
               good,bad,map_index,frame_valid,map_error,cfg_valid,cfg_ready,prepare_valid,prepare_ready,prepare_query,
               prepared,prepared_error,prepared_position,native_query_valid,native_query_ready,native_size_valid,
               native_size_ready,native_size_last,size_req_valid,size_req_ready,size_rsp_valid,size_rsp_ready,release_valid,release_ready);
    end
endmodule
`default_nettype wire
