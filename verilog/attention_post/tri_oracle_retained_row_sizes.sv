`timescale 1ns/1ps
`default_nettype none

// Capture the very same merge beats accepted by the native size coordinator.
// Resolve a compact query, walk its causal prefix in the five aggregator banks,
// and serve the row reader until the owner releases the row after completion.
module tri_oracle_retained_row_sizes (
    input wire logic clk, rst_n,
    input wire logic cfg_valid, output wire logic cfg_ready,
    input wire logic [31:0] cfg_tag, cfg_generation, input wire logic [4:0] cfg_layer,
    input wire logic [15:0] cfg_epoch, input wire logic [10:0] cfg_frame_tokens,
    input wire logic [9:0] cfg_image_start,
    input wire logic map_valid, output wire logic map_ready,
    input wire logic [9:0] map_index, map_origin, input wire logic map_last,
    output wire logic frame_valid, map_error,
    input wire logic prepare_valid, output wire logic prepare_ready,
    input wire logic [31:0] prepare_tag, prepare_generation, input wire logic [4:0] prepare_layer,
    input wire logic [15:0] prepare_epoch, prepare_query,
    output wire logic prepared, prepared_error, output logic [10:0] prepared_position,
    input wire logic release_valid, output wire logic release_ready,
    output wire logic native_query_valid, input wire logic native_query_ready,
    output wire logic [9:0] native_query_position,
    input wire logic native_size_valid, output wire logic native_size_ready,
    input wire logic [9:0] native_size_count, input wire logic native_size_last, native_error,
    input wire logic size_req_valid, output wire logic size_req_ready,
    input wire logic [31:0] size_req_tag, size_req_generation, input wire logic [4:0] size_req_layer,
    input wire logic [15:0] size_req_epoch, size_req_query, input wire logic [10:0] size_req_position,
    input wire logic [9:0] size_req_slot,
    output logic size_rsp_valid, input wire logic size_rsp_ready, output logic size_rsp_error,
    output logic [31:0] size_rsp_tag, size_rsp_generation, output logic [4:0] size_rsp_layer,
    output logic [15:0] size_rsp_epoch, size_rsp_query, output logic [10:0] size_rsp_position,
    output logic [9:0] size_rsp_slot, size_rsp_size
);
    wire count_idle, position_ready, position_valid, position_error;
    wire position_cfg_ready, position_req_ready;
    wire [10:0] position;
    logic [9:0] image_start;
    assign cfg_ready = count_idle && position_cfg_ready;
    assign prepare_ready = count_idle && !cfg_valid && position_req_ready;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) image_start <= 0;
        else if (cfg_valid && cfg_ready) image_start <= cfg_image_start;
    end
    tri_oracle_retained_position_map positions (
        .clk(clk),.rst_n(rst_n),.cfg_tag(cfg_tag),.cfg_generation(cfg_generation),
        .cfg_layer(cfg_layer),.cfg_epoch(cfg_epoch),.cfg_frame_tokens(cfg_frame_tokens),
        .cfg_image_start(cfg_image_start),.map_valid(map_valid),.map_ready(map_ready),
        .map_index(map_index),.map_origin(map_origin),.map_last(map_last),.frame_valid(frame_valid),.map_error(map_error),
        .cfg_valid(cfg_valid && count_idle),.cfg_ready(position_cfg_ready),
        .req_valid(prepare_valid && prepare_ready),.req_ready(position_req_ready),
        .req_tag(prepare_tag),.req_generation(prepare_generation),.req_layer(prepare_layer),.req_epoch(prepare_epoch),
        .req_rank(prepare_query),.rsp_valid(position_valid),.rsp_ready(position_ready),.rsp_error(position_error),
        .rsp_tag(),.rsp_generation(),.rsp_layer(),.rsp_epoch(),.rsp_rank(),.rsp_position(position)
    );
    tri_oracle_resolved_row_sizes lookup (
        .begin_row(prepare_valid && prepare_ready), .idle(count_idle),
        .row_image_start(image_start), .*
    );
endmodule

