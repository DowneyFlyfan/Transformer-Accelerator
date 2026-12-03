// Simulation peer for the same public memory ports used by PRE and projection.
// No golden output is loaded. The projector, residual writer and POST normalizer
// can read their predecessor's output only after its actual write response.
`ifdef LAYER19_MIXED_DECLARATIONS
localparam logic [63:0] MX_SPOOL=64'h50000000, MX_CODE=64'h51000000, MX_W=64'h52000000,
    MX_O=64'h53000000, MX_RAW=64'h54000000, MX_META=64'h55000000, MX_GAMMA=64'h56000000,
    MX_FEATURE=64'h57000000, MX_TS=64'h58000000, MX_TD=64'h59000000;
localparam logic [31:0] MX_TAG=32'h504f0000;
localparam logic [127:0] MX_BUNDLE=128'h19_42f1_504f_4d49584544;
tri_oracle_image_post_types_v1::descriptor_t mx_cfg;
bit mx_active=0, mx_offer=0, mx_post_ready=0, mx_done_ready=0, mx_release=0, mx_desc_read=0;
logic [9:0] mx_desc_word=0;
bit mx_writing=0, mx_write_ack=0, mx_featuring=0, mx_feature_ack=0;
wire mx_req_ready=mx_active && !mx_writing && !mx_write_ack && tick%7!=2;
wire mx_data_ready=mx_writing && tick%5!=1;
wire mx_feature_ready=mx_active && !mx_featuring && !mx_feature_ack && tick%4!=3;
wire mx_beat_ready=mx_featuring && tick%5!=2;
logic [63:0] mx_waddr,mx_faddr,mx_buffer[16],mx_fbuffer[8];
logic [511:0] mx_vector_hold;
int mx_wcount,mx_beat,mx_fbeat;
int mx_q=-1,mx_pos=-1,mx_sequence=0,mx_retired=0,mx_cache_reads=0;
int mx_context_count,mx_o_count,mx_raw_lines,mx_meta_lines,mx_dot_count,mx_spool_count;
int mx_vectors=0,mx_features=0,mx_descriptors=0;
logic [9:0] mx_size_reference[39621];
int mx_row_sizes,mx_row_nonunit,mx_row_reads;
logic [63:0] mx_spool[1056],mx_context[256],mx_o[256],mx_raw[241*1024],mx_meta[241*2];
bit [31:0] mx_spool_seq[1056],mx_context_seq[256],mx_o_seq[256];
bit mx_raw_valid[241*1024],mx_meta_valid[241*2];
logic [63:0] mx_s35[40*2048],mx_weights[524288],mx_gain[768];
logic [287:0] mx_settings[4];
logic [63:0] mx_ack_descriptor[241],mx_desc_hold;
bit mx_desc_pending=0;
integer mx_ctx_fd,mx_o_fd,mx_raw_fd,mx_meta_fd,mx_txt_fd,mx_feat_fd,mx_norm_fd,mx_desc_fd,mx_dot_fd,mx_journal;
`else
function automatic void mx_read_check(input logic good,input string message);
    if(good!==1'b1)$fatal(1,"mixed read cycle=%0d query=%0d %s",tick,mx_q,message);
endfunction
function automatic logic [63:0] mx_read(input logic [63:0] address);
    int index,slot_index;
    mx_read_check(address[2:0]==0,"mixed read alignment");
    if(address>=MX_W && address<MX_W+4194304)
        return mx_weights[int'((address-MX_W)>>3)];
    if(address>=MX_TS && address<MX_TS+281*16384)begin
        slot_index=int'((address-MX_TS)>>14);
        mx_read_check(slot_index==mx_q && !image_token(slot_index),"signed35 read uses current text slot");
        return mx_s35[text_index(slot_index)*2048+int'(address[13:3])];
    end
    if(address>=MX_GAMMA && address<MX_GAMMA+6144)
        return mx_gain[int'((address-MX_GAMMA)>>3)];
    if(address>=FIRST_RAW && address<FIRST_RAW+ROWS*8192 || address>=META && address<META+ROWS*16)
        return read_word(address);
    if(address>=MX_SPOOL && address<MX_SPOOL+8448)begin
        index=int'((address-MX_SPOOL)>>3);
        mx_read_check(mx_sequence>0 && mx_spool_seq[index]==mx_sequence,"spool read before matching row write ACK");
        return mx_spool[index];
    end
    if(address>=MX_CODE && address<MX_CODE+2048)begin
        index=int'((address-MX_CODE)>>3);
        mx_read_check(mx_sequence>0 && mx_context_seq[index]==mx_sequence,"O read before matching attention write ACK");
        return mx_context[index];
    end
    if(address>=MX_O && address<MX_O+2048)begin
        index=int'((address-MX_O)>>3);
        mx_read_check(mx_sequence>0 && mx_o_seq[index]==mx_sequence,"residual read before matching O write ACK");
        return mx_o[index];
    end
    if(address>=MX_RAW+5*8192 && address<MX_RAW+246*8192)begin
        index=int'((address-MX_RAW-5*8192)>>3);
        mx_read_check(mx_retired==281 && mx_raw_valid[index],"POST read before all publications");
        return mx_raw[index];
    end
    if(address>=MX_META && address<MX_META+241*16)begin
        index=int'((address-MX_META)>>3);
        mx_read_check(mx_retired==281 && mx_meta_valid[index],"POST metadata read before publication");
        return mx_meta[index];
    end
    $fatal(1,"unexpected mixed read address %016h query=%0d",address,mx_q);
    return 'x;
endfunction

task automatic mx_dump_word(input integer fd,input logic [63:0] word_value);
    for(int b=0;b<8;b++)$fwrite(fd,"%c",word_value[8*b+:8]);
endtask

task automatic mx_commit(input logic [63:0] address,input int count);
    int index;
    logic [63:0] addr;
    if(address>=MX_SPOOL && address<MX_SPOOL+8448)begin
        check((address<MX_SPOOL+8192 && count==16 && address[6:0]==0) ||
              (address>=MX_SPOOL+8192 && count==1),"spool write geometry");
        for(int i=0;i<count;i++)begin
            index=int'((address-MX_SPOOL)>>3)+i;
            check(mx_spool_seq[index]!=mx_sequence,"duplicate spool word");
            mx_spool_seq[index]=mx_sequence;mx_spool[index]=mx_buffer[i];
        end
        mx_spool_count+=count;
    end else if(address>=MX_CODE && address<MX_CODE+2048)begin
        check(count==4 && address[4:0]==0,"context write geometry");
        for(int i=0;i<count;i++)begin
            index=int'((address-MX_CODE)>>3)+i;
            check(mx_context_seq[index]!=mx_sequence,"duplicate context word");
            mx_context[index]=mx_buffer[i];mx_context_seq[index]=mx_sequence;
        end
        mx_context_count+=count;
    end else if(address>=MX_O && address<MX_O+2048)begin
        check(mx_context_count==256 && count==8 && address==MX_O+64'(mx_o_count)*8,"ordered O output write");
        for(int i=0;i<count;i++)begin
            mx_o[mx_o_count+i]=mx_buffer[i];mx_o_seq[mx_o_count+i]=mx_sequence;
        end
        mx_o_count+=count;
    end else if(image_token(mx_q) && address==MX_META+64'(mx_q-5)*16)begin
        check(mx_raw_lines==128 && mx_meta_lines==0 && count==2,"metadata requires every RAW ACK");
        for(int i=0;i<2;i++)begin
            index=(mx_q-5)*2+i;check(!mx_meta_valid[index],"duplicate image metadata");
            mx_meta[index]=mx_buffer[i];mx_meta_valid[index]=1;mx_dump_word(mx_meta_fd,mx_buffer[i]);
        end
        mx_meta_lines++;
    end else begin
        addr=(image_token(mx_q)?MX_RAW:MX_TD)+64'(mx_q)*8192+64'(mx_raw_lines)*64;
        check(mx_o_count==256 && mx_raw_lines<128 && count==8 && address==addr,"ordered published residual write");
        for(int i=0;i<8;i++)begin
            if(image_token(mx_q))begin
                index=(mx_q-5)*1024+mx_raw_lines*8+i;check(!mx_raw_valid[index],"duplicate image RAW");
                mx_raw[index]=mx_buffer[i];mx_raw_valid[index]=1;
            end
            mx_dump_word(image_token(mx_q)?mx_raw_fd:mx_txt_fd,mx_buffer[i]);
        end
        mx_raw_lines++;
    end
endtask

`define MIXED_PROJECTOR dut.attention.output_row.projector
always @(posedge clk) if(rst_n && mx_active)begin : mixed_peer
    int query,expected_query;
    if(row_valid && row_ready)begin
        expected_query=mx_retired<241 ? mx_retired+5 : (mx_retired<246 ? mx_retired-241:mx_retired);
        query=int'(dut.compact_query);
        check(mx_sequence==mx_retired && mx_retired<281 && query==expected_query && !dut.row_cfg_error &&
              prediction_valid && prediction_mask===32'hfd6c64bf && committed_count==281 && owned,
              "predicted committed frame admits ordered mixed row");
        mx_q=query;mx_pos=int'(dut.original_position);mx_sequence++;
        mx_context_count=0;mx_o_count=0;mx_raw_lines=0;mx_meta_lines=0;mx_dot_count=0;mx_spool_count=0;
        mx_row_sizes=0;mx_row_nonunit=0;mx_row_reads=0;
        check($fseek(mx_dot_fd,mx_q*8192,0)==0,"position O dot capture");
    end
    if(cache_rd && memory_read_ready)begin
        check(mx_sequence==mx_retired+1 && memory_read_address[5:0]==0 && memory_read_length==8,
              "row uses committed aligned cache records");
        mx_cache_reads++;
        mx_row_reads++;
    end
    if(dut.size_rsp_valid && dut.size_rsp_ready)begin
        check(mx_sequence==mx_retired+1 && !dut.size_rsp_error && dut.size_rsp_query===16'(mx_q) &&
              dut.size_rsp_position===11'(mx_pos) && dut.size_rsp_tag===TAG &&
              dut.size_rsp_generation===GENERATION && dut.size_rsp_layer===5'd19 && dut.size_rsp_epoch===EPOCH &&
              dut.size_rsp_slot<=mx_q && dut.size_rsp_size===mx_size_reference[mx_q*(mx_q+1)/2+int'(dut.size_rsp_slot)],
              "accepted causal multiplicity differs from the original frame at this query/key");
        mx_row_sizes++;
        if(dut.size_rsp_size>1)mx_row_nonunit++;
    end
    if(`MIXED_PROJECTOR.tensor_out_valid && `MIXED_PROJECTOR.tensor_out_ready)begin
        check(mx_sequence==mx_retired+1 && mx_context_count==256 && mx_dot_count<2048 &&
              `MIXED_PROJECTOR.tensor_out_count==128 && `MIXED_PROJECTOR.tensor_out_last &&
              !`MIXED_PROJECTOR.packet_bad,"ordered O dots from shared fabric");
        for(int i=0;i<512;i++)$fwrite(mx_dot_fd,"%c",`MIXED_PROJECTOR.tensor_out_data[8*i+:8]);
        mx_dot_count+=128;
    end
    if(wr_req && mx_req_ready)begin
        check(mx_sequence==mx_retired+1 && dut.wr_length inside {[1:16]} &&
              dut.wr_address[2:0]===0,"valid mixed scalar header");
        mx_waddr<=dut.wr_address;mx_wcount<=int'(dut.wr_length);mx_beat<=0;mx_writing<=1;
    end
    if(wr_data && mx_data_ready)begin
        check(!$isunknown(dut.wr_data) && dut.wr_last===(mx_beat==mx_wcount-1),"scalar beat and last");
        mx_buffer[mx_beat]<=dut.wr_data;mx_beat<=mx_beat+1;
        if(dut.wr_last)begin mx_writing<=0;mx_write_ack<=1;end
    end
    if(mx_write_ack && dut.wr_rsp_ready)begin
        mx_commit(mx_waddr,mx_wcount);mx_write_ack<=0;
    end
    if(dut.row_done_valid && dut.attention.row_done_ready)begin
        check(!dut.row_bad && mx_context_count==256 && mx_o_count==256 && mx_spool_count==1056 &&
              mx_dot_count==2048 && mx_raw_lines==128 && mx_meta_lines==int'(image_token(mx_q)) &&
              !mx_writing && !mx_write_ack && !read_busy && !rd_valid &&
              dut.row_done_query===16'(mx_q) && mx_sequence==mx_retired+1,"row publication backed by all physical ACKs");
        check($fseek(mx_ctx_fd,mx_q*2048,0)==0 && $fseek(mx_o_fd,mx_q*2048,0)==0,"position physical row transcripts");
        for(int i=0;i<256;i++)begin
            check(mx_context_seq[i]==mx_sequence && mx_o_seq[i]==mx_sequence,"every output word published this row");
            mx_dump_word(mx_ctx_fd,mx_context[i]);mx_dump_word(mx_o_fd,mx_o[i]);
        end
        $fdisplay(mx_journal,"ROW %0d %0d %08h %04h %0d %0d",mx_q,mx_pos,dut.row_done_tag,dut.row_done_epoch,mx_raw_lines,mx_meta_lines);
        $fdisplay(mx_journal,"CAUSAL %0d %0d %0d %0d %0d",mx_q,mx_pos,mx_row_sizes,mx_row_nonunit,mx_row_reads);
        mx_retired++;
    end
    if(v_req && v_ready)begin
        check(mx_retired==281 && mx_vectors<LINES && v_address==COMPACT+64'(mx_vectors)*64 && !$isunknown(v_data),
              "POST code line address and payload");
        mx_vector_hold<=v_data; v_ack<=1;
    end
    if(v_ack && v_ack_ready)begin
        compact_memory[mx_vectors]<=mx_vector_hold;
        for(int w=0;w<8;w++)mx_dump_word(mx_norm_fd,mx_vector_hold[w*64+:64]);
        mx_vectors++;v_ack<=0;
    end
    if(feature_req && mx_feature_ready)begin
        check(mx_retired==281 && mx_features<ROWS*12 && dut.feature_req_length===8 &&
              dut.feature_req_address==MX_FEATURE+64'(mx_features)*64,"POST feature address");
        mx_faddr<=dut.feature_req_address;mx_fbeat<=0;mx_featuring<=1;
    end
    if(feature_data && mx_beat_ready)begin
        check(!$isunknown(dut.feature_data) && dut.feature_strobe===8'hff && dut.feature_data_last===(mx_fbeat==7),
              "POST feature payload, byte mask and length");
        mx_fbuffer[mx_fbeat]<=dut.feature_data;mx_fbeat<=mx_fbeat+1;
        if(dut.feature_data_last)begin mx_featuring<=0;mx_feature_ack<=1;end
    end
    if(mx_feature_ack && dut.feature_rsp_ready)begin
        for(int i=0;i<8;i++)mx_dump_word(mx_feat_fd,mx_fbuffer[i]);
        mx_features++;mx_feature_ack<=0;
    end
    if(st_req && st_ready && st_write)begin
        check(mx_retired==281 && mx_descriptors<ROWS && !mx_desc_pending &&
              st_word==10'(256+mx_descriptors) && mx_vectors==(mx_descriptors+1)*32 &&
              !$isunknown(st_data),"POST descriptor follows all acknowledged row codes");
        mx_desc_hold<=st_data;mx_desc_pending<=1;
    end
    if(mx_desc_pending && st_rp && st_consume)begin
        check(!st_error,"successful POST metadata SRAM response");
        mx_ack_descriptor[mx_descriptors]=mx_desc_hold;
        mx_descriptors++;mx_desc_pending<=0;
    end
end
`undef MIXED_PROJECTOR

task automatic run_mixed_post;
    string inputs_path,actual_path,causal_path;
    integer dumpfiles[9];
    string names[9]='{"context_codes","projection_codes","projection_raw","image_raw","image_metadata","text_replay","post_codes","post_features","post_descriptors"};
    check($value$plusargs("MIXED_FIXTURE=%s",inputs_path) && $value$plusargs("MIXED_ACTUAL=%s",actual_path),"mixed fixture and output paths");
    check($value$plusargs("MIXED_CAUSAL=%s",causal_path),"missing independent causal-size reference");
    $readmemh({causal_path,"/lookup_gold.hex"},mx_size_reference);
    $readmemh({inputs_path,"/source_o_weights.hex"},mx_weights);
    $readmemh({inputs_path,"/source_text_s35.hex"},mx_s35);
    $readmemh({inputs_path,"/post_gain24.hex"},mx_gain);
    $readmemh({inputs_path,"/row_settings.hex"},mx_settings);
    foreach(names[i])begin
        dumpfiles[i]=$fopen({actual_path,"/",names[i],".bin"},"wb");
        check(dumpfiles[i]!=0,"open mixed hardware byte capture");
    end
    mx_ctx_fd=dumpfiles[0];mx_o_fd=dumpfiles[1];mx_dot_fd=dumpfiles[2];mx_raw_fd=dumpfiles[3];
    mx_meta_fd=dumpfiles[4];mx_txt_fd=dumpfiles[5];mx_norm_fd=dumpfiles[6];mx_feat_fd=dumpfiles[7];mx_desc_fd=dumpfiles[8];
    mx_journal=$fopen({actual_path,"/rows.journal"},"w");check(mx_journal!=0,"open row journal");
    mx_cfg='0;mx_cfg.attention_tag=TAG;mx_cfg.generation=GENERATION;mx_cfg.target_tag_base=MX_TAG;
    mx_cfg.streaming=~32'hfd6c64bf;mx_cfg.score_shifts=mx_settings[0][223:0];mx_cfg.value_exponents=mx_settings[1][35:0];
    mx_cfg.weight_units=mx_settings[2];mx_cfg.output_units=mx_settings[3];
    mx_cfg.spool_base=MX_SPOOL;mx_cfg.code_base=MX_CODE;mx_cfg.o_weight_base=MX_W;mx_cfg.o_weight_bytes=4194304;
    mx_cfg.o_base=MX_O;mx_cfg.o_bytes=2048;mx_cfg.raw_base=RAW;mx_cfg.raw_bytes=246*8192;
    mx_cfg.metadata_base=META;mx_cfg.metadata_bytes=ROWS*16;
    mx_cfg.target_raw_base=MX_RAW;mx_cfg.target_raw_bytes=246*8192;
    mx_cfg.target_metadata_base=MX_META;mx_cfg.target_metadata_bytes=ROWS*16;
    mx_cfg.gamma_base=MX_GAMMA;mx_cfg.gamma_bytes=6144;mx_cfg.gamma_exponent=-8'sd23;
    mx_cfg.feature_base=MX_FEATURE;mx_cfg.feature_bytes=ROWS*768;mx_cfg.bundle_id=MX_BUNDLE;
    mx_cfg.text_source_base=MX_TS;mx_cfg.text_source_bytes=281*16384;mx_cfg.text_source_unit=-10'sd26;
    mx_cfg.text_target_base=MX_TD;mx_cfg.text_target_bytes=281*8192;
    mx_active=1;mx_offer=1;
    do @(posedge clk);while(!dut.image_cfg_ready);
    @(negedge clk);mx_offer=0;
    while(!post_done)@(negedge clk);
    repeat(3)begin
        check(post_done && !dut.post_done_error && dut.post_done_tag_base==MX_TAG && dut.post_done_layer==19 &&
              dut.post_done_epoch==EPOCH && dut.post_done_count==ROWS && dut.post_done_code_base==COMPACT &&
              dut.post_done_feature_base==MX_FEATURE && dut.post_done_bundle_id==MX_BUNDLE &&
              mx_retired==281 && mx_sequence==281 && pred_row_accepts==281 && mx_cache_reads>0 &&
              mx_vectors==LINES && mx_features==ROWS*12 && mx_descriptors==ROWS && !mx_desc_pending &&
              owned && !dut.mixed_done_valid && dut.text_rows_pending==0,"held POST Done");
        @(negedge clk);
    end
    mx_post_ready=1;@(posedge clk);@(negedge clk);mx_post_ready=0;
    for(int r=0;r<ROWS;r++)begin
        mx_desc_word=10'(256+r);mx_desc_read=1;
        do @(posedge clk);while(!dut.next_req_ready);
        @(negedge clk);mx_desc_read=0;
        do @(posedge clk);while(!dut.next_rsp_valid);
        check(!dut.next_rsp_error && dut.next_rsp_data===mx_ack_descriptor[r] && owned,"downstream reads actual acknowledged POST descriptor");
        mx_dump_word(mx_desc_fd,dut.next_rsp_data);
        @(negedge clk);
    end
    mx_release=1;do @(posedge clk);while(!dut.next_release_ready);
    @(negedge clk);mx_release=0;
    while(!dut.mixed_done_valid)@(negedge clk);
    repeat(3)begin
        check(dut.mixed_done_valid && !dut.mixed_done_error && dut.mixed_done_error_code==0 &&
              dut.mixed_done_tag==TAG && dut.mixed_done_generation==GENERATION && dut.mixed_done_layer==19 &&
              dut.mixed_done_epoch==EPOCH && dut.mixed_done_image_rows==241 && dut.mixed_done_text_rows==40 &&
              dut.mixed_done_target_base==MX_TD && !owned && !committed && !reset_required,"held successful mixed receipt after release");
        @(negedge clk);
    end
    mx_done_ready=1;@(posedge clk);
    check(dut.mixed_done_valid && dut.mixed_done_ready,"sample accepted public receipt");
    $display("MIXED_RECEIPT %08h %08h %0d %04h %0d %0d %016h %0d %0d",dut.mixed_done_tag,
             dut.mixed_done_generation,dut.mixed_done_layer,dut.mixed_done_epoch,dut.mixed_done_image_rows,
             dut.mixed_done_text_rows,dut.mixed_done_target_base,dut.mixed_done_error,dut.mixed_done_error_code);
    @(negedge clk);mx_done_ready=0;
    check(!dut.mixed_done_valid && !committed && !owned && !reset_required,"mixed frame retirement");
    foreach(dumpfiles[i])$fclose(dumpfiles[i]);$fclose(mx_journal);
    $display("LAYER19_MIXED_POST_PASS images=241 text=40 rows=281 vectors=%0d features=%0d descriptors=%0d cache_reads=%0d tag=%08h generation=%08h epoch=%04h layer=19 target=%016h",mx_vectors,mx_features,mx_descriptors,mx_cache_reads,TAG,GENERATION,EPOCH,MX_TD);
endtask
`endif
