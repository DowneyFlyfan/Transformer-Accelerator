`timescale 1ns/1ps
`default_nettype none
// Focused public-port checks; the separate real-tensor caller checks arithmetic.
module tri_oracle_qkv_attention_fabric_tb;
    logic clk=0, rst_n=0, cancel=0, hard_fault=0;
    logic generation_started=0,cache_committed=0,cache_idle=1;
    logic projection_idle=1,projection_reads_drained=1;
    logic broker_started=0,broker_busy=0,broker_completed=0;
    logic retire_request=0,cache_retire_ready=0;
    logic generation_allowed,broker_allowed,retire_request_ready,cache_retire_valid;
    logic projection_owned,reset_required;
    logic [10:0] cfg_frame_tokens=0,committed_frame_tokens=0;
    tri_oracle_fabric_owner_types::request_t attention_request,projection_request,fabric_request;
    tri_oracle_fabric_owner_types::response_t fabric_response,attention_response,projection_response;
    tri_oracle_wac_softmax_types::request_t attention_softmax_request,fabric_softmax_request;
    tri_oracle_wac_softmax_types::response_t fabric_softmax_response,attention_softmax_response;
`ifdef TRI_ORACLE_INLINE_ROUTING_BASELINE
    // Exact old caller composition, retained only to demonstrate the missing
    // invalid-owner fence before the production extraction is implemented.
    wire fabric_quiet=!fabric_request.cmd_valid && !fabric_request.load_valid && fabric_response.out_valid=='0;
    tri_oracle_qkv_attention_owner controller(.*);
    tri_oracle_fabric_owner_mux mux(.*);
    assign fabric_softmax_request=projection_owned ? '0:attention_softmax_request;
    assign attention_softmax_response=projection_owned ? '0:fabric_softmax_response;
`else
    tri_oracle_qkv_attention_fabric dut(.*);
