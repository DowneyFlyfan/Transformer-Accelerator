`timescale 1ns/1ps
`default_nettype none
module tri_oracle_qkv_attention_owner_tb;
    logic clk=0,rst_n=0,cancel=0,hard_fault=0,generation_started=0,cache_committed=0,cache_idle=1;
    logic projection_idle=1,projection_reads_drained=1,fabric_quiet,broker_started=0,broker_busy=0,broker_completed=0;
    logic retire_request=0,cache_retire_ready=0,generation_allowed,broker_allowed,retire_request_ready;
    logic cache_retire_valid,projection_owned,reset_required;
    logic [10:0] cfg_frame_tokens=0,committed_frame_tokens=0;
    logic result_pending=0,command_pending=0;
    tri_oracle_fabric_owner_types::request_t projection_request,attention_request,fabric_request;
    tri_oracle_fabric_owner_types::response_t fabric_response,projection_response,attention_response;
    tri_oracle_qkv_attention_owner dut (.*);
    tri_oracle_fabric_owner_mux mux (.*);
    always #5 clk=~clk;
    always_comb begin
        projection_request='0; attention_request='0; fabric_response='0;
        projection_request.rst_n=rst_n; attention_request.rst_n=rst_n;
        projection_request.load_core=5'd1; attention_request.load_core=5'd2;
        projection_request.cmd_valid=command_pending && projection_owned;
        attention_request.cmd_valid=command_pending && !projection_owned;
        fabric_response.out_valid={4'd0,result_pending};
        fabric_response.cmd_ready=1; fabric_response.load_error=0;
        fabric_quiet=!fabric_request.cmd_valid && !fabric_request.load_valid && !result_pending;
    end

    task automatic check(input logic ok,input string message);
        if(ok!==1'b1) $fatal(1,"QKV_ATTENTION_OWNER_FAIL %s",message);
    endtask
    task automatic tick;
        @(posedge clk); #1ps;
        if(rst_n) begin
            check(fabric_request.load_core===(projection_owned ? 5'd1:5'd2),"mux selected wrong physical producer");
            check(projection_response.cmd_ready===projection_owned && attention_response.cmd_ready===!projection_owned,
                  "inactive producer saw physical ready");
            check(!(generation_allowed && broker_allowed),"simultaneously admitted unrelated owners");
            if(reset_required) check(!generation_allowed && !broker_allowed && !retire_request_ready,"poison allowed new work");
        end
    endtask
    task automatic reset_all;
        rst_n=0;cancel=0;hard_fault=0;generation_started=0;cache_committed=0;cache_idle=1;
        projection_idle=1;projection_reads_drained=1;result_pending=0;command_pending=0;
        broker_started=0;broker_busy=0;broker_completed=0;retire_request=0;cache_retire_ready=0;
        tick();rst_n=1;tick();
        check(generation_allowed && projection_owned && !reset_required && !cache_retire_valid,"coupled reset");
    endtask
    task automatic start_generation;
        #1ps;check(generation_allowed && projection_owned,"generation not admitted");
        generation_started=1;tick(); generation_started=0; cache_idle=0;
        #1ps;check(!generation_allowed && !broker_allowed,"overlapping generation");
    endtask
    task automatic publish;
        cache_committed=1;tick();
        check(!projection_owned && broker_allowed && !retire_request_ready,"unacknowledged row or wrong owner");
    endtask
    task automatic start_broker;
        #1ps;check(broker_allowed,"broker not allowed");
        broker_started=1;tick();broker_started=0;broker_busy=1;
        #1ps;check(!broker_allowed && !retire_request_ready,"duplicate row admitted");
    endtask
    task automatic finish_broker;
        broker_completed=1;tick();broker_completed=0;broker_busy=0;#1ps;
    endtask
    task automatic retire_cache;
        cache_retire_ready=1;tick();cache_retire_ready=0;cache_committed=0;cache_idle=1;#1ps;
        check(!cache_retire_valid && projection_owned && generation_allowed,"acknowledged generation failed to release");
    endtask

    initial begin
        reset_all();
        // Independently stall the commit, engine, memory response and fabric.
        start_generation();repeat(2) tick();check(projection_owned,"unguarded precommit");
        projection_idle=0;cache_committed=1;tick();check(projection_owned,"pending engine switched");
        projection_idle=1;projection_reads_drained=0;tick();check(projection_owned,"pending read switched");
        projection_reads_drained=1;command_pending=1;tick();check(projection_owned,"pending fabric command switched");
        command_pending=0;result_pending=1;tick();check(projection_owned,"pending fabric result switched");
        result_pending=0;broker_busy=1;tick();check(projection_owned,"busy broker switched");
        broker_busy=0;publish();
        start_broker();retire_request=1;broker_busy=0;
        repeat(3) tick();check(!cache_retire_valid && !broker_allowed,"stalled terminal retired cache");
        retire_request=0;finish_broker();start_broker();finish_broker();
        check(retire_request_ready && broker_allowed,"reusable generation after second row");
        retire_request=1;#1ps;check(!broker_allowed && retire_request_ready,"retirement arbitration");
        tick();retire_request=0;
        repeat(3) begin tick();check(cache_retire_valid && !projection_owned,"stalled retirement offer changed");end
        // An accepted retirement is consumed once; a late result keeps ownership.
        result_pending=1;cache_retire_ready=1;tick();cache_retire_ready=0;cache_committed=0;cache_idle=1;
        check(!cache_retire_valid && !projection_owned,"retirement with pending fabric return");
        result_pending=0;tick();check(projection_owned && generation_allowed,"return drain");
        start_generation();publish();start_broker();finish_broker();retire_request=1;tick();retire_request=0;retire_cache();

        // Cancellation before commit may recover once the cache reports idle.
        start_generation();cancel=1;projection_reads_drained=0;tick();cancel=0;cache_idle=1;
        tick();check(!generation_allowed && projection_owned,"cancelled projection had outstanding read");
        projection_reads_drained=1;tick();check(generation_allowed,"clean precommit abort");
        // A previously acknowledged commit must be retired even before transfer.
        start_generation();projection_idle=0;cache_committed=1;cancel=1;tick();cancel=0;projection_idle=1;
        tick();check(cache_retire_valid && projection_owned && !broker_allowed,"abort lost published generation");
        retire_cache();

        // After transfer, cancellation blocks fresh commands but keeps the live
        // owner connected through accepted broker terminal, drain and retirement.
        start_generation();publish();start_broker();cancel=1;tick();cancel=0;broker_busy=0;
        repeat(2) tick();check(!cache_retire_valid && !projection_owned && !broker_allowed,"cancel lost active broker");
        result_pending=1;finish_broker();tick();check(!cache_retire_valid,"cancel ignored late result");
        result_pending=0;tick();check(cache_retire_valid && !projection_owned,"auto-retire missing after cancelled row");retire_cache();
        start_generation();publish();cancel=1;tick();cancel=0;
        check(cache_retire_valid && !projection_owned,"cancel before first broker row");retire_cache();

        start_generation();projection_idle=0;hard_fault=1;tick();hard_fault=0;cache_idle=1;projection_idle=1;
        repeat(3) tick();check(reset_required && projection_owned && !generation_allowed,"projection fault escaped");
        reset_all();start_generation();publish();start_broker();result_pending=1;hard_fault=1;
        tick();hard_fault=0;broker_busy=0;result_pending=0;broker_completed=1;
        repeat(3) tick();check(reset_required && !projection_owned && !cache_retire_valid,"active broker fault switched owner");
        reset_all();start_generation();publish();start_broker();finish_broker();retire_request=1;tick();retire_request=0;
        hard_fault=1;tick();hard_fault=0;check(reset_required && cache_retire_valid,"fault withdrew stalled retirement");
        cache_retire_ready=1;tick();check(!cache_retire_valid && !projection_owned,"fault/retirement changed owner");
        reset_all();start_generation();publish();cache_committed=0;tick();
        check(reset_required && !projection_owned,"silently lost committed generation");
        $display("QKV_ATTENTION_OWNER_PASS repeated_generations=1 multiple_rows=1 stalled_drain=1 cancel_both_phases=1 fault_requires_reset=1");
        $finish;
    end
    initial begin repeat(150) @(posedge clk);$fatal(1,"QKV_ATTENTION_OWNER_TIMEOUT");end
endmodule
`default_nettype wire