// Retain one causal row's size counts after the physical aggregator query.
// A position-map response or an authenticated PRE descriptor supplies position.
module tri_oracle_resolved_row_sizes (
    input wire logic clk, rst_n, begin_row,
    output wire logic idle,
    input wire logic [9:0] row_image_start,
    input wire logic [31:0] prepare_tag, prepare_generation,
    input wire logic [4:0] prepare_layer,
    input wire logic [15:0] prepare_epoch, prepare_query,
    input wire logic position_valid, position_error,
    input wire logic [10:0] position, output wire logic position_ready,
    output wire logic prepared, prepared_error, output logic [10:0] prepared_position,
    input wire logic release_valid, output wire logic release_ready,
    output wire logic native_query_valid, input wire logic native_query_ready,
    output wire logic [9:0] native_query_position,
    input wire logic native_size_valid, output wire logic native_size_ready,
    input wire logic [9:0] native_size_count, input wire logic native_size_last, native_error,
    input wire logic size_req_valid, output wire logic size_req_ready,
    input wire logic [31:0] size_req_tag, size_req_generation, input wire logic [4:0] size_req_layer,
    input wire logic [15:0] size_req_epoch, size_req_query, input wire logic [10:0] size_req_position,
    input wire logic [9:0] size_req_slot,
    output logic size_rsp_valid, input wire logic size_rsp_ready, output logic size_rsp_error,
    output logic [31:0] size_rsp_tag, size_rsp_generation, output logic [4:0] size_rsp_layer,
    output logic [15:0] size_rsp_epoch, size_rsp_query, output logic [10:0] size_rsp_position,
    output logic [9:0] size_rsp_slot, size_rsp_size
);
    typedef enum logic [2:0] {Idle, Resolve, QueryBanks, Collect, Serve, Failed} state_t;
    state_t state;
    logic [10:0] image_end, expected_roots, collected, mass;
    logic [11:0] next_mass;
    logic [9:0] image_start, prefix_position;
    logic [15:0] rank, epoch;
    logic [31:0] tag, generation;
    logic [4:0] layer;
    logic [9:0] counts[576];
    logic failed_count, bad_count, bad_lookup;
    logic [10:0] relative_slot;
    assign idle = state == Idle;
    assign position_ready = state == Resolve;
    assign native_query_valid = state == QueryBanks && !native_error;
    assign native_query_position = prefix_position;
    assign native_size_ready = state == Collect;
    assign prepared = state == Serve || state == Failed;
    assign prepared_error = state == Failed;
    assign release_ready = prepared && !size_rsp_valid;
    assign size_req_ready = state == Serve && !size_rsp_valid && !release_valid;
    assign image_end = 11'(image_start) + 11'd576;
    assign next_mass = 12'(mass) + 12'(native_size_count);
    assign relative_slot = 11'(size_req_slot) - 11'(image_start);
    always_comb begin
        bad_count = native_size_count == 0 || collected >= expected_roots || collected >= 576 ||
                    next_mass > 12'(prefix_position) + 12'd1 ||
                    native_size_last != (collected + 1'b1 == expected_roots) ||
                    (native_size_last && next_mass != 12'(prefix_position) + 12'd1);
        bad_lookup = 16'(size_req_slot) > rank ||
                     {size_req_tag,size_req_generation,size_req_layer,size_req_epoch,size_req_query,size_req_position} !=
                     {tag,generation,layer,epoch,rank,prepared_position};
        // synthesis translate_off
        if ($isunknown({native_size_count,native_size_last})) bad_count = 1;
        if ($isunknown({size_req_slot,size_req_tag,size_req_generation,size_req_layer,size_req_epoch,
                        size_req_query,size_req_position})) bad_lookup = 1;
        // synthesis translate_on
    end
    // Entries from an earlier query are unreachable. A new row publishes only
    // after the expected number of positive counts and their prefix sum match.
    always_ff @(posedge clk)
        if (native_size_ready && native_size_valid && collected < 576)
            counts[collected[9:0]] <= native_size_count;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state<=Idle; image_start<=0; prefix_position<=0; prepared_position<=0;
            rank<=0; tag<=0; generation<=0; layer<=0; epoch<=0;
            collected<=0; expected_roots<=0; mass<=0; failed_count<=0;
            size_rsp_valid<=0; size_rsp_tag<=0; size_rsp_generation<=0; size_rsp_layer<=0;
            size_rsp_epoch<=0; size_rsp_query<=0; size_rsp_position<=0; size_rsp_slot<=0;
            size_rsp_error<=0; size_rsp_size<=0;
        end else begin
            if (size_rsp_valid && size_rsp_ready) size_rsp_valid<=0;
            case (state)
                Idle: begin
                    if (begin_row) begin
                        image_start<=row_image_start;
                        rank<=prepare_query; tag<=prepare_tag; generation<=prepare_generation;
                        layer<=prepare_layer; epoch<=prepare_epoch; prepared_position<=0;
                        expected_roots<=0; collected<=0; mass<=0; failed_count<=0; state<=Resolve;
                    end
                end
                Resolve: if (position_valid) begin
                    prepared_position<=position;
                    if (position_error) state<=Failed;
                    else if (position < 11'(image_start)) state<=Serve;
                    else begin
                        // For suffix text, rank minus original position plus
                        // 576 gives the number of surviving image roots.
                        if (position >= image_end) begin
                            prefix_position<=575; expected_roots<=11'(rank)+11'd576-position;
                        end else begin
                            prefix_position<=10'(position)-image_start;
                            expected_roots<=11'(rank)-11'(image_start)+11'd1;
                        end
                        state<=QueryBanks;
                    end
                end
                QueryBanks: if (native_error) state<=Failed;
                            else if (native_query_ready) state<=Collect;
                Collect: if (native_error) state<=Failed;
                         else if (native_size_valid) begin
                             if (bad_count) failed_count<=1;
                             if (collected<576) collected<=collected+1'b1;
                             if (next_mass<=576) mass<=next_mass[10:0];
                             if (native_size_last) state<=(failed_count || bad_count) ? Failed : Serve;
                         end
                Serve: if (release_valid && release_ready) state<=Idle;
                       else if (size_req_valid && size_req_ready) begin
                           size_rsp_valid<=1; size_rsp_error<=bad_lookup;
                           size_rsp_tag<=size_req_tag; size_rsp_generation<=size_req_generation;
                           size_rsp_layer<=size_req_layer; size_rsp_epoch<=size_req_epoch;
                           size_rsp_query<=size_req_query; size_rsp_position<=size_req_position; size_rsp_slot<=size_req_slot;
                           if (bad_lookup) size_rsp_size<=0;
                           else if (relative_slot<expected_roots) size_rsp_size<=counts[relative_slot[9:0]];
                           else size_rsp_size<=1;
                       end
                Failed: if (release_valid && release_ready) state<=Idle;
                default: state<=Failed;
            endcase
        end
    end
endmodule
`default_nettype wire