`endif
    always #5 clk=~clk;
    task automatic check(input logic ok,input string message);
        if(ok!==1'b1)$fatal(1,"QKV_ATTENTION_FABRIC_FAIL %s",message);
    endtask
    task automatic tick;
        @(posedge clk);#1ps;
    endtask
    task automatic reset_all;
        @(negedge clk);rst_n=0;cancel=0;hard_fault=0;
        generation_started=0;cache_committed=0;cache_idle=1;
        projection_idle=1;projection_reads_drained=1;
        broker_started=0;broker_busy=0;broker_completed=0;
        retire_request=0;cache_retire_ready=0;
        attention_request='0;projection_request='0;fabric_response='0;
        attention_request.rst_n=1;projection_request.rst_n=1;
        attention_request.load_core=2;projection_request.load_core=1;
        attention_request.cmd_activation=10'h123;projection_request.cmd_activation=10'h234;
        fabric_response.cmd_ready=1;fabric_response.out_data=5120'h123456;
        attention_softmax_request='0;fabric_softmax_response='0;
        tick();@(negedge clk);rst_n=1;tick();
        check(generation_allowed && projection_owned && !reset_required,"reset admission");
    endtask
    task automatic attend;
        @(negedge clk);generation_started=1;tick();
        @(negedge clk);generation_started=0;cache_idle=0;cache_committed=1;tick();
        check(!projection_owned && broker_allowed,"committed quiet handoff");
    endtask
    task automatic finish_row;
        @(negedge clk);broker_started=1;tick();
        @(negedge clk);broker_started=0;broker_busy=1;tick();
        @(negedge clk);broker_busy=0;broker_completed=1;tick();
        @(negedge clk);broker_completed=0;#1ps;
        check(retire_request_ready,"accepted terminal did not permit retirement");
    endtask
    initial begin
        reset_all();attend();
        @(negedge clk);attention_softmax_request.owner=31;attention_softmax_request.cfg_valid=1;#1ps;
        check(!fabric_softmax_request.cfg_valid && !attention_softmax_response.cfg_ready,
              "invalid softmax owner reached physical request");
        tick();check(reset_required && !broker_allowed && !projection_owned,"invalid owner did not poison retained owner");

        reset_all();
        attention_softmax_request.cfg_valid=1;attention_softmax_request.owner=31;
        fabric_softmax_response.cfg_ready=1;#1ps;
        check(fabric_softmax_request==='0 && attention_softmax_response==='0,"inactive attention softmax handshake");
        // A stale physical probability blocks projection->attention transfer.
        @(negedge clk);generation_started=1;tick();
        @(negedge clk);generation_started=0;cache_idle=0;cache_committed=1;
        fabric_softmax_response.out_valid=1;tick();
        check(projection_owned && !reset_required,"undrained physical softmax switched owner");
        @(negedge clk);fabric_softmax_response='0;attention_softmax_request='0;tick();
        check(!projection_owned && broker_allowed,"softmax drain did not rearm");
        for(int owner=0;owner<20;owner++)begin
            @(negedge clk);attention_softmax_request.owner=5'(owner);
            attention_softmax_request.cfg_valid=1;attention_softmax_request.cfg_length=11'd17;
            fabric_softmax_response.cfg_ready=1;fabric_softmax_response.cfg_error=owner[0];#1ps;
            check(fabric_softmax_request===attention_softmax_request && attention_softmax_response===fabric_softmax_response,
                  "legal softmax route changed payload or handshake");
            tick();check(!reset_required,"legal physical softmax owner rejected");
        end
        @(negedge clk);attention_softmax_request='0;fabric_softmax_response='0;
        finish_row();@(negedge clk);retire_request=1;tick();
        @(negedge clk);retire_request=0;fabric_softmax_response.out_valid=1;
        fabric_softmax_response.probability=16'h8123;cache_retire_ready=1;tick();
        @(negedge clk);cache_retire_ready=0;cache_committed=0;cache_idle=1;#1ps;
        check(!projection_owned && !cache_retire_valid && !generation_allowed,
              "accepted retirement cut a late physical probability");
        repeat(3)begin tick();check(attention_softmax_response.out_valid && !projection_owned,"held probability routing");end
        @(negedge clk);fabric_softmax_response='0;tick();
        check(projection_owned && generation_allowed,"late probability failed to drain");

        reset_all();attend();
        @(negedge clk);attention_request.cmd_valid=1;fabric_response.cmd_ready=0;
        attention_softmax_request.owner=3;attention_softmax_request.in_valid=1;
        attention_softmax_request.score=-16'sd42;fabric_softmax_response.in_ready=0;
        hard_fault=1;tick();@(negedge clk);hard_fault=0;#1ps;
        check(reset_required && !projection_owned && !broker_allowed,"fault owner/admission");
        check(fabric_request===attention_request && fabric_softmax_request===attention_softmax_request,
              "fault withdrew incumbent stalled transport");
        fabric_response.cmd_ready=1;fabric_softmax_response.in_ready=1;#1ps;
        check(attention_response.cmd_ready && !projection_response.cmd_ready && attention_softmax_response.in_ready,
              "fault hid owned transport acknowledgment");
        tick();check(!projection_owned,"fault silently reassigned fabric");

        for(int unknown_case=0;unknown_case<2;unknown_case++)begin
            reset_all();attend();@(negedge clk);
            attention_softmax_request.owner=unknown_case==0 ? 5'bxxxxx:5'bzzzzz;
            attention_softmax_request.in_valid=1;#1ps;
            check(fabric_softmax_request==='0 && attention_softmax_response==='0,"unknown owner escaped quarantine");
            tick();check(reset_required && !projection_owned,"unknown owner did not retain poison");
        end
        reset_all();attend();@(negedge clk);attention_softmax_request.owner=2;
        attention_softmax_request.cfg_valid=1'bx;#1ps;
        check(fabric_softmax_request==='0 && attention_softmax_response==='0,"unknown valid escaped quarantine");
        tick();check(reset_required,"unknown request did not poison");
        $display("QKV_ATTENTION_FABRIC_PASS legal_owners=20 invalid_owner=1 unknown_owner=2 unknown_valid=1 softmax_drain=1 retained_fault_transport=1");
        $finish;
    end
    initial begin repeat(200)@(posedge clk);$fatal(1,"QKV_ATTENTION_FABRIC_TIMEOUT");end
endmodule
`default_nettype wire
