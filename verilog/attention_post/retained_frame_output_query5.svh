// Compact queries 5 through 245 are the retained images in this trained frame.
// The output projector reads the same scratch array updated by the attention
// writer's real acknowledgments. Only weights and original residuals are stimuli.
localparam logic [63:0] O_WEIGHT=64'h50000000, O_ARCHIVE=64'h51000000;
localparam logic [63:0] PRE_RAW=64'h52000000, PRE_META=64'h53000000;
localparam logic [63:0] POST_RAW=64'h54000000, POST_META=64'h55000000;
localparam logic [31:0] POST_TAG=32'h504f0000;
localparam logic [15:0] POST_EPOCH=16'h42f2;
tri_oracle_attention_raw_row_types_v1::job_t row_post_job;
wire [63:0] row_o_weight_base=O_WEIGHT, row_o_weight_bytes=4194304;
wire post_owned,post_metadata_ack;
wire [9:0] post_done_rank,post_done_root;
wire [63:0] post_raw_address,post_metadata_address,post_epsilon;
wire signed [7:0] post_unit;
wire [8:0] post_raw_acks;
logic [63:0] o_weights[524288],o_archive[256],post_wbuffer[8];
logic [31:0] pre_raw[IMAGE_ROW_COUNT*2048],gold_o_dots[IMAGE_ROW_COUNT*2048],gold_residual[IMAGE_ROW_COUNT*2048];
logic [7:0] gold_o_codes[IMAGE_ROW_COUNT*2048];
logic [127:0] pre_meta[IMAGE_ROW_COUNT],gold_post_meta[IMAGE_ROW_COUNT];
bit o_acknowledged[256];
int o_writes=0,residual_writes=0,metadata_writes=0,o_dots=0;
int o_jobs=0,o_terminals=0,attention_done_count=0,metadata_cycle=0;
int post_o_fd,post_dot_fd,post_raw_fd,post_meta_fd;
bit post_reading=0,post_writing=0,post_reply=0;
int post_rbeat,post_rlen,post_wbeat,post_wlen,ack_delay;
logic [63:0] post_rbase,post_wbase;

wire [63:0] compact_row_offset=64'(active_rank)*8192;
wire [63:0] image_meta_offset=64'(active_rank-5)*16;
wire [127:0] expected_record=gold_post_meta[rows_checked];
wire [9:0] original_image_root=expected_record[81:72];

always_comb begin
    row_post_job='0;
    row_post_job.image_start=5;
    row_post_job.row_count=total_tokens==281 ? 241 : 10'(total_tokens-5);
    row_post_job.target_tag_base=POST_TAG;
    row_post_job.target_epoch=POST_EPOCH;
    row_post_job.raw_base=PRE_RAW;
    row_post_job.raw_bytes=2015232;
    row_post_job.metadata_base=PRE_META;
    row_post_job.metadata_bytes=3856;
    row_post_job.O_base=O_ARCHIVE;
    row_post_job.O_bytes=2048;
    row_post_job.target_raw_base=POST_RAW;
    row_post_job.target_raw_bytes=2015232;
    row_post_job.target_metadata_base=POST_META;
    row_post_job.target_metadata_bytes=3856;
end

