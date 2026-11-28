`timescale 1ns/1ps
`default_nettype none
module retained_position_boundaries_tb;
    logic clk=0,rst_n=0;
    always #5 clk=~clk;
    logic cfg_valid=0,cfg_ready,map_valid=0,map_ready,map_last=0,frame_valid,map_error;
    logic [31:0] cfg_tag=32'hab19,cfg_generation=0,req_tag=32'hab19,req_generation=0,rsp_tag,rsp_generation;
    logic [4:0] cfg_layer=19,req_layer=19,rsp_layer;
    logic [15:0] cfg_epoch=5,req_epoch=5,req_rank=0,rsp_rank,rsp_epoch;
    logic [10:0] cfg_frame_tokens=0,rsp_position;
    logic [9:0] cfg_image_start=0,map_index=0,map_origin=0;
    logic req_valid=0,req_ready,rsp_valid,rsp_ready=0,rsp_error;
    integer good=0,bad=0;
    tri_oracle_retained_position_map dut (.*);

    task automatic check(input logic value,input string message);
        if(value!==1'b1) $fatal(1,"POSITION_BOUNDARY_FAIL %s",message);
    endtask
    task automatic configure(input int tokens,input int prefix);
        @(negedge clk); cfg_valid=1; cfg_generation++; cfg_frame_tokens=11'(tokens); cfg_image_start=10'(prefix);
        do @(posedge clk); while(!cfg_ready);
        @(negedge clk); cfg_valid=0; req_generation=cfg_generation;
    endtask
    task automatic offer(input int slot,input int origin,input logic last);
        map_index=10'(slot); map_origin=10'(origin); map_last=last; map_valid=1;
        do @(posedge clk); while(!map_ready);
        @(negedge clk); map_valid=0;
    endtask
    task automatic query(input int rank,input int expected,input logic reject);
        @(negedge clk); req_rank=16'(rank); req_valid=1;
        do @(posedge clk); while(!req_ready);
        @(negedge clk); req_valid=0;
        while(!rsp_valid) @(negedge clk);
        repeat(3) begin
            check(rsp_valid && !cfg_ready && !req_ready && rsp_error===reject &&
                  rsp_position===11'(expected),"position/backpressure");
            check({rsp_tag,rsp_generation,rsp_layer,rsp_epoch,rsp_rank}===
                  {req_tag,req_generation,req_layer,req_epoch,req_rank},"response identity");
            @(negedge clk);
        end
        rsp_ready=1; @(negedge clk); rsp_ready=0;
        if(reject) bad++; else good++;
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        query(0,0,1);
        configure(1024,448);
        for(int i=0;i<576;i++) offer(i,i,i==575);
        check(frame_valid && !map_error,"all roots");
        query(0,0,0); query(447,447,0); query(448,448,0); query(511,511,0);
        query(512,512,0); query(1023,1023,0); query(448,448,0); query(1024,0,1);
        req_generation--; query(512,0,1); req_generation=cfg_generation;
        configure(1024,0);
        for(int i=0;i<576;i++) offer(i,0,i==575);
        check(frame_valid && !map_error,"one surviving root");
        query(0,0,0); query(1,576,0); query(1023,1598,0);
        // An alias cannot point to an earlier alias, even if that patch was a root in a previous frame.
        configure(1024,0);
        for(int i=0;i<576;i++) offer(i,(i==2)?1:0,i==575);
        check(!frame_valid && map_error,"alias to alias"); query(0,0,1);
        configure(575,0);
        for(int i=0;i<576;i++) offer(i,i,i==575);
        check(!frame_valid && map_error,"too many survivors"); query(0,0,1);
        configure(600,0); offer(0,0,1);
        check(!frame_valid && map_error,"early last"); query(0,0,1);
        configure(600,0);
        for(int i=0;i<576;i++) offer(i,i,0);
        offer(576,0,1);
        check(!frame_valid && map_error,"late last"); query(0,0,1);
        configure(600,0); offer(0,0,0); offer(2,0,1);
        check(!frame_valid && map_error,"skipped map index"); query(0,0,1);
        configure(0,0); check(!map_ready && map_error,"zero descriptor"); query(0,0,1);
        configure(1025,0); check(!map_ready && map_error,"overlarge descriptor"); query(0,0,1);
        configure(5,5); check(!map_ready && map_error,"no image capacity"); query(0,0,1);
        check(good==10 && bad==11,"case counts");
        $display("POSITION_BOUNDARIES_PASS accepted=%0d rejected=%0d last_rank=1023 max_original=1598",good,bad);
        $finish;
    end
    initial begin repeat(12000) @(posedge clk); $fatal(1,"POSITION_BOUNDARY_WATCHDOG"); end
endmodule
`default_nettype wire
