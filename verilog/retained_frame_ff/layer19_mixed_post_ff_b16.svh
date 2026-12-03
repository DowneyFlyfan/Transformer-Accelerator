// Focused continuation. Only scheduler state at entry to POST is deposited.
// Actual PRE rebuilds the leased SRAM and size banks before this point.
`ifdef LAYER19_FF_DECLARATIONS
localparam logic [63:0] R_RAW=64'h54000000,R_META=64'h55000000,R_GAIN=64'h56000000,
  R_FEATURE=64'h57000000,G_SIG=64'h60000000,U_SIG=64'h62000000,G_W=64'h70000000,
  U_W=64'h71000000,D_W=64'h72000000,UNITS=64'h73000000,INTER=64'h74000000,
  SCALE=64'h75000000,SCRATCH=64'h82000000,T_RAW=64'h83000000,T_META=64'h84000000,
  T_TABLE=64'h85000000,T_GAIN=T_TABLE+40*6144;
localparam logic [31:0] POST_TAG=32'h504f0000,TARGET_TAG=32'h50520000;
localparam logic [127:0] BUNDLE=128'h19_42f1_504f_4d49584544;
logic [533:0] fs_strip_req; logic [111:0] fs_strip_rsp;
tri_oracle_FF_frame_types_v2::frame_t fs_program;
tri_oracle_image_post_types_v1::descriptor_t fs_saved;
bit ff_started=0,fs_pvalid=0,fs_row_ready=0;
bit fs_fdata=0,fs_fack=0,fs_wdata=0,fs_wack=0,fs_desc_pending=0;
wire fs_feature_ready=ff_started && !fs_fdata && !fs_fack && tick%4!=3;
wire fs_feature_data_ready=fs_fdata && tick%5!=2;
wire fs_write_ready=ff_started && !fs_wdata && !fs_wack && tick%5!=1;
wire fs_write_data_ready=fs_wdata && tick%4!=1;
integer fs_beat=0,fs_len=0,fs_fbeat=0,fs_vectors=0,fs_features=0,fs_descs=0,fs_fired=0,fs_rows=0;
integer fs_masks=0,fs_packets=0,fs_dones=0,fs_cfgs=0,fs_strips=0,fs_leases=0,fs_post_done=0;
integer fs_src[13],fs_log;
logic signed [8:0] fs_next_unit[16];logic [31:0] fs_next_tag[16];
logic [63:0] fs_addr,fs_buf[16],fs_fb[8],fs_desc_word;logic [511:0] fs_vhold;
byte unsigned fs_ir[],fs_im[],fs_pg[],fs_tg[],fs_g[],fs_u[],fs_d[],fs_gs[],fs_us[],fs_units[],fs_scales[];
logic [8:0] fs_cfg_units[4];
logic [287:0] fs_attn_settings[4];
logic [63:0] fs_featmem[ROWS*96],fs_inter_mem[22528],fs_down_mem[16384],fs_target_raw[16*1024],fs_target_meta[16*2];
bit fs_inter_seen[22528],fs_down_seen[16384],fs_tr_seen[16*1024],fs_tm_seen[16*2];
logic [63:0] fs_post_desc[ROWS];
logic [7:0] fs_keep[16*5632];
logic [31:0] fs_down[16*2048];
`else
`define FF_STAGE dut.ff_path.handoff.stage
function automatic logic [63:0] fs_word(input logic [63:0] addr);
  int n;
  logic [63:0] result;
  if(addr[2:0]!==0)$fatal(1,"unaligned feed-forward read %h",addr);
  if(addr>=R_RAW+40960 && addr<R_RAW+246*8192)
    for(int b=0;b<8;b++)result[8*b+:8]=fs_ir[int'(addr-R_RAW-40960)+b];
  else if(addr>=R_META && addr<R_META+ROWS*16)
    for(int b=0;b<8;b++)result[8*b+:8]=fs_im[int'(addr-R_META)+b];
  else if(addr>=R_GAIN && addr<R_GAIN+6144)
    for(int b=0;b<8;b++)result[8*b+:8]=fs_pg[int'(addr-R_GAIN)+b];
  else if(addr>=T_GAIN && addr<T_GAIN+6144)
    for(int b=0;b<8;b++)result[8*b+:8]=fs_tg[int'(addr-T_GAIN)+b];
  else if(addr>=G_W && addr<G_W+11534336)
    for(int b=0;b<8;b++)result[8*b+:8]=fs_g[int'(addr-G_W)+b];
  else if(addr>=U_W && addr<U_W+11534336)
    for(int b=0;b<8;b++)result[8*b+:8]=fs_u[int'(addr-U_W)+b];
  else if(addr>=D_W && addr<D_W+11534336)
    for(int b=0;b<8;b++)result[8*b+:8]=fs_d[int'(addr-D_W)+b];
  else if(addr>=G_SIG && addr<G_SIG+1441792)
    for(int b=0;b<8;b++)result[8*b+:8]=fs_gs[int'(addr-G_SIG)+b];
  else if(addr>=U_SIG && addr<U_SIG+1441792)
    for(int b=0;b<8;b++)result[8*b+:8]=fs_us[int'(addr-U_SIG)+b];
  else if(addr>=UNITS && addr<UNITS+4544)
    for(int b=0;b<8;b++)result[8*b+:8]=fs_units[int'(addr-UNITS)+b];
  else if(addr>=SCALE && addr<SCALE+1024)
    for(int b=0;b<8;b++)result[8*b+:8]=fs_scales[int'(addr-SCALE)+b];
  else if(addr>=COMPACT && addr<COMPACT+ROWS*2048)begin
    n=int'((addr-COMPACT)>>6);if(n>=fs_vectors)$fatal(1,"code read without POST ACK");
    result=compact_memory[n][addr[5:3]*64+:64];
  end else if(addr>=R_FEATURE && addr<R_FEATURE+ROWS*768)begin
    n=int'((addr-R_FEATURE)>>3);if(n/8>=fs_features)$fatal(1,"feature read without POST ACK");
    result=fs_featmem[n];
  end else if(addr>=INTER && addr<INTER+180224)begin
    n=int'((addr-INTER)>>3);if(!fs_inter_seen[n])$fatal(1,"intermediate read without ACK");result=fs_inter_mem[n];
  end else if(addr>=SCRATCH && addr<SCRATCH+131072)begin
    n=int'((addr-SCRATCH)>>3);if(!fs_down_seen[n])$fatal(1,"DOWN read without ACK");result=fs_down_mem[n];
  end else if(addr>=T_RAW+40960 && addr<T_RAW+21*8192)begin
    n=int'((addr-T_RAW-40960)>>3);if(!fs_tr_seen[n])$fatal(1,"target RAW read without ACK");result=fs_target_raw[n];
  end else if(addr>=T_META && addr<T_META+16*16)begin
    n=int'((addr-T_META)>>3);if(!fs_tm_seen[n])$fatal(1,"target metadata read without ACK");result=fs_target_meta[n];
  end else $fatal(1,"unmapped FF address %h",addr);
  return result;
endfunction

task automatic fs_load(input string path,input int count,ref byte unsigned destination[]);
  integer fd,n;
  fd=$fopen(path,"rb");check(fd!=0,{"missing input ",path});destination=new[count];
  n=$fread(destination,fd);check(n==count && $fgetc(fd)==-1,{"bad input extent ",path});$fclose(fd);
endtask
task automatic fs_dump(input integer fd,input logic [63:0] value);
  for(int b=0;b<8;b++)$fwrite(fd,"%c",value[b*8+:8]);
endtask
task automatic fs_commit(input logic [63:0] addr,value);
  int n;
  if(addr>=INTER && addr<INTER+180224)begin
    n=int'((addr-INTER)>>3);check(!fs_inter_seen[n],"duplicate intermediate");fs_inter_seen[n]=1;fs_inter_mem[n]=value;
  end else if(addr>=SCRATCH && addr<SCRATCH+131072)begin
    n=int'((addr-SCRATCH)>>3);check(!fs_down_seen[n],"duplicate DOWN line");fs_down_seen[n]=1;fs_down_mem[n]=value;
  end else if(addr>=T_RAW+40960 && addr<T_RAW+21*8192)begin
    n=int'((addr-T_RAW-40960)>>3);check(!fs_tr_seen[n],"duplicate target RAW");fs_tr_seen[n]=1;fs_target_raw[n]=value;
  end else if(addr>=T_META && addr<T_META+16*16)begin
    n=int'((addr-T_META)>>3);check(!fs_tm_seen[n],"duplicate target metadata");fs_tm_seen[n]=1;fs_target_meta[n]=value;
  end else $fatal(1,"unexpected focused FF write %h",addr);
endtask

always @(posedge clk)if(rst_n && ff_started) begin : observe_seam
  int n,t,root_idx;
  check(!op_req && !append_req && !cache_rd && (fs_fired==0 || !dut.projection_owned),"parked attention/projection transport");
  if(dut.post_cfg_fire)begin check(fs_fired==0 && !dut.ff_owner,"real POST admission once");fs_fired++;end
  if(dut.normal_post_done_valid && dut.normal_post_ready)begin
    check(fs_fired==1 && fs_post_done==0 && fs_vectors==LINES && fs_features==ROWS*12 && fs_descs==ROWS &&
      !dut.post_done_error && dut.post_done_tag_base==POST_TAG && dut.post_done_count==ROWS &&
      dut.post_done_layer==19 && dut.post_done_epoch==EPOCH && dut.post_done_bundle_id==BUNDLE && owned,
      "real POST handoff event and lease");
    fs_post_done++;
  end
  if(v_req && v_ready)begin
    check(!dut.ff_owner && fs_vectors<LINES && v_address==COMPACT+64'(fs_vectors)*64 && !$isunknown(v_data),"POST vector");
    fs_vhold<=v_data;v_ack<=1;
  end
  if(v_ack && v_ack_ready)begin
    compact_memory[fs_vectors]<=fs_vhold;
    for(int k=0;k<8;k++)fs_dump(fs_src[0],fs_vhold[k*64+:64]);
    fs_vectors++;v_ack<=0;
  end
  if(feature_req && fs_feature_ready)begin
    check(!dut.ff_owner && fs_features<ROWS*12 && dut.feature_req_length==8 &&
      dut.feature_req_address==R_FEATURE+64'(fs_features)*64,"POST feature line");
    fs_fdata<=1;fs_fbeat<=0;
  end
  if(feature_data && fs_feature_data_ready)begin
    check(dut.feature_strobe===8'hff && !$isunknown(dut.feature_data) && dut.feature_data_last===(fs_fbeat==7),"feature beats");
    fs_fb[fs_fbeat]<=dut.feature_data;fs_fbeat<=fs_fbeat+1;
    if(dut.feature_data_last)begin fs_fdata<=0;fs_fack<=1;end
  end
  if(fs_fack && dut.feature_rsp_ready)begin
    for(int k=0;k<8;k++)begin fs_featmem[8*fs_features+k]=fs_fb[k];fs_dump(fs_src[1],fs_fb[k]);end
    fs_features++;fs_fack<=0;
  end
  if(st_req && st_ready && st_write)begin
    check(!dut.ff_owner && fs_descs<ROWS && !fs_desc_pending && int'(st_word)==256+fs_descs &&
          fs_vectors==(fs_descs+1)*32 && !$isunknown(st_data),"physical POST descriptor write");
    fs_desc_pending<=1;fs_desc_word<=st_data;
  end
  if(fs_desc_pending && st_rp && st_consume)begin
    check(!st_error,"physical POST descriptor ACK");
    fs_post_desc[fs_descs]=fs_desc_word;fs_dump(fs_src[2],fs_desc_word);fs_descs++;fs_desc_pending<=0;
  end
  if(wr_req && fs_write_ready)begin
    check(dut.ff_owner && fs_post_done==1 && dut.wr_length inside {[1:16]} && dut.wr_address[2:0]==0,
          "FF-owned scalar write");fs_addr<=dut.wr_address;fs_len<=int'(dut.wr_length);fs_beat<=0;fs_wdata<=1;
  end
  if(wr_data && fs_write_data_ready)begin
    check(dut.wr_strobe===8'hff && !$isunknown(dut.wr_data) && dut.wr_last===(fs_beat==fs_len-1),"complete scalar write payload");
    fs_buf[fs_beat]<=dut.wr_data;fs_beat<=fs_beat+1;
    if(dut.wr_last)begin fs_wdata<=0;fs_wack<=1;end
  end
  if(fs_wack && dut.wr_rsp_ready)begin
    for(int k=0;k<fs_len;k++)fs_commit(fs_addr+64'(k)*8,fs_buf[k]);
    fs_wack<=0;
  end
  if(`FF_STAGE.n_cfg_offer && `FF_STAGE.n_cfg_ready)begin
    check(dut.ff_owner && fs_cfgs==0 && fs_post_done==1 && `FF_STAGE.launch.tokens==16 &&
          `FF_STAGE.launch.tag==POST_TAG && `FF_STAGE.launch.correction_enable && `FF_STAGE.launch.row_enable &&
          `FF_STAGE.launch.activation_base==COMPACT && `FF_STAGE.launch.intermediate_base==INTER,
          "first trained correction-enabled batch admission");
    for(int i=0;i<16;i++)begin
      root_idx=int'(`FF_STAGE.c_batch.rows[i].original_root);
      check(`FF_STAGE.c_batch.rows[i].frame_rank==10'(i) &&
            `FF_STAGE.c_batch.rows[i].raw_input_rank==10'(i) &&
            fs_post_desc[i][31:0]===`FF_STAGE.c_batch.rows[i].source_tag &&
            fs_post_desc[i][41:32]===10'(root_idx) &&
            fs_post_desc[i][60:52]===`FF_STAGE.c_batch.rows[i].activation_unit,
            "actual retained descriptor -> signed trained activation scale");
    end
    fs_cfgs++;
  end
  if(`FF_STAGE.mask_valid && `FF_STAGE.mask_ready)begin
    n=int'(`FF_STAGE.mask_count);
    check(fs_masks<71 && `FF_STAGE.mask_tag==POST_TAG && int'(`FF_STAGE.mask_start)==80*fs_masks &&
          n==(fs_masks==70 ? 32:80) && `FF_STAGE.mask_last===(fs_masks==70),"trained KEEP packet order");
    for(int i=0;i<16;i++)for(int lane=0;lane<n;lane++)begin
      check(!$isunknown(`FF_STAGE.mask_bits[i*80+lane]),"unknown KEEP bit");
      fs_keep[i*5632+80*fs_masks+lane]={7'd0,`FF_STAGE.mask_bits[i*80+lane]};
    end
    fs_masks++;
  end
  if(`FF_STAGE.n_valid && `FF_STAGE.n_ready)begin
    t=int'(`FF_STAGE.n_token);n=int'(`FF_STAGE.n_count);
    check(fs_cfgs==1 && fs_packets<208 && t==fs_packets%16 && `FF_STAGE.n_start==16'((fs_packets/16)*160) &&
          `FF_STAGE.n_tag==POST_TAG && n==(fs_packets/16==12 ? 128:160) && `FF_STAGE.n_last===(fs_packets==207),
          "actual 16-token DOWN packet order");
    for(int k=0;k<n;k++)begin
      check(!$isunknown(`FF_STAGE.n_data[k*32+:32]),"unknown DOWN lane");
      fs_down[t*2048+int'(`FF_STAGE.n_start)+k]=`FF_STAGE.n_data[k*32+:32];
    end
    fs_packets++;
  end
  if(`FF_STAGE.n_done_fire)begin check(!`FF_STAGE.n_error && fs_packets==208 && fs_dones==0,"native FF terminal");fs_dones++;end
  if(`FF_STAGE.next_c_response.out_valid && `FF_STAGE.next_c_request.out_ready)begin
    check(!`FF_STAGE.next_c_response.out_error && fs_strips<16*256 &&
      `FF_STAGE.next_c_response.out_tag==TARGET_TAG+32'(fs_strips/256) &&
      `FF_STAGE.next_c_response.out_count==8 && `FF_STAGE.next_c_response.out_index==8'(fs_strips%256) &&
      `FF_STAGE.next_c_response.out_last===(fs_strips%256==255),"live next layer normalized strip");
    t=fs_strips/256;
    check(!$isunknown({`FF_STAGE.next_c_response.out_activation,`FF_STAGE.next_c_response.out_exponent,
          `FF_STAGE.next_c_response.out_outlier_mask,`FF_STAGE.next_c_response.out_normalized_negative,
          `FF_STAGE.next_c_response.out_outlier_negative}),"unknown normalized next-layer strip");
    if(fs_strips%256==0)begin
      fs_next_unit[t]=`FF_STAGE.next_c_response.out_exponent;fs_next_tag[t]=`FF_STAGE.next_c_response.out_tag;
      $fwrite(fs_src[10],"%c%c",fs_next_unit[t][7:0],{8{fs_next_unit[t][8]}});
      for(int b=0;b<4;b++)$fwrite(fs_src[11],"%c",fs_next_tag[t][b*8+:8]);
    end
    check(`FF_STAGE.next_c_response.out_exponent===fs_next_unit[t] &&
          `FF_STAGE.next_c_response.out_tag===fs_next_tag[t],"next-layer tag/scale changed during a row");
    $fwrite(fs_src[12],"%c%c%c",`FF_STAGE.next_c_response.out_outlier_mask,
            `FF_STAGE.next_c_response.out_normalized_negative,`FF_STAGE.next_c_response.out_outlier_negative);
    fs_dump(fs_src[8],`FF_STAGE.next_c_response.out_activation);fs_strips++;
  end
  if(dut.ff_owner)check(fs_post_done==1 && owned && protect && !dut.ff_epoch_fault &&
    !dut.ff_frame_done_valid && !dut.mixed_done_valid,"retained lease until whole frame completes");
  if(release_req && release_ack)begin fs_leases++;$fatal(1,"early lease release during B16 prefix");end
  if(dut.ff_row_done_valid && fs_row_ready)begin
    check(dut.ff_owner && owned && !dut.ff_row_done_error && !dut.ff_epoch_fault && !dut.ff_frame_done_valid &&
          fs_rows<16 && int'(dut.ff_row_done_rank)==fs_rows && dut.ff_row_done_tag==TARGET_TAG+32'(fs_rows) &&
          fs_strips==(fs_rows+1)*256 && !fs_wack && !fs_wdata,
          "accepted FF row only after target RAW, metadata and 256 downstream strips");
    $fdisplay(fs_log,"ROW %0d %08h %0d",fs_rows,dut.ff_row_done_tag,fs_strips);
    fs_rows++;
  end
end
`undef FF_STAGE

task automatic fs_make_context;
  logic [63:0] bases[12],extents[12];
  fs_program='0;
  fs_program.correction_enable=1;
  fs_program.common.source_tag=POST_TAG;fs_program.common.source_layer=19;fs_program.common.source_epoch=EPOCH;
  fs_program.common.image_start=5;fs_program.common.input_count=ROWS;fs_program.common.kept_count=ROWS;
  fs_program.common.bundle=BUNDLE;fs_program.common.phase=1;fs_program.common.normalization_role=1;
  fs_program.common.raw_base=R_RAW;fs_program.common.raw_bytes=246*8192;
  fs_program.common.metadata_base=R_META;fs_program.common.metadata_bytes=ROWS*16;
  fs_program.common.down_table_base=SCALE;fs_program.common.down_scratch_base=SCRATCH;fs_program.common.down_scratch_bytes=131072;
  fs_program.common.target_raw_base=T_RAW;fs_program.common.target_raw_bytes=246*8192;
  fs_program.common.target_metadata_base=T_META;fs_program.common.target_metadata_bytes=ROWS*16;
  fs_program.common.gamma_table_base=T_TABLE;fs_program.common.gamma_table_bytes=276480;
  fs_program.common.target_gamma_base=T_GAIN;fs_program.common.target_gamma_bytes=6144;fs_program.common.target_gamma_index=40;
  fs_program.common.target_gamma_exponent=fs_cfg_units[3][7:0];
  fs_program.common.target_layer=20;fs_program.common.target_epoch=16'h42f2;
  fs_program.common.target_tag_base=TARGET_TAG;fs_program.common.target_count=ROWS;fs_program.common.target_role=0;
  fs_program.common.gate_weight_unit=fs_cfg_units[0];fs_program.common.up_weight_unit=fs_cfg_units[1];
  fs_program.common.down_weight_unit=fs_cfg_units[2];fs_program.upstream_input_count=ROWS;
  fs_program.post_code_base=COMPACT;fs_program.post_feature_base=R_FEATURE;fs_program.post_feature_bytes=ROWS*768;
  fs_program.gate_base=G_W;fs_program.up_base=U_W;fs_program.down_base=D_W;
  fs_program.gate_sign_base=G_SIG;fs_program.up_sign_base=U_SIG;
  fs_program.gate_sign_bytes=1441792;fs_program.up_sign_bytes=1441792;
  fs_program.row_units_base=UNITS;fs_program.row_units_bytes=4544;
  fs_program.intermediate_base=INTER;fs_program.intermediate_bytes=180224;
  bases='{COMPACT,R_FEATURE,G_SIG,U_SIG,G_W,U_W,D_W,UNITS,INTER,SCALE,R_RAW,R_META};
  extents='{ROWS*2048,ROWS*768,1441792,1441792,11534336,11534336,11534336,4544,180224,1024,246*8192,ROWS*16};
  fs_program.common.protected_count=12;
  foreach(bases[i])begin fs_program.common.protected_base[i]=bases[i];fs_program.common.protected_bytes[i]=extents[i];end

  fs_saved='0;fs_saved.attention_tag=TAG;fs_saved.generation=32'h19000001;fs_saved.target_tag_base=POST_TAG;
  fs_saved.streaming=~32'hfd6c64bf;fs_saved.score_shifts=fs_attn_settings[0][223:0];
  fs_saved.value_exponents=fs_attn_settings[1][35:0];fs_saved.weight_units=fs_attn_settings[2];fs_saved.output_units=fs_attn_settings[3];
  fs_saved.spool_base=64'h50000000;fs_saved.code_base=64'h51000000;fs_saved.o_weight_base=64'h52000000;
  fs_saved.o_weight_bytes=4194304;fs_saved.o_base=64'h53000000;fs_saved.o_bytes=2048;
  fs_saved.raw_base=RAW;fs_saved.raw_bytes=246*8192;fs_saved.metadata_base=META;fs_saved.metadata_bytes=ROWS*16;
  fs_saved.target_raw_base=R_RAW;fs_saved.target_raw_bytes=246*8192;fs_saved.target_metadata_base=R_META;
  fs_saved.target_metadata_bytes=ROWS*16;fs_saved.gamma_base=R_GAIN;fs_saved.gamma_bytes=6144;
  fs_saved.gamma_exponent=-8'sd23;fs_saved.feature_base=R_FEATURE;fs_saved.feature_bytes=ROWS*768;fs_saved.bundle_id=BUNDLE;
  fs_saved.text_source_base=64'h58000000;fs_saved.text_source_bytes=281*16384;
  fs_saved.text_target_base=64'h59000000;fs_saved.text_target_bytes=281*8192;fs_saved.text_source_unit=-10'sd26;
endtask

task automatic run_ff_continuation;
  string archived,old_inputs,model,output_root,path;
  string files[13]='{"post_codes","post_features","post_descriptors","keep","intermediate","correction","down",
                      "target_raw","next_codes","target_metadata","next_units_i16le","next_tags_u32le","next_features"};
  check($value$plusargs("ACTUAL_POST=%s",archived) && $value$plusargs("OLD_INPUTS=%s",old_inputs) &&
        $value$plusargs("FF_MODEL=%s",model) && $value$plusargs("FF_OUTPUT=%s",output_root),"focused paths");
  fs_load({archived,"/image_raw.bin"},ROWS*8192,fs_ir);fs_load({archived,"/image_metadata.bin"},ROWS*16,fs_im);
  fs_load({old_inputs,"/post_gain24.bin"},6144,fs_pg);
  fs_load({model,"/target_gamma_i24_le.bin"},6144,fs_tg);
  fs_load({model,"/weights/gate_full_i8.bin"},11534336,fs_g);fs_load({model,"/weights/up_full_i8.bin"},11534336,fs_u);
  fs_load({model,"/weights/down_full_i8.bin"},11534336,fs_d);
  fs_load({model,"/weights/gate_signs_group_major.bin"},1441792,fs_gs);
  fs_load({model,"/weights/up_signs_group_major.bin"},1441792,fs_us);
  fs_load({model,"/row_fixture/row_units.bin"},4544,fs_units);fs_load({model,"/row_fixture/down_scale_deltas.bin"},1024,fs_scales);
  $readmemh({old_inputs,"/row_settings.hex"},fs_attn_settings);$readmemh("ff_units.hex",fs_cfg_units);
  fs_make_context();
  foreach(files[i])begin path={output_root,"/",files[i],".bin"};fs_src[i]=$fopen(path,"wb");check(fs_src[i]!=0,{"new ",path});end
  fs_log=$fopen({output_root,"/rows.journal"},"w");check(fs_log!=0,"fresh FF row ledger");
  check(dut.phase==dut.Prepare && !v_ack && !read_busy && !rd_valid && owned &&
        dut.kept==ROWS && dut.pre_tag==TAG && dut.epoch==EPOCH,"actual PRE ended at known cutpoint");
  ff_started=1;fs_pvalid=1;
  do @(posedge clk);while(!dut.ff_program_ready);
  @(negedge clk);fs_pvalid=0;
  // Set only historical digital scheduler registers; each subsequent POSedge
  // belongs to the design. No consumer grant, handshake, SRAM or compute
  // state is initialized here. The old (unreplayed) cache cannot be retired.
  $deposit(dut.saved,fs_saved);$deposit(dut.image_rows_written,11'd241);$deposit(dut.text_rows_written,11'd40);
  $deposit(dut.text_rows_pending,11'd0);$deposit(dut.scalar_rows,1'b0);$deposit(dut.mixed_active,1'b1);
  $deposit(dut.cache_base,64'h30000000);$deposit(dut.cache_bytes,64'd2621440);
  $deposit(dut.model_base,64'h20000000);$deposit(dut.model_bytes,64'd5242880);
  // PRE alone leaves the inactive QKV owner's flopped fabric selector in its
  // power-on projection position. The previous native run transferred it to
  // attention after all 11240 cache writes. Keep that historical selection;
  // its parked protocol cannot originate requests during this focused replay.
  $deposit(dut.attention.frame.owner.controller.projection_owned,1'b0);
  $deposit(dut.phase,dut.PostOffer);
  fs_row_ready=1;
  do @(negedge clk);while(fs_rows<16);
  fs_row_ready=0;
  check(fs_rows==16 && dut.ff_completed_rows==16 && fs_post_done==1 && fs_cfgs==1 && fs_dones==1 &&
    fs_masks==71 && fs_packets==208 && fs_strips==4096 && fs_leases==0 && owned && dut.ff_owner &&
    !dut.ff_frame_done_valid && !dut.mixed_done_valid && !dut.ff_epoch_fault && !reset_required,
    "first sixteen retire with lease held for 225 remaining image rows");
  foreach(fs_keep[i])$fwrite(fs_src[3],"%c",fs_keep[i]);
  foreach(fs_inter_mem[i])begin
    check(fs_inter_seen[i],"unpublished clipping plane");fs_dump(i<11264?fs_src[4]:fs_src[5],fs_inter_mem[i]);
  end
  foreach(fs_down_mem[i])begin
    check(fs_down_seen[i] && fs_down_mem[i]==={fs_down[i*2+1],fs_down[i*2]},"DOWN accepted lanes match acknowledged scratch");
    fs_dump(fs_src[6],fs_down_mem[i]);
  end
  foreach(fs_target_raw[i])begin check(fs_tr_seen[i],"unpublished target RAW");fs_dump(fs_src[7],fs_target_raw[i]);end
  foreach(fs_target_meta[i])begin check(fs_tm_seen[i],"unpublished target metadata");fs_dump(fs_src[9],fs_target_meta[i]);end
  foreach(fs_src[i])$fclose(fs_src[i]);$fclose(fs_log);
  $display("LAYER19_FF_B16_PASS post_rows=241 batch_rows=%0d masks=%0d down_packets=%0d next_strips=%0d released=%0d correction=1",
           fs_rows,fs_masks,fs_packets,fs_strips,fs_leases);
endtask
`endif
