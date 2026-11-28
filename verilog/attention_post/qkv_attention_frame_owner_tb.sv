`timescale 1ns/1ps
`default_nettype none
// This unit models only public lifecycle signals. The independent cache test
// covers actual write acknowledgments and readback for all 281 committed slots.
module tri_oracle_qkv_attention_frame_owner_tb;
  logic clk=0,rst_n=0,cancel,hard_fault,generation_started,cache_committed,cache_idle;
  logic projection_idle,projection_reads_drained,broker_started,broker_busy,broker_completed;
  logic retire_request,cache_retire_ready,generation_allowed,broker_allowed,retire_request_ready;
  logic cache_retire_valid,projection_owned,reset_required;
  logic [10:0] cfg_frame_tokens,committed_frame_tokens;
  tri_oracle_fabric_owner_types::request_t attention_request,projection_request,fabric_request;
  tri_oracle_fabric_owner_types::response_t fabric_response,attention_response,projection_response;
  tri_oracle_wac_softmax_types::request_t attention_softmax_request,fabric_softmax_request;
  tri_oracle_wac_softmax_types::response_t fabric_softmax_response,attention_softmax_response;
`ifdef TRI_ORACLE_FRAME_OWNER_BASELINE
  tri_oracle_qkv_attention_fabric dut (.*);
`else
  tri_oracle_qkv_attention_fabric #(.FRAME_APPEND(1'b1)) dut (.*);
`endif
  always #5 clk=~clk;
  task automatic check(input logic ok,input string why);
    if(ok!==1'b1) $fatal(1,"FRAME_OWNER_FAIL %s at %0t",why,$time);
  endtask
  task automatic tick;
    @(posedge clk);@(negedge clk);
  endtask
  task automatic reset_case;
    rst_n=0;cancel=0;hard_fault=0;generation_started=0;cache_committed=0;cache_idle=1;
    cfg_frame_tokens=1;committed_frame_tokens=0;projection_idle=1;projection_reads_drained=1;
    broker_started=0;broker_busy=0;broker_completed=0;retire_request=0;cache_retire_ready=0;
    attention_request='0;attention_request.rst_n=1;projection_request='0;projection_request.rst_n=1;
    fabric_response='0;attention_softmax_request='0;fabric_softmax_response='0;
    repeat(2) tick();rst_n=1;tick();
    check(projection_owned && generation_allowed && !broker_allowed && !reset_required,"reset in projection phase");
  endtask
  task automatic start_frame(input logic [10:0] requested);
    cfg_frame_tokens=requested;generation_started=1;#1;check(generation_allowed,"initial generation admission");
    tick();generation_started=0;cache_idle=0;
  endtask
  task automatic prefix(input logic [10:0] count);
    cache_committed=1;committed_frame_tokens=count;tick();
  endtask
`ifdef TRI_ORACLE_FRAME_OWNER_BASELINE
  initial begin
    reset_case();start_frame(281);prefix(16);
    $display("FRAME_OWNER_BASELINE requested=281 partial=16 projection_owned=%0d broker_allowed=%0d",projection_owned,broker_allowed);
    check(projection_owned && !broker_allowed,"partial 16-of-281 commit transferred fabric ownership");
    $fatal(1,"Unexpected legacy whole-frame fence");
  end
