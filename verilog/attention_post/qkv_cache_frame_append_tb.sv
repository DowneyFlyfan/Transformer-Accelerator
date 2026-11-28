`timescale 1ns/1ps
`default_nettype none
module tri_oracle_qkv_cache_frame_append_tb;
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
`ifdef TRI_ORACLE_LEGACY_APPEND_BASELINE
  logic [4:0] committed_tokens;
`else
  logic [10:0] committed_tokens;
`endif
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
`ifdef TRI_ORACLE_LEGACY_APPEND_BASELINE
  tri_oracle_committed_qkv_cache_v1 dut (.*);
`else
  tri_oracle_committed_qkv_cache_v1 #(.FRAME_APPEND(1'b1)) dut (.*);
`endif
  logic [511:0] storage [0:40959];
  bit [40959:0] written;
  int successful_acks,write_offers,error_acks,read_requests,read_beats,launches,job_completions;
  task automatic check(input logic ok,input string detail);
    if(ok!==1'b1) $fatal(1,"FRAME_APPEND_FAIL %s at %0t",detail,$time);
  endtask
  task automatic tick;
    @(posedge clk); @(negedge clk);
  endtask
  function automatic logic [511:0] vector_for(input int head,slot,input logic [31:0] generation);
    logic [511:0] v;
    for(int lane=0;lane<64;lane++)
      v[lane*8+:8]=8'((head*43+slot*19+lane*17+int'(generation)*7) ^ ((slot>>8)*(lane+31)) ^ (head+lane*3));
    return v;
  endfunction
  function automatic logic [63:0] address(input int head,slot);
    return CACHE+64'(head)*65536+64'(slot)*64;
  endfunction
  task automatic defaults;
    cfg_tag=32'hc44a;cfg_generation=32'h45;cfg_layer=19;cfg_epoch=16'h9081;
    cfg_activation_base=64'h10000000;cfg_activation_bytes=32768;
    cfg_weight_base=WEIGHTS;cfg_weight_bytes=5242880;cfg_cache_base=CACHE;cfg_cache_bytes=2621440;
    cfg_shifts={40{6'h19}};cfg_shift_biases=96'h1234;
    for(int h=0;h<40;h++) cfg_head_units[9*h+:9]=9'(h*13-255);
  endtask
  task automatic reset_case;
    rst_n=0;cancel=0;cfg_valid=0;cfg_tokens=1;cfg_slot=0;defaults();
    producer_cfg_ready=0;source_valid=0;source_last=0;source_tag=0;source_head=0;
    source_token=0;source_data=0;source_done_valid=0;source_done_error=0;source_done_tag=0;
    cache_write_ready=0;cache_write_rsp_valid=0;cache_write_rsp_error=0;done_ready=0;
    retire_valid=0;read_valid=0;read_tag=0;read_generation=0;read_layer=0;read_epoch=0;
    read_head=0;read_slot=0;read_result_ready=0;memory_read_ready=0;
    memory_rsp_valid=0;memory_rsp_last=0;memory_rsp_error=0;memory_rsp_data=0;
    written='0;successful_acks=0;error_acks=0;write_offers=0;read_requests=0;read_beats=0;launches=0;job_completions=0;
    repeat(2) tick();rst_n=1;tick();check(cfg_ready && !committed_valid && !fault,"reset idle");
  endtask
  task automatic accept_cfg(input int slot,count,input bit with_read);
    cfg_slot=10'(slot);cfg_tokens=5'(count);cfg_valid=1;read_valid=with_read;#1;
    check(cfg_ready,"contiguous configuration not accepted after verified first commit");
    if(with_read) check(!read_ready,"append offer has priority over read");
    tick();cfg_valid=0;read_valid=0;#1;
    check(!committed_valid && !read_ready,"accepted job hides prior prefix");
  endtask
  task automatic launch;
    repeat(2) begin
      #1;check(producer_cfg_valid && {producer_cfg_tag,producer_cfg_tokens,producer_cfg_activation_base,
            producer_cfg_weight_base,producer_cfg_shifts,producer_cfg_shift_biases}===
           {cfg_tag,cfg_tokens,cfg_activation_base,cfg_weight_base,cfg_shifts,cfg_shift_biases},
            "producer config stable under backpressure");tick();
    end
    producer_cfg_ready=1;#1;check(producer_cfg_valid,"actual producer launch");tick();producer_cfg_ready=0;
    #1;check(producer_enabled,"writer and producer configured");launches++;
  endtask
  // The memory is written exclusively by a successful ACK of the sampled
  // physical transaction. The independent vector function is comparison only on reads.
  task automatic packet(input int head,token,input bit last,input int final_fault);
    int slot,index;
    logic [511:0] accepted;
    logic [63:0] accepted_address;
    slot=int'(cfg_slot)+token;
    source_valid=1;source_tag=cfg_tag;source_head=6'(head);source_token=4'(token);
    source_data=vector_for(head,slot,cfg_generation);source_last=last;#1;
    check(source_ready && !done_valid,"source packet accepted");tick();
    source_valid=0;source_last=0;
    #1;check(cache_write_valid && cache_write_address===address(head,slot) && cache_write_length===5'd8 &&
             cache_write_data===vector_for(head,slot,cfg_generation),"real store address/data/length");
    accepted=cache_write_data;accepted_address=cache_write_address;
    if(last) begin
      tick();#1;check(cache_write_valid && {cache_write_address,cache_write_data,cache_write_length}===
             {accepted_address,accepted,5'd8},"stalled physical write stable");
    end
    cache_write_ready=1;#1;check(cache_write_valid,"physical header accepted");tick();cache_write_ready=0;write_offers++;
    if(last) repeat(3) begin
      #1;check(cache_write_rsp_ready && !done_valid && !committed_valid && !read_ready,"last ACK withheld");tick();
    end
    if(last && final_fault==3) begin cancel=1;tick();cancel=0;end
    cache_write_rsp_error=last && final_fault==1;cache_write_rsp_valid=1;#1;
    check(cache_write_rsp_ready,"own real write ACK");
    index=int'((accepted_address-CACHE)>>6);
    check(index==head*1024+slot && !written[index],"one write per frame coordinate");
    if(!cache_write_rsp_error) begin storage[index]=accepted;written[index]=1;successful_acks++;end
    else error_acks++;
    tick();cache_write_rsp_valid=0;cache_write_rsp_error=0;
  endtask
  task automatic finish_batch(input int final_fault);
    repeat(3) begin #1;
      check(source_done_ready && !done_valid && !committed_valid && !read_ready,"producer terminal delayed");tick();
    end
    source_done_valid=1;source_done_error=(final_fault==2);source_done_tag=cfg_tag;
    #1;check(source_done_ready,"producer terminal accepted");tick();source_done_valid=0;source_done_error=0;
    for(int i=0;i<8 && done_valid!==1'b1;i++) tick();
    repeat(3) begin #1;
      check(done_valid && done_error===(final_fault!=0) && done_tag===cfg_tag && done_generation===cfg_generation &&
          !committed_valid && !read_ready && !cfg_ready && !retire_ready,"stable held job completion");tick();
    end
    done_ready=1;tick();done_ready=0;job_completions++;
  endtask
  task automatic batch(input int slot,count,input bit with_read,input int final_fault);
    accept_cfg(slot,count,with_read);launch();
    for(int pair=0;pair<20;pair++) for(int t=0;t<count;t++) for(int half=0;half<2;half++)
      packet(pair*2+half,t,pair==19 && t==count-1 && half==1,final_fault);
    finish_batch(final_fault);
  endtask
`ifdef TRI_ORACLE_LEGACY_APPEND_BASELINE
  initial begin
    reset_case();batch(0,1,0,0);#1;
    check(committed_valid && committed_tokens==1 && successful_acks==40,"real baseline prefix committed");
    $display("FRAME_APPEND_BASELINE first_slots=1 real_store_acks=%0d",successful_acks);
    accept_cfg(1,1,1);
    $fatal(1,"unexpected legacy append admission");
  end
`endif
`ifndef TRI_ORACLE_LEGACY_APPEND_BASELINE
  task automatic read_back(input int head,slot,input bit test_stalls);
    logic [63:0] physical_address;
    logic [511:0] returned;
    logic [31:0] txn;
    int index;
    txn=32'h72000000+32'(head*1024+slot);
    read_valid=1;read_tag=txn;read_generation=cfg_generation;read_layer=cfg_layer;read_epoch=cfg_epoch;
    read_head=6'(head);read_slot=10'(slot);#1;check(read_ready,"read valid frame member");
    tick();read_valid=0;read_requests++;
    if(test_stalls) begin
      cfg_valid=1;
      repeat(3) begin #1;
        check(!cfg_ready && !retire_ready && !read_ready && memory_read_valid &&
              memory_read_address===address(head,slot) && memory_read_length===5'd8,
              "in-flight read header excludes append");tick();
      end
    end
    memory_read_ready=1;#1;check(memory_read_valid && memory_read_length===5'd8,"physical read accepted");
    physical_address=memory_read_address;
    check(physical_address===address(head,slot),"physical read head/slot address");
    index=int'((physical_address-CACHE)>>6);check(written[index],"read only acknowledged memory");
    returned=storage[index];
    tick();memory_read_ready=0;
    for(int b=0;b<8;b++) begin
      if(test_stalls && b==3) begin #1;check(!cfg_ready && !retire_ready,"outstanding response excludes append");tick();end
      memory_rsp_data=returned[64*b+:64];memory_rsp_valid=1;memory_rsp_last=b==7;
      #1;check(memory_rsp_ready,"actual return accepted");tick();read_beats++;
      memory_rsp_valid=0;memory_rsp_last=0;
    end
    repeat(test_stalls?4:1) begin #1;
      check(read_result_valid && !read_result_error && read_result_tag===txn && read_result_generation===cfg_generation &&
            read_result_layer===cfg_layer && read_result_epoch===cfg_epoch && read_result_head===6'(head) &&
            read_result_slot===10'(slot) && read_result_unit===cfg_head_units[head*9+:9] &&
            read_result_data===vector_for(head,slot,cfg_generation),"complete readback data, unit and identity");
      check(!cfg_ready && !retire_ready && !read_ready,"held logical result excludes append and retire");
      if(test_stalls) tick();
    end
    cfg_valid=0;read_result_ready=1;tick();read_result_ready=0;
  endtask
  task automatic poisoned;
    read_valid=1;read_tag=1;read_generation=cfg_generation;read_layer=cfg_layer;read_epoch=cfg_epoch;
    read_head=0;read_slot=0;cfg_valid=1;retire_valid=1;
    repeat(3) begin #1;
      check(fault && reset_required && !committed_valid && !cfg_ready && !read_ready &&
            !retire_ready && !memory_read_valid && !producer_cfg_valid && !cache_write_valid,
            "sticky poison prevents stale prefix, new admission and memory access");tick();
    end
    read_valid=0;cfg_valid=0;retire_valid=0;
  endtask
  task automatic rejected_cfg(input int slot,count);
    int old_launches,old_offers,old_acks;
    old_launches=launches;old_offers=write_offers;old_acks=successful_acks;
    cfg_valid=1;cfg_slot=10'(slot);cfg_tokens=5'(count);#1;
    check(cfg_ready,"invalid config accepted for error reporting");
    tick();cfg_valid=0;
    repeat(3) begin #1;
      check(done_valid && done_error && done_tag===cfg_tag && done_generation===cfg_generation &&
            !producer_cfg_valid && !committed_valid && !read_ready && !cache_write_valid,
            "invalid config reports held error without a producer or writer");tick();
    end
    done_ready=1;tick();done_ready=0;
    poisoned();
    check(old_launches==launches && old_offers==write_offers && old_acks==successful_acks,"no invalid writes issued");
  endtask
  task automatic retire_frame;
    retire_valid=1;cfg_valid=1;read_valid=1;#1;
    check(retire_ready && !cfg_ready && !read_ready,"retire wins over append and read");
    tick();retire_valid=0;cfg_valid=0;read_valid=0;#1;
    check(!committed_valid && !read_ready && cfg_ready && !fault,"clean retirement");
  endtask
  task automatic happy;
    int prefix,before_reads,count;
    reset_case();prefix=0;
    for(int b=0;b<18;b++) begin
      count=(b==17)?9:16;
      cfg_activation_base=64'h10000000+64'(65536*b);
      cfg_activation_bytes=64'(count*2048+8*b);
      cfg_shift_biases=96'hABED_3579_0357_1029+96'(b*661);
      batch(prefix,count,b>0,0);prefix+=count;#1;
      check(committed_valid && committed_first_slot==0 && committed_tokens===11'(prefix) &&
            !fault && successful_acks==40*prefix && write_offers==successful_acks &&
            launches==b+1 && job_completions==b+1,"each batch publishes entire acknowledged prefix");
      if(b==0 || b==16) begin
        read_back(0,0,1);read_back(39,prefix-1,0);
      end
    end
    before_reads=read_requests;
    for(int h=0;h<40;h++) for(int s=0;s<281;s++) read_back(h,s,0);
    check(prefix==281 && successful_acks==11240 && read_requests-before_reads==11240 &&
           read_beats==8*read_requests && error_acks==0,"all 11240 acknowledged and read back");
    $display("FRAME_APPEND_FULL batches=%0d slots=%0d heads=40 real_acks=%0d checked_frame_vectors=%0d extra_prefix_reads=%0d total_response_beats=%0d",
       job_completions,prefix,successful_acks,read_requests-before_reads,before_reads,read_beats);
    retire_frame();
    cfg_generation++;batch(731,1,0,0);#1;
    check(committed_valid && committed_first_slot==731 && committed_tokens==1,"retire then new generation and nonzero slot");
    read_back(13,731,1);retire_frame();
    rejected_cfg(0,1);
    $display("FRAME_APPEND_RETIRE new_generation=1 retired_generation_reuse_rejected=1");
  endtask
  task automatic bad_metadata(input int kind);
    int slot,count;
    reset_case();batch(9,1,0,0);slot=10;count=1;
    case(kind)
      0:slot=11;                             // gap
      1:slot=9;                              // overlap
      2:cfg_tag++;
      3:cfg_generation++;
      4:cfg_layer++;
      5:cfg_epoch++;
      6:cfg_weight_base+=64'd8;
      7:cfg_weight_bytes+=64'd8;
      8:cfg_cache_base+=64'd64;
      9:cfg_cache_bytes+=64'd64;
      10:cfg_head_units[39*9+8]=~cfg_head_units[39*9+8];
      11:cfg_shifts[239]=~cfg_shifts[239];
      12:cfg_activation_bytes=64'd2047;
      13:cfg_activation_base=WEIGHTS;
      14:count=0;
      15:count=17;
      default:$fatal(1,"unknown rejection case");
    endcase
    rejected_cfg(slot,count);
    $display("FRAME_APPEND_REJECT case=%0d prior_acks=%0d",kind,successful_acks);
  endtask
  task automatic faulted_append(input int which);
    reset_case();batch(0,1,0,0);batch(1,1,1,which);
    poisoned();
    check(successful_acks==(which==1?79:80) && error_acks==(which==1?1:0) && write_offers==80,
          "known pending physical writes drained");
    $display("FRAME_APPEND_RUNTIME_FAULT case=%0d good_acks=%0d failed_acks=%0d",which,successful_acks,error_acks);
  endtask
  initial begin
    happy();
    for(int i=0;i<16;i++) bad_metadata(i);
    for(int i=1;i<=3;i++) faulted_append(i);
    reset_case();batch(1022,1,0,0);rejected_cfg(1023,2);
    $display("FRAME_APPEND_RANGE beyond_slot_1023_rejected=1");
    $display("TRI_ORACLE_QKV_FRAME_APPEND_PASS");$finish;
  end
`endif
  initial begin #20000000;$fatal(1,"FRAME_APPEND_TIMEOUT");end
endmodule
`default_nettype wire
