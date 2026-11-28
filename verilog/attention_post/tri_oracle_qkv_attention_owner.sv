`timescale 1ns/1ps
`default_nettype none
// Control the projection_owned select of tri_oracle_fabric_owner_mux.
// *_started and broker_completed are accepted public command/terminal edges.
// cache_committed is the cache's post-ACK membership level, not its Done offer.
// Admission outputs gate only NEW commands; never gate incumbent bus traffic.
// Hold retire_request until retire_request_ready. The controller then owns the
// cache retirement offer through its handshake, including while backpressured.
module tri_oracle_qkv_attention_owner (
    input wire logic clk, rst_n, cancel, hard_fault,
    input wire logic generation_started, cache_committed, cache_idle,
    input wire logic projection_idle, projection_reads_drained, fabric_quiet,
    input wire logic broker_started, broker_busy, broker_completed,
    input wire logic retire_request, cache_retire_ready,
    output logic generation_allowed, broker_allowed, retire_request_ready,
    output logic cache_retire_valid, projection_owned, reset_required
);
    typedef enum logic [1:0] {WaitGeneration, Project, Attend, Retire} phase_t;
    phase_t phase;
    logic aborting, broker_pending, row_completed;
    logic drained, cancelling, healthy, can_retire, lost_generation;

    assign drained = projection_idle && projection_reads_drained && fabric_quiet && !broker_busy;
    assign cancelling = cancel || aborting;
    assign lost_generation = phase == Attend && !cache_committed && !cancelling;
    assign healthy = rst_n && !hard_fault && !reset_required && !lost_generation;
    assign generation_allowed = healthy && phase == WaitGeneration && !cancel &&
                                cache_idle && !cache_committed && drained;
    assign broker_allowed = healthy && phase == Attend && !cancelling && cache_committed &&
                            !broker_pending && !broker_busy && !(row_completed && retire_request);
    assign can_retire = cache_committed && !broker_pending && drained;
    assign retire_request_ready = healthy && phase == Attend && !cancelling && row_completed && can_retire;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            phase <= WaitGeneration;
            projection_owned <= 1;
            reset_required <= 0;
            aborting <= 0;
            broker_pending <= 0;
            row_completed <= 0;
            cache_retire_valid <= 0;
        end else begin
            if (hard_fault || lost_generation) reset_required <= 1;
            // A fault may arrive on the same edge as a cache acknowledgment.
            // Consume the offer once, but preserve the physical owner until reset.
            if (cache_retire_valid && cache_retire_ready) cache_retire_valid <= 0;
            if (healthy) begin
                if (phase != WaitGeneration && cancel) aborting <= 1;
                case (phase)
                    WaitGeneration: if (generation_allowed && generation_started) begin
                        aborting <= 0;
                        row_completed <= 0;
                        phase <= Project;
                    end
                    Project: if (drained) begin
                        if (cancelling) begin
                            if (cache_committed) begin
                                cache_retire_valid <= 1;
                                phase <= Retire;
                            end else if (cache_idle) begin
                                aborting <= 0;
                                phase <= WaitGeneration;
                            end
                        end else if (cache_committed) begin
                            projection_owned <= 0;
                            phase <= Attend;
                        end
                    end
                    Attend: begin
                        if (broker_allowed && broker_started) begin
                            broker_pending <= 1;
                            row_completed <= 0;
                        end
                        if (broker_pending && broker_completed) begin
                            broker_pending <= 0;
                            row_completed <= 1;
                        end
                        if ((retire_request_ready && retire_request) || (cancelling && can_retire)) begin
                            cache_retire_valid <= 1;
                            phase <= Retire;
                        end
                    end
                    // Entry always owns a valid offer. After its accepted edge
                    // valid stays low, even if a late return delays the handoff.
                    Retire: if ((!cache_retire_valid || cache_retire_ready) && drained) begin
                        projection_owned <= 1;
                        aborting <= 0;
                        row_completed <= 0;
                        phase <= WaitGeneration;
                    end
                endcase
            end
        end
    end
endmodule
`default_nettype wire