function automatic logic [63:0] post_read_word(input logic [63:0] addr);
    int idx;
    if(addr>=O_WEIGHT && addr<O_WEIGHT+4194304) return o_weights[int'((addr-O_WEIGHT)>>3)];
    if(addr>=CODES && addr<CODES+2048)begin
        idx=int'(addr>>3);
        if(scratch_written[idx]!==1'b1 || output_words!==256 || $isunknown(scratch_memory[idx]))
            $fatal(1,"O operand must come from acknowledged live attention writes");
        return scratch_memory[idx];
    end
    if(addr>=PRE_RAW+compact_row_offset && addr<PRE_RAW+compact_row_offset+8192)begin
        idx=rows_checked*2048+int'((addr-PRE_RAW-compact_row_offset)>>2);
        return {pre_raw[idx+1],pre_raw[idx]};
    end
    if(addr==PRE_META+image_meta_offset || addr==PRE_META+image_meta_offset+8)
        return pre_meta[rows_checked][64*int'(addr[3])+:64];
    if(addr>=O_ARCHIVE && addr<O_ARCHIVE+2048)begin
        idx=int'((addr-O_ARCHIVE)>>3);
        if(o_acknowledged[idx]!==1'b1 || $isunknown(o_archive[idx]))
            $fatal(1,"residual must read an acknowledged O write");
        return o_archive[idx];
    end
    $fatal(1,"unexpected POST read address %016h",addr);
    return 'x;
endfunction

task automatic load_post_vectors;
    string dir, weight_file;
    check($value$plusargs("POST_FIXTURE=%s",dir) && $value$plusargs("O_WEIGHTS=%s",weight_file),"trained POST inputs");
    $readmemh(weight_file,o_weights);
    $readmemh({dir,"/source_RAW.hex"},pre_raw);
    $readmemh({dir,"/source_metadata.hex"},pre_meta);
    $readmemh({dir,"/expected_O_raw.hex"},gold_o_dots);
    $readmemh({dir,"/expected_O_codes.hex"},gold_o_codes);
    $readmemh({dir,"/expected_POST_raw.hex"},gold_residual);
    $readmemh({dir,"/expected_POST_metadata.hex"},gold_post_meta);
    post_o_fd=$fopen("actual_O_codes.bin","wb"); post_dot_fd=$fopen("actual_O_dots.bin","wb");
    post_raw_fd=$fopen("actual_POST_raw.bin","wb"); post_meta_fd=$fopen("actual_POST_metadata.bin","wb");
    check(post_o_fd!=0 && post_dot_fd!=0 && post_raw_fd!=0 && post_meta_fd!=0,"open actual output captures");
endtask

always @(posedge clk) if(rst_n)begin : observe_post
    int i;
    if(dut.frame_done_valid && dut.frame_done_ready)begin
        check(!dut.frame_done_error && !reset_required && operand_left==0 && !memory_rsp_valid && !writing && !write_reply && !reading && dut.frame_done_tag===TAG && dut.frame_done_query===16'(active_rank) &&
              dut.frame_done_epoch===EPOCH && dut.frame_done_unit===row_config[5][9:0] && output_words==256,
              "one real complete attention archive precedes projection");
        attention_done_count<=attention_done_count+1;
    end
    if(dut.output_row.projector.tensor_cfg_valid && dut.output_row.projector.tensor_cfg_ready)begin
        check(post_owned && attention_done_count==1 && dut.output_row.projector.tensor_cfg_count===128,
              "physical O descriptor after attention");
        o_jobs<=o_jobs+1;
    end
    if(dut.output_row.projector.tensor_out_valid && dut.output_row.projector.tensor_out_ready)begin
        check(post_owned && o_dots<2048 && o_jobs==o_terminals+1,"actual O tensor output owner");
        for(int lane=0;lane<128;lane++)begin
            check(dut.output_row.projector.tensor_out_data[32*lane+:32]===gold_o_dots[rows_checked*2048+o_dots+lane],
                  $sformatf("O dot %0d",o_dots+lane));
            for(int b=0;b<4;b++) $fwrite(post_dot_fd,"%c",dut.output_row.projector.tensor_out_data[32*lane+b*8+:8]);
        end
        o_dots<=o_dots+128;
    end
    if(dut.output_row.projector.tensor_done_valid && dut.output_row.projector.tensor_done_ready)begin
        check(!dut.output_row.projector.tensor_done_error,"healthy O tensor retirement");
        o_terminals<=o_terminals+1;
    end
    if(post_owned && rd_req_valid && rd_req_ready)begin
        check(!post_reading && rd_address[2:0]===0 && rd_length inside {[1:16]},"post read burst");
        post_reading<=1;post_rbeat<=0;post_rlen<=int'(rd_length);post_rbase<=rd_address;
    end
    if(post_owned && rd_rsp_valid && rd_rsp_ready)begin
        if(rd_last)post_reading<=0;else post_rbeat<=post_rbeat+1;
    end
    if(post_owned && wr_req_valid && wr_req_ready)begin
        check(!post_writing && !post_reply,"one POST writer at a time");
        if(wr_address>=O_ARCHIVE && wr_address<O_ARCHIVE+2048)
            check(o_writes<32 && wr_address===O_ARCHIVE+64'(o_writes)*64 && wr_length===8,"ordered O output");
        else if(wr_address==POST_META+image_meta_offset)
            check(metadata_writes==0 && residual_writes==128 && wr_length===2,"metadata after final RAW acknowledgment");
        else
            check(o_writes==32 && residual_writes<128 && wr_address===POST_RAW+compact_row_offset+64'(residual_writes)*64 &&
                  wr_length===8,"ordered residual line after complete O archive");
        post_writing<=1;post_wbase<=wr_address;post_wlen<=int'(wr_length);post_wbeat<=0;
    end
    if(post_owned && wr_data_valid && wr_data_ready)begin
        check(post_writing && !$isunknown(wr_data) && wr_last===(post_wbeat==post_wlen-1),"POST write data and LAST");
        post_wbuffer[post_wbeat]<=wr_data;
        if(wr_last)begin post_writing<=0;post_reply<=1;ack_delay<=post_wbase==POST_META+image_meta_offset ? 9 : 1;end
        else post_wbeat<=post_wbeat+1;
    end
    if(post_reply && ack_delay>0)ack_delay<=ack_delay-1;
    if(post_owned && wr_rsp_valid && wr_rsp_ready)begin
        check(post_reply && ack_delay==0,"successful memory write response");
        for(int w=0;w<post_wlen;w++)begin
            if(post_wbase>=O_ARCHIVE && post_wbase<O_ARCHIVE+2048)begin
                i=o_writes*8+w;check(!o_acknowledged[i],"one O write per word");
                o_acknowledged[i]<=1;o_archive[i]<=post_wbuffer[w];
                for(int b=0;b<8;b++)begin
                    check(post_wbuffer[w][8*b+:8]===gold_o_codes[rows_checked*2048+i*8+b],"exact O write");
                    $fwrite(post_o_fd,"%c",post_wbuffer[w][8*b+:8]);
                end
            end else if(post_wbase==POST_META+image_meta_offset)begin
                check(post_wbuffer[w]===expected_record[w*64+:64],"exact metadata word");
                for(int b=0;b<8;b++)$fwrite(post_meta_fd,"%c",post_wbuffer[w][8*b+:8]);
            end else begin
                i=rows_checked*2048+residual_writes*16+2*w;
                check(post_wbuffer[w]==={gold_residual[i+1],gold_residual[i]},"exact residual lanes");
                for(int b=0;b<8;b++)$fwrite(post_raw_fd,"%c",post_wbuffer[w][8*b+:8]);
            end
        end
        if(post_wbase>=O_ARCHIVE && post_wbase<O_ARCHIVE+2048)o_writes<=o_writes+1;
        else if(post_wbase==POST_META+image_meta_offset)begin metadata_writes<=metadata_writes+1;metadata_cycle<=cycles;end
        else residual_writes<=residual_writes+1;
        post_reply<=0;
    end
    if(post_writing || post_reading || post_reply)check(post_owned,"shared port held through terminal response");
end

task automatic start_post_row;
    check(!post_owned && !post_reading && !post_writing && !post_reply,
          "previous POST owner drained before row scratch reuse");
    o_acknowledged='{default:0};
    o_writes=0; residual_writes=0; metadata_writes=0; o_dots=0;
    o_jobs=0; o_terminals=0; attention_done_count=0; metadata_cycle=0;
endtask

`ifndef TRI_ORACLE_RETAINED_E2E_LIVE_SIZES
// Only prefix mode supplies sizes and the saved head mask. The full frame
// computes original positions and causal sizes through the physical fabric.
int prefix_responses=0,prefix_nonunit=0;
always @(posedge clk) if(rst_n && size_rsp_valid && size_rsp_ready)begin
    check(!size_rsp_error && size_rsp_slot<=active_rank && size_rsp_query===16'(active_rank) &&
          size_rsp_position===11'(query_position) && size_rsp_tag===TAG && size_rsp_generation===GENERATION &&
          size_rsp_layer===5'd19 && size_rsp_epoch===EPOCH && !$isunknown(size_rsp_size) &&
          size_rsp_size>0 && size_rsp_size===10'(sizes[size_rsp_slot]),"consumed trained prefix size");
    prefix_responses<=prefix_responses+1;
    if(size_rsp_size>1) prefix_nonunit<=prefix_nonunit+1;
end

task automatic prepare_prefix_row;
    string base,dir;
    check($value$plusargs("PREFIX_FIXTURES=%s",base),"prefix row reference directory");
    dir=$sformatf("%s/query%0d",base,active_rank);
    queries='{default:0};
    foreach(seen_keys[h,k])begin seen_keys[h][k]=0;seen_values[h][k]=0;end
    scratch_written='{default:0};
    cache_reads=0;cache_beats=0;cache_results=0;size_reads=0;
    prefix_responses=0;prefix_nonunit=0;
    probabilities=0;probability_lasts=0;output_words=0;
    saw_all_contexts=0;context_heads_seen=0;accepted_contexts=0;
    $readmemh({dir,"/cfg.hex"},row_config);
    $readmemh({dir,"/trained32_gold.hex"},raw_gold);
    $readmemh({dir,"/codes.hex"},code_gold);
    $readmemh({dir,"/sizes.hex"},sizes,0,active_rank);
    query_position=int'(pre_meta[rows_checked][101:92]);
endtask
`endif

task automatic finish_post_row;
    do @(negedge clk);while(rows_started==rows_checked);row_valid=0;
    wait(row_done_valid===1'b1);@(negedge clk);
    check(!row_done_error && row_done_tag===POST_TAG+32'(active_rank-5) && row_done_epoch===POST_EPOCH && row_done_query===16'(active_rank) &&
          post_done_rank===10'(active_rank-5) && post_done_root===original_image_root &&
          post_raw_address===POST_RAW+compact_row_offset &&
          post_metadata_address===POST_META+image_meta_offset && post_raw_acks===128 && post_metadata_ack &&
          post_unit===expected_record[71:64] && post_epsilon===expected_record[63:0],"POST terminal metadata");
    check(attention_done_count==1 && o_jobs==16 && o_terminals==16 && o_dots==2048 && o_writes==32 &&
          residual_writes==128 && metadata_writes==1 && cycles>metadata_cycle && !post_reply && !post_reading &&
          !post_writing && accepted_contexts==32 && context_heads_seen==='1 && saw_all_contexts,"complete real producer and consumer");
    check_row();
`ifndef TRI_ORACLE_RETAINED_E2E_LIVE_SIZES
    check(prefix_responses==size_reads,"all prefix size responses consumed");
    $display("PREFIX_SIZE_ROW rank=%0d position=%0d sizes=%0d nonunit=%0d",
             active_rank,query_position,prefix_responses,prefix_nonunit);
`endif
    repeat(4)begin @(negedge clk);check(row_done_valid && !row_done_error && !retire_request_ready &&
                     row_done_tag===POST_TAG+32'(active_rank-5) && post_metadata_ack,"held POST terminal retains frame and archive");end
    row_done_ready=1;@(negedge clk);row_done_ready=0;
    $fflush(post_o_fd);$fflush(post_dot_fd);$fflush(post_raw_fd);$fflush(post_meta_fd);
    $display("RETAINED_POST_PASS query=%0d rank=%0d root=%0d O_jobs=%0d O_dots=%0d O_writes=%0d residual_lines=%0d metadata=%0d",
              active_rank,active_rank-5,original_image_root,o_jobs,o_dots,o_writes,residual_writes,metadata_writes);
endtask
