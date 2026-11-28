`timescale 1ns/1ps
`default_nettype none
// One physical fabric, shared by a committed QKV generation and its attention
// rows. The existing controller owns admission/retirement; this module owns
// typed wiring and includes the physical softmax return in the drain barrier.
// A fault fences new generation/row admission without withdrawing the selected
// producer's legal low-level transport; that producer remains responsible for
// its own fault/drain protocol.
module tri_oracle_qkv_attention_fabric #(parameter bit FRAME_APPEND=0) (
    input wire logic clk, rst_n, cancel, hard_fault,
    input wire logic generation_started, cache_committed, cache_idle,
    input wire logic projection_idle, projection_reads_drained,
    input wire logic broker_started, broker_busy, broker_completed,
    input wire logic retire_request, cache_retire_ready,
    output logic generation_allowed, broker_allowed, retire_request_ready,
    output logic cache_retire_valid, projection_owned, reset_required,
    input wire tri_oracle_fabric_owner_types::request_t attention_request, projection_request,
    output tri_oracle_fabric_owner_types::request_t fabric_request,
    input wire tri_oracle_fabric_owner_types::response_t fabric_response,
    output tri_oracle_fabric_owner_types::response_t attention_response, projection_response,
    input wire tri_oracle_wac_softmax_types::request_t attention_softmax_request,
    output tri_oracle_wac_softmax_types::request_t fabric_softmax_request,
    input wire tri_oracle_wac_softmax_types::response_t fabric_softmax_response,
    output tri_oracle_wac_softmax_types::response_t attention_softmax_response,
    input wire logic [10:0] cfg_frame_tokens, committed_frame_tokens
);
    logic fabric_quiet, softmax_active, softmax_unknown, invalid_softmax_request;
    logic route_softmax;
    // Physical owners are the twenty cores, not the thirty-two logical heads.
    // Payload may be unknown while no operation is offered. Simulator-only
    // checks must not become constant-true tests in a two-state synthesis tool.
    always_comb begin
        softmax_active=attention_softmax_request.cfg_valid ||
                       attention_softmax_request.in_valid || attention_softmax_request.out_ready;
        softmax_unknown=0;
        // synthesis translate_off
        softmax_unknown=$isunknown({attention_softmax_request.cfg_valid,
            attention_softmax_request.in_valid,attention_softmax_request.out_ready}) ||
            (softmax_active && $isunknown(attention_softmax_request.owner));
        // synthesis translate_on
        invalid_softmax_request=!projection_owned &&
            (softmax_unknown || (softmax_active && attention_softmax_request.owner>=5'd20));
        route_softmax=rst_n && !projection_owned && !invalid_softmax_request;
        fabric_softmax_request='0;
        attention_softmax_response='0;
        if(route_softmax)begin
            fabric_softmax_request=attention_softmax_request;
            attention_softmax_response=fabric_softmax_response;
        end
    end
    assign fabric_quiet=!fabric_request.cmd_valid && !fabric_request.load_valid &&
        fabric_response.out_valid=='0 && !fabric_softmax_request.cfg_valid &&
        !fabric_softmax_request.in_valid && !fabric_softmax_request.out_ready &&
        !fabric_softmax_response.out_valid;
    tri_oracle_qkv_attention_owner #(.FRAME_APPEND(FRAME_APPEND)) controller (
        .clk,.rst_n,.cancel,.hard_fault(hard_fault || invalid_softmax_request),
        .generation_started,.cache_committed,.cache_idle,.projection_idle,.projection_reads_drained,.fabric_quiet,
        .broker_started,.broker_busy,.broker_completed,.retire_request,.cache_retire_ready,
        .generation_allowed,.broker_allowed,.retire_request_ready,.cache_retire_valid,.projection_owned,.reset_required,
        .cfg_frame_tokens,.committed_frame_tokens
    );
    tri_oracle_fabric_owner_mux mux (
        .rst_n,.projection_owned,.attention_request,.projection_request,.fabric_request,.fabric_response,
        .attention_response,.projection_response
    );
endmodule
`default_nettype wire
