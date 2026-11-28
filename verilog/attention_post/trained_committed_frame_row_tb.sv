`timescale 1ns/1ps
`default_nettype none
// The producer boundary receives captured trained vectors. Actual store writes,
// cache reads, attention arithmetic and output publication run in hardware.
module trained_committed_frame_row_tb;
  localparam logic [63:0] CACHE=64'h30000000, WEIGHTS=64'h20000000;
  logic clk=0,rst_n=0,cancel,cfg_valid,cfg_ready;
  always #5 clk=~clk;
  logic [31:0] cfg_tag,cfg_generation;
  logic [4:0] cfg_layer,cfg_tokens;
  logic [15:0] cfg_epoch;
  logic [9:0] cfg_slot;
  logic [63:0] cfg_activation_base,cfg_activation_bytes,cfg_weight_base,cfg_weight_bytes,cfg_cache_base,cfg_cache_bytes;
  logic [239:0] cfg_shifts,producer_cfg_shifts;
  logic [95:0] cfg_shift_biases,producer_cfg_shift_biases;
  logic [359:0] cfg_head_units;
  logic producer_cfg_valid,producer_cfg_ready,producer_enabled;
  logic [31:0] producer_cfg_tag;
  logic [4:0] producer_cfg_tokens;
  logic [63:0] producer_cfg_activation_base,producer_cfg_weight_base;
  logic source_valid,source_last,source_ready,source_done_valid,source_done_error,source_done_ready;
  logic [31:0] source_tag,source_done_tag;
  logic [5:0] source_head;
  logic [3:0] source_token;
  logic [511:0] source_data;
  logic cache_write_valid,cache_write_ready,cache_write_rsp_valid,cache_write_rsp_error,cache_write_rsp_ready;
  logic [63:0] cache_write_address;
  logic [511:0] cache_write_data;
  logic [4:0] cache_write_length;
  logic done_valid,done_error,done_ready,committed_valid,retire_valid,retire_ready,busy,fault,reset_required;
  logic [31:0] done_tag,done_generation;
  logic [9:0] committed_first_slot;
  logic [10:0] committed_tokens;
  logic read_valid,read_ready,read_result_valid,read_result_ready,read_result_error;
  logic [31:0] read_tag,read_generation,read_result_tag,read_result_generation;
  logic [4:0] read_layer,read_result_layer;
  logic [15:0] read_epoch,read_result_epoch;
  logic [5:0] read_head,read_result_head;
  logic [9:0] read_slot,read_result_slot;
  logic signed [8:0] read_result_unit;
  logic [511:0] read_result_data;
  logic memory_read_valid,memory_read_ready,memory_rsp_valid,memory_rsp_last,memory_rsp_error,memory_rsp_ready;
  logic [63:0] memory_read_address,memory_rsp_data;
  logic [4:0] memory_read_length;
  tri_oracle_committed_qkv_cache_v1 #(.FRAME_APPEND(1'b1)) cache (.*);
  localparam logic [31:0] TAG=32'h1902ca11, GENERATION=32'h19000001;
  localparam logic [15:0] EPOCH=16'h03e2;
  localparam logic [63:0] SCRATCH=64'h400, CODES=64'h4000;
  logic [511:0] captured[40*281],stored[40*281],pending_write,read_payload;
  bit acknowledged[40*281];
  logic [359:0] constants[2];
  logic [5:0] biases[281];
  logic [287:0] config_row[6];
  logic [2047:0] raw_gold[32];
  logic [7:0] code_gold[2048];
  logic [9:0] sizes[281],causal_sizes[39621];
  logic [10:0] positions[281];
  integer query_requests[32];
  bit seen_keys[32][281],seen_values[32][281];
  integer fault_mode=0,active_rank=280,low_rank=280,high_rank=281,row_cycle_start=0;
  integer trace_fd;
  bit multiple_rows=0;
  string comparisons,trace_name;
  logic [2047:0] frame_raw[281*32];
  logic [511:0] frame_codes[281*32];
  logic [9:0] frame_units[281];
  bit stale_injected=0;
  logic [15:0] size_req_query,size_rsp_query;
  logic [10:0] size_req_position,size_rsp_position,row_position;

  string fixture,row_dir,causal_dir;
  integer cycles=0,first,tokens,writes=0,acks=0,read_headers=0,read_beats=0,read_results=0;
  integer packet,read_beat,write_index,stale_rejections=0,nonunit_sizes=0,size_reads=0,physical_commands=0;
  integer start_writes;
  logic [31:0] row_generation=GENERATION;
  logic [15:0] row_query=280;
  logic row_valid=0,row_ready,row_cfg_error,row_done_valid,row_done_error,row_done_ready=0;
  logic row_fault,row_busy,collected;
  logic [31:0] row_done_tag;
  logic [15:0] row_done_query,row_done_epoch;
  logic signed [9:0] row_done_unit;
  logic [7:0] error_code;
  logic size_req_valid,size_req_ready,size_rsp_valid,size_rsp_ready,size_rsp_error;