`else
  task automatic partial(input int count);
    prefix(11'(count));
    check(projection_owned && !broker_allowed && !reset_required && generation_allowed,
          "clean partial prefix admits next batch with projection still owning fabric");
  endtask
  task automatic accept_append;
    generation_started=1;#1;check(generation_allowed,"next actual batch admitted");
    tick();generation_started=0;cache_committed=0;committed_frame_tokens='x;
    tick();check(projection_owned && !generation_allowed && !broker_allowed && !reset_required,
                 "unpublished count ignored during active projection");
  endtask
  task automatic poison_check;
    repeat(4) begin #1;
      check(reset_required && projection_owned && !generation_allowed && !broker_allowed &&
            !cache_retire_valid,"persistent frame-count fault fences both admissions");tick();
    end
  endtask
  task automatic normal_retire;
    broker_started=1;#1;check(broker_allowed,"broker command admitted");tick();
    broker_started=0;broker_busy=1;tick();broker_busy=0;broker_completed=1;tick();broker_completed=0;
    retire_request=1;#1;check(retire_request_ready,"completed broker permits frame retirement");tick();retire_request=0;
    repeat(3) begin #1;
      check(cache_retire_valid && !projection_owned && !generation_allowed,"retirement held until acknowledged");tick();
    end
    cache_retire_ready=1;tick();cache_retire_ready=0;cache_committed=0;cache_idle=1;tick();
    check(projection_owned && generation_allowed && !reset_required,"healthy generation retired");
  endtask
  task automatic happy;
    reset_case();start_frame(281);cfg_frame_tokens=1; // must keep original requested count
    for(int n=16;n<=272;n+=16) begin
      if(n==16) begin
        projection_idle=0;prefix(16);check(!generation_allowed && projection_owned,"partial engine still busy");
        projection_idle=1;projection_reads_drained=0;tick();check(!generation_allowed,"partial reads outstanding");
        projection_reads_drained=1;projection_request.cmd_valid=1;tick();check(!generation_allowed,"partial fabric command outstanding");
        projection_request.cmd_valid=0;fabric_softmax_response.out_valid=1;tick();check(!generation_allowed,"partial physical softmax return");
        fabric_softmax_response='0;
      end
      partial(n);cfg_frame_tokens=(n==256)?11'd1024:11'd1;accept_append();
    end
    projection_idle=0;projection_reads_drained=0;projection_request.cmd_valid=1;
    fabric_response.out_valid=5'b00100;fabric_softmax_response.out_valid=1;broker_busy=1;
    prefix(281);check(projection_owned && !broker_allowed && !generation_allowed,"completed count with all drains pending");
    projection_idle=1;tick();check(projection_owned,"engine drain alone insufficient");
    projection_reads_drained=1;tick();check(projection_owned,"memory drain alone insufficient");
    projection_request.cmd_valid=0;tick();check(projection_owned,"command with outstanding return");
    fabric_response.out_valid='0;tick();check(projection_owned,"physical softmax/broker pending");
    broker_busy=0;tick();check(projection_owned && !broker_allowed,"pending physical softmax retains projection");
    fabric_softmax_response='0;tick();
    check(!projection_owned && broker_allowed && !generation_allowed && !reset_required,"exact 281 and all drains hand off");
    normal_retire();start_frame(1);prefix(1);
    check(!projection_owned && broker_allowed && !reset_required,"different next generation captures new requested size");
    normal_retire();
    $display("FRAME_OWNER_COMPLETE batches=18 full_frame=281 next_frame=1 partial_handoffs=0");
  endtask
  task automatic invalid_requested(input logic [10:0] bad);
    reset_case();start_frame(bad);cfg_frame_tokens=1;poison_check();
  endtask
  task automatic invalid_prefix(input logic [10:0] bad);
    reset_case();start_frame(281);prefix(bad);cache_committed=0;committed_frame_tokens=0;poison_check();
  endtask
  task automatic cancel_partial;
    reset_case();start_frame(281);partial(16);
    projection_reads_drained=0;cancel=1;tick();cancel=0;tick();
    check(projection_owned && !broker_allowed && !cache_retire_valid && !generation_allowed,"partial cancel drains outstanding reads");
    projection_reads_drained=1;tick();
    repeat(3) begin #1;
      check(cache_retire_valid && projection_owned && !generation_allowed && !broker_allowed,
            "cancelled partial prefix retained until retirement ACK");tick();
    end
    cache_retire_ready=1;tick();cache_committed=0;cache_retire_ready=0;cache_idle=1;tick();
    check(generation_allowed && projection_owned && !reset_required,"cleanly cancelled partial frame may restart");
    start_frame(1024);prefix(1023);
    check(projection_owned && !broker_allowed && generation_allowed,"1023 slots remains partial for 1024");
    accept_append();prefix(1024);check(!projection_owned && broker_allowed && !reset_required,"maximum 1024 slots accepted");
    $display("FRAME_OWNER_CANCEL partial=16 drained=1 maximum_frame=1024");
  endtask
  initial begin
    happy();invalid_requested(0);invalid_requested(1025);invalid_requested(11'bx);invalid_requested(11'bz);
    invalid_prefix(0);invalid_prefix(282);invalid_prefix(11'bx);invalid_prefix(11'bz);cancel_partial();
    $display("TRI_ORACLE_QKV_FRAME_OWNER_PASS invalid_requests=4 invalid_prefixes=4");$finish;
  end
`endif
  initial begin repeat(1200) @(posedge clk);$fatal(1,"FRAME_OWNER_TIMEOUT");end
endmodule
`default_nettype wire
