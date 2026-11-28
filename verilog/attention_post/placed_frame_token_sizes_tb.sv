`timescale 1ns/1ps
`default_nettype none
module placed_causal_cluster_tb;
    logic clk=0, rst_n=0;
    always #20 clk=!clk;
    logic merge_cfg_valid=0,merge_cfg_new_image=0,merge_sign_valid=0,merge_done_ready=0;
    logic [11:0] merge_threshold=1536;
    wire merge_cfg_ready,merge_sign_ready,merge_map_valid,merge_map_last,merge_done_valid,merge_done_error;
    wire [9:0] merge_map_origin,merge_map_index;
    logic [2047:0] sign_data='0;
    wire size_frame_valid,size_query_valid,size_out_ready;
    wire [9:0] size_query_position;
    wire size_frame_ready,size_map_ready,size_query_ready,size_out_valid,size_out_last,size_error;
    wire [9:0] size_out_count;
    integer cycles=0;
    wire allow_map = (cycles%11!=4);
    wire merge_map_ready,bank_valid,bank_last;
    wire [9:0] bank_origin;
    wire size_map_valid=bank_valid && allow_map;
    wire size_map_last=bank_last;
    wire [9:0] size_map_origin=bank_origin;
    logic cfg_valid=0,cfg_retain=0,prepare_valid=0,release_valid=0,req_valid=0,rsp_ready=0;
    wire cfg_ready,frame_valid,prepare_ready,prepared,prepared_error,map_error,release_ready,drained;
    wire [10:0] position;
    logic [15:0] rank=0;
    logic [9:0] slot=0;
    logic bad=0;
    wire req_ready,rsp_valid,rsp_error;
    wire [9:0] rsp_size,rsp_slot;
    wire [10:0] rsp_position;
    wire [31:0] rsp_tag,rsp_generation;
    wire [15:0] rsp_query,rsp_epoch;
    wire [4:0] rsp_layer;
    tri_oracle_frame_token_sizes service(
        .clk,.rst_n,.cfg_valid,.cfg_ready,.cfg_retain,.cfg_tag(32'd7),.cfg_generation(32'd9),
        .cfg_layer(5'd19),.cfg_epoch(16'd5),.cfg_image_start(10'd5),.cfg_frame_tokens(11'd281),
        .bank_frame_valid(size_frame_valid),.bank_frame_ready(size_frame_ready),
        .merge_valid(merge_map_valid),.merge_ready(merge_map_ready),.merge_index(merge_map_index),
        .merge_origin(merge_map_origin),.merge_last(merge_map_last),.bank_valid,.bank_ready(size_map_ready && allow_map),
        .bank_origin,.bank_last,.map_drained(drained),.frame_valid,.map_error,
        .prepare_valid,.prepare_ready,.prepare_tag(32'd7),.prepare_generation(32'd9),.prepare_layer(5'd19),
        .prepare_epoch(16'd5),.prepare_query(rank),.prepared,.prepared_error,.prepared_position(position),.release_valid,.release_ready,
        .native_query_valid(size_query_valid),.native_query_ready(size_query_ready),.native_query_position(size_query_position),
        .native_size_valid(size_out_valid),.native_size_ready(size_out_ready),.native_size_count(size_out_count),
        .native_size_last(size_out_last),.native_error(size_error),
        .size_req_valid(req_valid),.size_req_ready(req_ready),.size_req_tag(32'd7),.size_req_generation(bad?32'd8:32'd9),
        .size_req_layer(5'd19),.size_req_epoch(16'd5),.size_req_query(rank),.size_req_position(position),.size_req_slot(slot),
        .size_rsp_valid(rsp_valid),.size_rsp_ready(rsp_ready),.size_rsp_error(rsp_error),
        .size_rsp_tag(rsp_tag),.size_rsp_generation(rsp_generation),.size_rsp_layer(rsp_layer),.size_rsp_epoch(rsp_epoch),
        .size_rsp_query(rsp_query),.size_rsp_position(rsp_position),.size_rsp_slot(rsp_slot),.size_rsp_size(rsp_size)
    );
    `include "instance.svh"
    logic [2047:0] signs[5764];
    logic [9:0] gold[12672],sign_counts[22];
    string src,trace_path;
    integer trace, layer=0, sign_idx=0, maps=0, rows=0, counts=0, pos_idx=0;
    integer layer_limit, bank_received=0, fed_positions=0, nonunit=0;
    logic [10:0] positions[281]; logic [9:0] want_size[39621];
    string causal;
    always @(posedge clk) if(rst_n && size_map_valid && size_map_ready) begin
        if (bank_origin!==gold[bank_received] || bank_last!==(bank_received%576==575))
            $fatal(1,"Bank delivery mismatch at %0d",bank_received);
        bank_received<=bank_received+1;
    end
    logic stalled=0;
    logic [9:0] stalled_count;
    logic stalled_last;
    always @(posedge clk) if (rst_n) begin
        cycles<=cycles+1;
        if(cycles>8000000) $fatal(1,"PLACED_WATCHDOG layer=%0d signs=%0d maps=%0d rows=%0d cfg=%b signready=%b sizeerr=%b",layer,sign_idx,maps,rows,merge_cfg_ready,merge_sign_ready,size_error);
        if (size_error!==1'b0) $fatal(1,"PLACED_SIZE_ERROR layer=%0d maps=%0d",layer,maps);
        if (merge_map_valid && merge_map_ready) begin
            if (merge_map_index!==10'(maps%576) || merge_map_origin!==gold[maps] || merge_map_last!==(maps%576==575))
                $fatal(1,"PLACED_BAD_MAP layer=%0d index=%0d actual=%0d expected=%0d",layer,merge_map_index,merge_map_origin,gold[maps]);
            $fdisplay(trace,"M %0d %0d %0d",layer,merge_map_index,merge_map_origin);
            maps<=maps+1;
        end
        if (stalled && (size_out_valid!==1'b1 || size_out_count!==stalled_count || size_out_last!==stalled_last))
            $fatal(1,"PLACED_SIZE_STALL layer=%0d",layer);
        stalled<=size_out_valid && !size_out_ready;
        stalled_count<=size_out_count;stalled_last<=size_out_last;
    end
    task automatic lookup(input int key,input bit stale);
        logic [9:0] expected;
        slot=10'(key);bad=stale;req_valid=1;
        do @(posedge clk);while(req_ready!==1'b1);
        @(negedge clk);req_valid=0;
        while(rsp_valid!==1'b1) @(negedge clk);
        expected=stale ? 0 : want_size[int'(rank)*(int'(rank)+1)/2+key];
        if (rsp_error!==stale || rsp_size!==expected || rsp_query!==rank || rsp_slot!==slot ||
            rsp_position!==position || rsp_tag!==7 || rsp_generation!==(stale?32'd8:32'd9) || rsp_epoch!==5 || rsp_layer!==19)
            $fatal(1,"PLACED_LOOKUP rank=%0d key=%0d got=%0d wanted=%0d stale=%b",rank,key,rsp_size,expected,stale);
        if(key%17==0) begin
            repeat(2) @(negedge clk);
            if (rsp_valid!==1'b1 || rsp_size!==expected || rsp_slot!==slot || release_ready!==0)
                $fatal(1,"Lookup changed while stalled");
        end
        $fdisplay(trace,"K %0d %0d %0d %0d",rank,key,rsp_size,rsp_error);
        rsp_ready=1;@(negedge clk);rsp_ready=0;bad=0;
        if(!stale)begin counts++;if(expected>1)nonunit++;end
    endtask
    task automatic query(input int r);
        rank=16'(r);prepare_valid=1;
        do @(posedge clk);while(prepare_ready!==1'b1);
        @(negedge clk);prepare_valid=0;
        while(prepared!==1'b1) @(negedge clk);
        if(prepared_error!==0 || position!==positions[r] || cfg_ready!==0)
            $fatal(1,"PLACED_POSITION rank=%0d got=%0d wanted=%0d",rank,position,positions[r]);
        $fdisplay(trace,"R %0d %0d",r,position);
        for(int key=0;key<=r;key++)lookup(key,0);
        if(r==0 || r==150 || r==280)lookup(r,1);
        if (release_ready!==1'b1) $fatal(1,"Blocked row release");
        release_valid=1;@(negedge clk);release_valid=0;rows++;
    endtask
    initial begin
        if (!$value$plusargs("SOURCE=%s",src) || !$value$plusargs("TRACE=%s",trace_path) || !$value$plusargs("LAYERS=%d",layer_limit)) $fatal;
        if(layer_limit!=22 || !$value$plusargs("CAUSAL=%s",causal)) $fatal;
        $readmemh({causal,"/positions.hex"},positions);$readmemh({causal,"/lookup_gold.hex"},want_size);
        trace=$fopen(trace_path,"w");if (!trace) $fatal;
        $readmemh({src,"/signs.hex"},signs); $readmemh({src,"/sign_counts.hex"},sign_counts);
        $readmemh({src,"/map.hex"},gold);
        repeat(4) @(negedge clk);rst_n=1;repeat(3) @(negedge clk);
        for(layer=0;layer<layer_limit;layer++)begin
            cfg_retain=(layer==19);cfg_valid=1;do @(posedge clk);while(cfg_ready!==1'b1);
            @(negedge clk);cfg_valid=0;
            if(frame_valid!==0 || prepare_ready!==0) $fatal(1,"Previous retained generation survived new frame start");
            merge_cfg_valid=1;merge_cfg_new_image=(layer==0);
            do @(posedge clk);while(merge_cfg_ready!==1'b1);
            @(negedge clk);merge_cfg_valid=0;
            for(int i=0;i<sign_counts[layer];i++)begin
                sign_data=signs[sign_idx];merge_sign_valid=1;
                do @(posedge clk);while(merge_sign_ready!==1'b1);
                @(negedge clk);sign_idx++;
            end
            merge_sign_valid=0;
            while(merge_done_valid!==1'b1) @(negedge clk);
            if(merge_done_error!==0 || maps!=(layer+1)*576) $fatal(1,"PLACED_MERGE_DONE layer=%0d maps=%0d",layer,maps);
            merge_done_ready=1;@(negedge clk);merge_done_ready=0;
            while(drained!==1'b1) @(negedge clk);
            if(bank_received!=maps || frame_valid!==(layer==19) || map_error!==0)
                $fatal(1,"PLACED_FRAME layer=%0d bank=%0d maps=%0d valid=%b",layer,bank_received,maps,frame_valid);
            if(layer==19)for(int i=0;i<281;i++)query(i);
            $display("PLACED_COMPLETE_LAYER layer=%0d signs=%0d maps=%0d queries=%0d counts=%0d",layer,sign_idx,maps,rows,counts);
            $fflush(trace);
        end
        if(nonunit!=16738 || counts!=39621 || rows!=281 || bank_received!=12672) $fatal(1,"PLACED_TOTALS");
        $fclose(trace);
        $display("PLACED_CAUSAL_PASS layers=%0d signs=%0d maps=%0d queries=%0d counts=%0d",layer_limit,sign_idx,maps,rows,counts);
        $finish;
    end
endmodule
`default_nettype wire