`ifndef TRI_ORACLE_COMMITTED_LIVE_SIZES
  initial size_rsp_valid=0;
  assign size_rsp_error=0;
`endif
  logic [31:0] size_req_tag,size_req_generation,size_rsp_tag,size_rsp_generation;
  logic [4:0] size_req_layer,size_rsp_layer;
  logic [15:0] size_req_epoch,size_rsp_epoch;
  logic [9:0] size_req_slot,size_rsp_slot,size_rsp_size;
  logic wr_req_valid,wr_req_ready,wr_data_valid,wr_data_ready,wr_last,wr_rsp_ready,wr_rsp_valid;
  logic rd_req_valid,rd_req_ready,rd_rsp_valid,rd_rsp_ready,rd_last;
  logic [63:0] wr_address,wr_data,rd_address,rd_data;
  logic [4:0] wr_length,rd_length;
  logic [63:0] memory[2304],pending[16];
  bit written[2304];
  integer write_word,write_len,write_beat,read_word,read_len,scratch_beat,code_words=0;
  logic writing=0,write_reply=0,reading=0;
  tri_oracle_fabric_owner_types::request_t fabric_request;
  tri_oracle_fabric_owner_types::response_t fabric_response;
  tri_oracle_wac_softmax_types::request_t softmax_request;
  tri_oracle_wac_softmax_types::response_t softmax_response;

  wire frame_complete=committed_valid && committed_first_slot==0 && committed_tokens==281;
  tri_oracle_frame_attention_row row(
    .clk,.rst_n,.cancel,.frame_complete,.frame_tag(done_tag),.frame_generation(done_generation),
    .frame_layer(5'd19),.frame_epoch(EPOCH),.frame_first_slot(committed_first_slot),.frame_tokens(committed_tokens),
    .cfg_valid(row_valid),.cfg_ready(row_ready),.cfg_error(row_cfg_error),.cfg_tag(TAG),.cfg_generation(row_generation),
    .cfg_layer(5'd19),.cfg_epoch(EPOCH),.cfg_query(row_query),.cfg_query_position(row_position),.cfg_streaming(config_row[0][31:0]),
    .cfg_score_shifts(config_row[1][223:0]),.cfg_value_exponents(config_row[2][35:0]),
    .cfg_weight_units(config_row[3]),.cfg_output_units(config_row[4]),.cfg_spool_base(SCRATCH),.cfg_code_base(CODES),
    .all_contexts_collected(collected),.done_valid(row_done_valid),.done_error(row_done_error),.done_ready(row_done_ready),
    .done_tag(row_done_tag),.done_epoch(row_done_epoch),.done_query(row_done_query),.done_unit(row_done_unit),
    .reset_required(row_fault),.busy(row_busy),.size_rsp_error,.wr_error(1'b0),.rd_error(1'b0),.*
  );
  `ifdef TRI_ORACLE_COMMITTED_LIVE_SIZES
    `include "verilog/attention_post/committed_frame_online_sizes.svh"
  `endif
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
        .out_data(fabric_response.out_data), .softmax_request(softmax_request), .softmax_response(softmax_response),
      `ifdef TRI_ORACLE_COMMITTED_LIVE_SIZES
        .merge_sign_data(live_sign_data), .merge_sign_control('0), .merge_sign_counts(),
        .merge_table_request('0), .merge_table_word(), .token_sizes_request(live_count_request), .token_sizes_response(live_count_response),
        .merge_request(live_merge_request), .merge_response(live_merge_response),
      `else
        .merge_sign_data('0), .merge_sign_control('0), .merge_sign_counts(),
        .merge_table_request('0), .merge_table_word(), .token_sizes_request('0), .token_sizes_response(),
        .merge_request('0), .merge_response(),
      `endif
        .strip_rst_n(fabric_request.rst_n), .strip_request('0), .strip_response(),
        .head_request('0), .head_response()
    );

  task automatic check(input logic ok,input string message);
    if(ok!==1'b1) $fatal(1,"TRAINED_COMMITTED_ROW_ASSERT cycle=%0d %s",cycles,message);
  endtask
  assign cfg_tag=TAG; assign cfg_generation=GENERATION; assign cfg_layer=19; assign cfg_epoch=EPOCH;
  assign cfg_activation_base=64'h10000000+64'(first)*2048; assign cfg_activation_bytes=64'(tokens)*2048;
  assign cfg_weight_base=WEIGHTS; assign cfg_weight_bytes=5242880;
  assign cfg_cache_base=CACHE; assign cfg_cache_bytes=2621440; assign cfg_shifts=constants[0][239:0]; assign cfg_head_units=constants[1];
  assign cfg_slot=10'(first); assign cfg_tokens=5'(tokens);
  assign producer_cfg_ready=1; assign source_tag=TAG; assign source_done_error=0; assign source_done_tag=TAG;
  assign cache_write_ready=!cache_write_rsp_valid && cycles%5!=0; assign cache_write_rsp_error=0;
  assign memory_read_ready=!memory_rsp_valid && cycles%4!=2;
  assign memory_rsp_data=read_payload[64*read_beat+:64]; assign memory_rsp_last=read_beat==7; assign memory_rsp_error=0;
  `ifndef TRI_ORACLE_COMMITTED_LIVE_SIZES
  assign size_req_ready=!size_rsp_valid && cycles%5!=2;
  `endif
  assign wr_req_ready=!writing && !write_reply; assign wr_data_ready=writing && cycles%4!=0; assign wr_rsp_valid=write_reply;
  assign rd_req_ready=!reading; assign rd_rsp_valid=reading; assign rd_data=memory[read_word+scratch_beat];
  assign rd_last=scratch_beat==read_len-1;

  always @(posedge clk) if(rst_n) begin
    integer head,slot,index,offset,rank;
    cycles<=cycles+1; check(cycles-row_cycle_start<1000000 && !fault && !reset_required,"bounded healthy cache");
    if(fabric_request.cmd_valid && fabric_response.cmd_ready) physical_commands<=physical_commands+1;
    if(cache_write_valid && cache_write_ready) begin
      offset=writes-start_writes; head=(offset/(2*tokens))*2+offset%2; slot=first+(offset%(2*tokens))/2;
      index=head*281+slot;
      check(head<40 && !acknowledged[index] && cache_write_length===5'd8
            && cache_write_address===CACHE+64'(head)*65536+64'(slot)*64
            && cache_write_data===captured[index],"actual trained vector written to expected address");
      write_index<=index; pending_write<=cache_write_data; cache_write_rsp_valid<=1; writes<=writes+1;
    end
    if(cache_write_rsp_valid && cache_write_rsp_ready) begin
      stored[write_index]<=pending_write; acknowledged[write_index]<=1; acks<=acks+1; cache_write_rsp_valid<=0;
    end
    if(!fault_mode && row.tensor_req_valid && row.tensor_req_ready) begin
      head=int'(row.tensor_req_head); slot=int'(row.tensor_req_key);
      check(row.tensor_req_query===16'(active_rank) && row.tensor_req_tag===TAG && row.tensor_req_epoch===EPOCH,"broker request frame");
      if(row.tensor_req_kind==0) begin
        check(slot==0,"query sentinel"); query_requests[head]<=query_requests[head]+1;
      end else begin
        check(slot<=active_rank && (!config_row[0][head] || slot<32 || slot+32>active_rank),"selected head/key");
        if(row.tensor_req_kind==1) begin check(!seen_keys[head][slot],"unique selected key"); seen_keys[head][slot]<=1; end
        else begin check(row.tensor_req_kind===2'd2 && !seen_values[head][slot],"unique selected value"); seen_values[head][slot]<=1; end
      end
    end
    if(memory_read_valid && memory_read_ready) begin
      index=int'(read_head)*281+int'(read_slot);
      check(frame_complete && acknowledged[index] && memory_read_length===5'd8
            && memory_read_address===CACHE+64'(read_head)*65536+64'(read_slot)*64,"access only acknowledged head and slot");
      read_payload<=stored[index]; read_beat<=0; memory_rsp_valid<=1; read_headers<=read_headers+1;
    end
    if(memory_rsp_valid && memory_rsp_ready) begin
      read_beats<=read_beats+1;
      if(read_beat==7) memory_rsp_valid<=0; else read_beat<=read_beat+1;
    end
    if(read_result_valid && read_result_ready) begin
      check(!read_result_error && read_result_tag===TAG && read_result_generation===GENERATION
            && read_result_layer===5'd19 && read_result_epoch===EPOCH && read_result_head===read_head && read_result_slot===read_slot
            && read_result_data===captured[int'(read_head)*281+int'(read_slot)]
            && read_result_unit===$signed(constants[1][9*int'(read_head)+:9]),"returned trained tensor identity, unit and bytes");
      read_results<=read_results+1;
    end
    `ifndef TRI_ORACLE_COMMITTED_LIVE_SIZES
    if(size_req_valid && size_req_ready) begin
      check(frame_complete && size_req_slot<=280 && size_req_tag===TAG && size_req_generation===GENERATION
           && size_req_layer===5'd19 && size_req_epoch===EPOCH,"causal size lookup identity");
      size_rsp_slot<=size_req_slot; size_rsp_tag<=size_req_tag; size_rsp_generation<=size_req_generation;
      rank=active_rank;
      check(size_req_query===16'(rank) && size_req_position===positions[rank] && int'(size_req_slot)<=rank,"size lookup belongs to admitted original query prefix");
      index=rank*(rank+1)/2+int'(size_req_slot);
      size_rsp_query<=size_req_query; size_rsp_position<=size_req_position;
      size_rsp_layer<=size_req_layer; size_rsp_epoch<=size_req_epoch; size_rsp_size<=causal_sizes[index]; size_rsp_valid<=1;
      if(rank==280) check(causal_sizes[index]===sizes[size_req_slot],"trained last-row size table");
      if(fault_mode!=0 && size_req_slot==127 && !stale_injected) begin
        check(causal_sizes[index]===10'd4 && sizes[size_req_slot]===10'd7,"stale query would return an observably incorrect multiplicity");
        if(fault_mode==1) size_rsp_query<=280;
        else size_rsp_position<=positions[280];
        size_rsp_size<=sizes[size_req_slot]; stale_injected<=1;
      end
      size_reads<=size_reads+1; if(causal_sizes[index]>1) nonunit_sizes<=nonunit_sizes+1;
    end
    if(size_rsp_valid && size_rsp_ready) size_rsp_valid<=0;
    `endif
    if(wr_req_valid && wr_req_ready) begin
      check(!$isunknown({wr_address,wr_length}) && wr_address[2:0]==0 &&
            ((wr_address>=SCRATCH && wr_address<SCRATCH+8192 && wr_address[6:0]==0 && wr_length==16) ||
             (wr_address>=SCRATCH+8192 && wr_address<SCRATCH+8448 && wr_length==1) ||
             (wr_address>=CODES && wr_address<CODES+2048 && wr_address[4:0]==0 && wr_length==4)),"bounded spool write");
      writing<=1; write_word<=int'(wr_address>>3); write_len<=int'(wr_length); write_beat<=0;
    end
    if(wr_data_valid && wr_data_ready) begin
      check(!$isunknown(wr_data) && wr_last===(write_beat==write_len-1),"known spool beat and last");
      pending[write_beat]<=wr_data; write_beat<=write_beat+1;
      if(wr_last) begin writing<=0; write_reply<=1; end
    end
    if(wr_rsp_valid && wr_rsp_ready) begin
      for(int w=0;w<write_len;w++) begin
        check(!written[write_word+w],"unique acknowledged scratch word");
        written[write_word+w]<=1; memory[write_word+w]<=pending[w];
      end
      if(write_word>=int'(CODES>>3)) code_words<=code_words+write_len;
      write_reply<=0;
    end
    if(rd_req_valid && rd_req_ready) begin
      check(rd_address>=SCRATCH && rd_address+64'(rd_length)*8<=SCRATCH+8448 && rd_address[2:0]==0
            && rd_length inside {[1:16]},"bounded spool read");
      reading<=1; read_word<=int'(rd_address>>3); read_len<=int'(rd_length); scratch_beat<=0;
    end
    if(rd_rsp_valid && rd_rsp_ready) begin
      check(written[read_word+scratch_beat],"read only acknowledged spool storage");
      if(rd_last) reading<=0; else scratch_beat<=scratch_beat+1;
    end
  end

  task automatic reject(input logic [31:0] generation,input integer query_rank);
    row_generation=generation; row_query=16'(query_rank); row_position=query_rank<281 ? positions[query_rank] : 11'd616;
    @(negedge clk); row_valid=1; #1ps; check(row_cfg_error,"invalid descriptor diagnosed");
    do @(posedge clk); while(!row_ready);
    @(negedge clk); row_valid=0; wait(row_done_valid===1'b1);
    #1ps; check(row_done_error && error_code===8'h80 && !row_fault && !read_headers && !size_reads
              && !physical_commands && !code_words,"invalid descriptor denied all side effects");
    row_done_ready=1; @(posedge clk); @(negedge clk); row_done_ready=0; stale_rejections++;
  endtask

  function automatic integer selected_for(input integer head);
    return config_row[0][head] && active_rank+1>64 ? 64 : active_rank+1;
  endfunction
  initial begin
    integer expected_queries,expected_pairs,expected_nonunit;
    check($value$plusargs("FRAME=%s",fixture) && $value$plusargs("ROW=%s",row_dir) && $value$plusargs("CAUSAL=%s",causal_dir),"trained fixture directories");
    if(!$value$plusargs("FAULT=%d",fault_mode)) fault_mode=0;
    check(fault_mode inside {[0:2]},"supported size response mode");
    $readmemh({causal_dir,"/positions.hex"},positions); $readmemh({causal_dir,"/lookup_gold.hex"},causal_sizes);
    check(positions[150]===11'd379 && positions[280]===11'd615,"retained compact rank to original position");
    multiple_rows=$value$plusargs("COMPARISONS=%s",comparisons);
    if(multiple_rows) begin
      check(fault_mode==0 && $value$plusargs("FIRST_ROW=%d",low_rank) && $value$plusargs("STOP_ROW=%d",high_rank)
            && $value$plusargs("ROW_TRACE=%s",trace_name) && low_rank>=0 && low_rank<high_rank && high_rank<=281,"valid multirow interval");
      $readmemh({comparisons,"/raw.hex"},frame_raw); $readmemh({comparisons,"/codes.hex"},frame_codes);
      $readmemh({comparisons,"/units.hex"},frame_units);
      trace_fd=$fopen(trace_name,"wb"); check(trace_fd!=0,"open fresh physical writeback trace");
    end else if(fault_mode!=0) begin low_rank=150; high_rank=151; end
    foreach(query_requests[h]) query_requests[h]=0;
    $readmemh({fixture,"/expected.hex"},captured); $readmemh({fixture,"/constants.hex"},constants);
    $readmemh({fixture,"/bias.hex"},biases); $readmemh({row_dir,"/cfg.hex"},config_row);
    $readmemh({row_dir,"/trained32_gold.hex"},raw_gold); $readmemh({row_dir,"/codes.hex"},code_gold);
    $readmemh({row_dir,"/sizes.hex"},sizes);
    first=0; tokens=16; cancel=0; cfg_valid=0; done_ready=0; retire_valid=0;
    source_valid=0; source_last=0; source_done_valid=0; cache_write_rsp_valid=0; memory_rsp_valid=0;
    repeat(4) @(negedge clk); rst_n=1;
    for(first=0;first<281;first+=16) begin
      tokens=281-first<16 ? 281-first : 16; cfg_shift_biases='0;
      for(int i=0;i<tokens;i++) cfg_shift_biases[6*i+:6]=biases[first+i];
      start_writes=writes; @(negedge clk); cfg_valid=1;
      do @(posedge clk); while(!cfg_ready);
      @(negedge clk); cfg_valid=0; wait(producer_enabled===1'b1);
      for(packet=0;packet<40*tokens;packet++) begin
        @(negedge clk); source_head=6'((packet/(2*tokens))*2+packet%2);
        source_token=4'((packet%(2*tokens))/2); source_valid=1; source_last=packet==40*tokens-1;
        source_data=captured[int'(source_head)*281+first+int'(source_token)];
        do @(posedge clk); while(!source_ready);
      end
      @(negedge clk); source_valid=0; source_done_valid=1;
      do @(posedge clk); while(!source_done_ready);
      @(negedge clk); source_done_valid=0; wait(done_valid===1'b1);
      #1ps; check(!done_error && writes==acks && writes-start_writes==40*tokens,"actual store committed all packets");
      done_ready=1; @(posedge clk); @(negedge clk); done_ready=0; #1ps;
      check(committed_valid && committed_tokens===11'(first+tokens),"one contiguous generation");
      if(first==0) reject(GENERATION,1);
    end
    check(frame_complete && acks==11240,"full trained cache acknowledged");
    reject(GENERATION+1,280); reject(GENERATION,281);
    `ifdef TRI_ORACLE_COMMITTED_LIVE_SIZES
    build_live_sizes();
    `endif
    for(active_rank=low_rank;active_rank<high_rank;active_rank++) begin
      @(negedge clk); row_cycle_start=cycles;
      code_words=0; read_headers=0; read_beats=0; read_results=0; nonunit_sizes=0; size_reads=0; physical_commands=0;
      foreach(written[w]) written[w]=0;
      expected_queries=0; expected_pairs=0; expected_nonunit=0;
      for(int h=0;h<32;h++) begin
        query_requests[h]=0;
        expected_queries+=(selected_for(h)+31)/32; expected_pairs+=selected_for(h);
        if(multiple_rows) begin
          raw_gold[h]=frame_raw[active_rank*32+h];
          for(int lane=0;lane<64;lane++) code_gold[h*64+lane]=frame_codes[active_rank*32+h][8*lane+:8];
        end
        for(int k=0;k<281;k++) begin
          seen_keys[h][k]=0; seen_values[h][k]=0;
          if(k<=active_rank && (!config_row[0][h] || k<32 || k+32>active_rank) &&
             causal_sizes[active_rank*(active_rank+1)/2+k]>1) expected_nonunit++;
        end
      end
      if(multiple_rows) config_row[5][9:0]=frame_units[active_rank];
      row_query=16'(active_rank);
      `ifdef TRI_ORACLE_COMMITTED_LIVE_SIZES
      prepare_live_row();
      `else
      row_position=positions[row_query];
      `endif
      row_generation=GENERATION; @(negedge clk); row_valid=1; #1ps; check(!row_cfg_error,"healthy row");
      do @(posedge clk); while(!row_ready);
      @(negedge clk); row_valid=0; row_generation='x; row_query='x; row_position='x;
      wait(row_done_valid===1'b1); @(negedge clk);
      if(fault_mode!=0) begin
        check(stale_injected && row_done_error && row_fault && error_code===8'h10 && row_done_tag===TAG && row_done_query===16'd150
              && row_done_epoch===EPOCH && code_words==0 && !size_rsp_valid && !memory_rsp_valid,"stale size poisoned this row before output publication");
        row_done_ready=1; @(posedge clk); @(negedge clk); row_done_ready=0;
        check(row_fault && !row_ready,"failed active row requires coupled reset");
        $display("TRAINED_BAD_SIZE_PASS mode=%0d query=150 original_position=379 key=127 correct=4 injected=7 published_words=0",fault_mode);
        $finish;
      end
      check(!row_done_error && !row_fault && row_done_tag===TAG && row_done_epoch===EPOCH && row_done_query===16'(active_rank)
            && row_done_unit===$signed(config_row[5][9:0]),"actual trained row completion");
      check(!memory_rsp_valid && read_headers==read_results && read_beats==8*read_headers && size_reads==expected_pairs &&
            nonunit_sizes==expected_nonunit && code_words==256 && physical_commands>0 && stale_rejections==3,"cache, size, physical and code closure");
      check(read_headers==expected_queries+2*expected_pairs,"query reloads and matching key/value traversals");
      for(int h=0;h<32;h++) begin
        check(query_requests[h]==(selected_for(h)+31)/32,"exact 32-key query tile reloads");
        for(int k=0;k<281;k++) begin
          check(seen_keys[h][k]===(k<=active_rank && (!config_row[0][h] || k<32 || k+32>active_rank)) && seen_values[h][k]===seen_keys[h][k],"all expected keys and values per head");
        end
        check(written[int'(SCRATCH>>3)+1024+h] && memory[int'(SCRATCH>>3)+1024+h]==={55'd0,config_row[2][9*(h/8)+:9]},"value unit");
        for(int lane=0;lane<64;lane++) begin
          check(written[int'(SCRATCH>>3)+h*32+lane/2] && memory[int'(SCRATCH>>3)+h*32+lane/2][32*(lane%2)+:32]===raw_gold[h][32*lane+:32],"raw accumulator");
          check(written[int'(CODES>>3)+h*8+lane/8] && memory[int'(CODES>>3)+h*8+lane/8][8*(lane%8)+:8]===code_gold[64*h+lane],"calibrated byte");
          if(multiple_rows) begin
            for(int b=0;b<4;b++) $fwrite(trace_fd,"%c",memory[int'(SCRATCH>>3)+h*32+lane/2][32*(lane%2)+8*b+:8]);
            $fwrite(trace_fd,"%c",memory[int'(CODES>>3)+h*8+lane/8][8*(lane%8)+:8]);
          end
        end
      end
      if(multiple_rows) begin
        check($ftell(trace_fd)==(active_rank-low_rank+1)*10240,"complete actual per-lane raw/code records");
        $fflush(trace_fd);
        $display("CAUSAL_ROW rank=%0d position=%0d reads=%0d pairs=%0d nonunit=%0d commands=%0d cycles=%0d",active_rank,positions[active_rank],read_headers,size_reads,nonunit_sizes,physical_commands,cycles-row_cycle_start);
      end
      row_done_ready=1; @(posedge clk); @(negedge clk); row_done_ready=0;
      `ifdef TRI_ORACLE_COMMITTED_LIVE_SIZES
      release_live_row();
      `endif
    end
    retire_valid=1;
    do @(posedge clk); while(!retire_ready);
    @(negedge clk); retire_valid=0;
    check(!committed_valid && !row_busy && !busy,"one retired frame and drained row");
    if(multiple_rows) begin
      $fclose(trace_fd);
      $display("CAUSAL_ROWS_PASS first=%0d stop=%0d frame_writes=%0d rejected=%0d",low_rank,high_rank,acks,stale_rejections);
    end else $display("TRAINED_COMMITTED_ROW_PASS writes=%0d reads=%0d sizes=%0d nonunit=%0d raw=2048 codes=2048 rejected=%0d physical_commands=%0d cycles=%0d",
        acks,read_headers,size_reads,nonunit_sizes,stale_rejections,physical_commands,cycles);
    $finish;
  end
endmodule
`default_nettype wire
