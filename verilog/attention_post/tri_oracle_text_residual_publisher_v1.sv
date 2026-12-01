`timescale 1ns/1ps
`default_nettype none

// Consume the one shared O projector's acknowledged row. Source slots use
// 2048 sign-extended 35-bit samples in 64-bit words. Destination slots use
// 256 native replay strips, packed two per acknowledged 64-byte write.
// The caller retains the complete memory allocations through the terminal.
module tri_oracle_text_residual_publisher_v1 (
    input wire logic clk, rst_n, cancel, owner_held,
    input wire logic projection_done_valid, projection_done_error,
    output logic projection_done_ready,
    input wire logic [31:0] projection_done_tag, cfg_tag,
    input wire logic [15:0] projection_done_query, projection_done_epoch, cfg_query, cfg_epoch,
    input wire logic [63:0] projection_done_code_base, cfg_projection_base,
    input wire logic [287:0] projection_done_output_units,
    input wire logic [15:0] cfg_frame_tokens, cfg_image_start, cfg_image_rows,
    input wire logic [63:0] cfg_source_base, cfg_source_bytes, cfg_target_base, cfg_target_bytes,
    input wire logic signed [9:0] cfg_source_unit,
    output logic done_valid, done_error,
    input wire logic done_ready,
    output logic [31:0] done_tag,
    output logic [15:0] done_query, done_epoch,
    output logic [63:0] done_target_base,
    output logic [7:0] done_acks,
    output logic busy, fault, reset_required,
    output logic rd_req_valid,
    input wire logic rd_req_ready,
    output logic [63:0] rd_address,
    output logic [4:0] rd_length,
    input wire logic rd_rsp_valid, rd_last, rd_error,
    output logic rd_rsp_ready,
    input wire logic [63:0] rd_data,
    output logic wr_req_valid,
    input wire logic wr_req_ready,
    output logic [63:0] wr_address,
    output logic [4:0] wr_length,
    output logic wr_data_valid,
    input wire logic wr_data_ready,
    output logic [63:0] wr_data,
    output logic wr_last, wr_rsp_ready,
    input wire logic wr_rsp_valid, wr_error
);
    typedef enum logic [3:0] {Idle, StartWriter, ReadHeader, ReadData, DrainRead,
        FeedStrip, FinishStreams, WaitWriter, Done, Poison} state_t;
    typedef enum logic [1:0] {Header, Payload, Ack} write_state_t;
    state_t state;
    write_state_t write_state;

    logic failed, launched, lost_owner, stop_work, cfg_bad, cfg_unknown, read_unknown;
    logic [64:0] source_end, target_end, projected_end;
    logic [16:0] image_end;
    logic [63:0] source_slot, projected_base;
    logic [159:0] configured_shifts, shifts;
    logic [7:0] strip;
    logic [2:0] read_beat, write_beat;
    logic reading_residual;
    logic [279:0] residual;
    logic [63:0] projected;
    logic strip_ready, bypass_valid, bypass_ready, norm_valid, norm_ready;
    logic [8:0] bypass_row, norm_row;
    logic [231:0] bypass_data;
    logic [127:0] norm_data;
    logic writer_cfg_ready, writer_source_ready, writer_done_valid, writer_done_error;
    logic [31:0] writer_done_tag;
    logic line_valid, line_ready, line_rsp_ready;
    logic [63:0] line_address;
    logic [511:0] line_data, held_line;

    function automatic logic overlap(input logic [63:0] a, b, input logic [64:0] last_a, last_b);
        return {1'b0,a} <= last_b && {1'b0,b} <= last_a;
    endfunction

    always_comb begin
        cfg_unknown = 0;
        read_unknown = 0;
        // synthesis translate_off
        cfg_unknown = $isunknown({projection_done_tag,projection_done_query,projection_done_epoch,
            projection_done_code_base,projection_done_output_units,cfg_tag,cfg_query,cfg_epoch,
            cfg_projection_base,cfg_frame_tokens,cfg_image_start,cfg_image_rows,cfg_source_base,
            cfg_source_bytes,cfg_target_base,cfg_target_bytes,cfg_source_unit});
        read_unknown = $isunknown(rd_data);
        // synthesis translate_on
    end
    always_comb begin
        integer shift;
        source_end = {1'b0,cfg_source_base} + {1'b0,cfg_source_bytes} - 65'd1;
        target_end = {1'b0,cfg_target_base} + {1'b0,cfg_target_bytes} - 65'd1;
        projected_end = {1'b0,projection_done_code_base} + 65'd2047;
        image_end = {1'b0,cfg_image_start} + {1'b0,cfg_image_rows};
        cfg_bad = cfg_unknown || projection_done_error !== 1'b0 ||
            projection_done_tag != cfg_tag || projection_done_query != cfg_query ||
            projection_done_epoch != cfg_epoch || projection_done_code_base != cfg_projection_base ||
            cfg_frame_tokens == 0 || cfg_frame_tokens > 1024 || cfg_query >= cfg_frame_tokens ||
            image_end > {1'b0,cfg_frame_tokens} || (cfg_query >= cfg_image_start && {1'b0,cfg_query} < image_end) ||
            cfg_source_base[5:0] != 0 || cfg_target_base[5:0] != 0 || projection_done_code_base[5:0] != 0 ||
            cfg_source_bytes < (64'(cfg_frame_tokens) << 14) || cfg_target_bytes < (64'(cfg_frame_tokens) << 13) ||
            source_end[64] || target_end[64] || projected_end[64] ||
            overlap(cfg_source_base,cfg_target_base,source_end,target_end) ||
            overlap(cfg_target_base,projection_done_code_base,target_end,projected_end) ||
            overlap(cfg_source_base,projection_done_code_base,source_end,projected_end);
        for (int g=0; g<32; g++) begin
            shift = int'($signed(projection_done_output_units[9*g+:9])) - int'(cfg_source_unit) - 6;
            configured_shifts[g*5+:5] = 5'(shift);
            if (shift < 0 || shift > 31) cfg_bad = 1;
        end
    end

    assign busy = state != Idle;
    assign fault = failed;
    assign reset_required = failed && launched;
    assign lost_owner = owner_held !== 1'b1 || cancel !== 1'b0;
    assign stop_work = failed || lost_owner || (writer_done_valid && writer_done_error);
    assign projection_done_ready = rst_n && state == Idle && !lost_owner;
    assign done_valid = rst_n && state == Done;
    assign done_error = failed;
    assign rd_req_valid = rst_n && state == ReadHeader;
    assign rd_length = reading_residual ? 5'd8 : 5'd1;
    assign rd_address = reading_residual ? source_slot + (64'(strip) << 6)
                                         : projected_base + (64'(strip) << 3);
    assign rd_rsp_ready = rst_n && (state == ReadData || state == DrainRead);

    tri_oracle_attention_residual_store store (
        .clk, .rst_n, .in_valid(state == FeedStrip && !stop_work), .in_ready(strip_ready),
        .in_row({1'b0,strip}), .residual_q32(residual), .projection_codes(projected),
        .projection_shift(shifts[strip[7:3]*5+:5]), .write_valid(bypass_valid), .write_ready(bypass_ready),
        .write_row(bypass_row), .write_data(bypass_data), .norm_valid, .norm_ready, .norm_row, .norm_data
    );
    tri_oracle_residual_external_writer writer (
        .clk, .rst_n, .cfg_valid(state == StartWriter && !stop_work), .cfg_ready(writer_cfg_ready),
        .cfg_tag(done_tag), .cfg_base(done_target_base), .cfg_rows(10'd256),
        .abort_frame(launched && (failed || lost_owner)),
        .bypass_valid, .bypass_ready, .bypass_tag(done_tag), .bypass_row, .bypass_data,
        .normalization_valid(norm_valid), .normalization_ready(norm_ready), .normalization_tag(done_tag),
        .normalization_row(norm_row), .normalization_data(norm_data),
        .source_done_valid(state == FinishStreams && !stop_work && !bypass_valid && !norm_valid),
        .source_done_ready(writer_source_ready), .source_done_error(1'b0), .source_done_tag(done_tag),
        .write_valid(line_valid), .write_ready(line_ready), .write_address(line_address), .write_data(line_data),
        .write_rsp_valid(wr_rsp_valid && write_state == Ack), .write_rsp_error(wr_error), .write_rsp_ready(line_rsp_ready),
        .done_valid(writer_done_valid), .done_ready(state == WaitWriter), .done_error(writer_done_error),
        .done_tag(writer_done_tag), .done_code()
    );

    assign wr_req_valid = rst_n && write_state == Header && line_valid;
    assign line_ready = wr_req_ready && write_state == Header;
    assign wr_address = line_address;
    assign wr_length = 5'd8;
    assign wr_data_valid = rst_n && write_state == Payload;
    assign wr_data = held_line[write_beat*64+:64];
    assign wr_last = write_beat == 7;
    assign wr_rsp_ready = rst_n && write_state == Ack && line_rsp_ready;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            write_state <= Header;
            write_beat <= 0;
        end else case (write_state)
            Header: if (wr_req_valid && wr_req_ready) begin
                held_line <= line_data;
                write_beat <= 0;
                write_state <= Payload;
            end
            Payload: if (wr_data_ready) begin
                if (write_beat == 7) write_state <= Ack;
                else write_beat <= write_beat + 3'd1;
            end
            Ack: if (wr_rsp_valid && wr_rsp_ready) write_state <= Header;
            default: write_state <= Header;
        endcase
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= Idle;
            failed <= 0;
            launched <= 0;
            done_tag <= 0;
            done_query <= 0;
            done_epoch <= 0;
            done_target_base <= 0;
            done_acks <= 0;
            reading_residual <= 0;
            read_beat <= 0;
            strip <= 0;
        end else begin
            if (state != Idle && state != Done && state != Poison && stop_work) failed <= 1;
            if (wr_rsp_valid && wr_rsp_ready && wr_error === 1'b0) done_acks <= done_acks + 8'd1;
            case (state)
                Idle: if (projection_done_valid && projection_done_ready) begin
                    done_tag <= cfg_tag;
                    done_query <= cfg_query;
                    done_epoch <= cfg_epoch;
                    done_target_base <= cfg_target_base + (64'(cfg_query) << 13);
                    done_acks <= 0;
                    launched <= 0;
                    failed <= cfg_bad;
                    source_slot <= cfg_source_base + (64'(cfg_query) << 14);
                    projected_base <= projection_done_code_base;
                    shifts <= configured_shifts;
                    strip <= 0;
                    reading_residual <= 0;
                    state <= cfg_bad ? Done : StartWriter;
                end
                StartWriter: if (stop_work) state <= Done;
                    else if (writer_cfg_ready) begin launched <= 1; state <= ReadHeader; end
                // An offered header is irrevocable, including after cancellation.
                ReadHeader: if (rd_req_ready) begin read_beat <= 0; state <= ReadData; end
                ReadData: if (rd_rsp_valid) begin
                    if (stop_work || rd_error !== 1'b0 || read_unknown ||
                        rd_last !== (!reading_residual || read_beat == 7) ||
                        (reading_residual && rd_data[63:35] !== {29{rd_data[34]}})) begin
                        failed <= 1;
                        state <= rd_last === 1'b1 ? WaitWriter : DrainRead;
                    end else if (!reading_residual) begin
                        projected <= rd_data;
                        reading_residual <= 1;
                        state <= ReadHeader;
                    end else begin
                        residual[read_beat*35+:35] <= rd_data[34:0];
                        if (read_beat == 7) state <= FeedStrip;
                        else read_beat <= read_beat + 3'd1;
                    end
                end
                DrainRead: if (rd_rsp_valid && rd_last === 1'b1) state <= WaitWriter;
                FeedStrip: if (stop_work) state <= WaitWriter;
                    else if (strip_ready) begin
                        if (strip == 255) state <= FinishStreams;
                        else begin strip <= strip + 8'd1; reading_residual <= 0; state <= ReadHeader; end
                    end
                FinishStreams: if (stop_work || (!bypass_valid && !norm_valid && writer_source_ready)) state <= WaitWriter;
                WaitWriter: if (writer_done_valid) begin
                    if (writer_done_error !== 1'b0 || writer_done_tag !== done_tag || done_acks != 128) failed <= 1;
                    state <= Done;
                end
                Done: if (done_ready) begin
                    if (reset_required) state <= Poison;
                    else begin failed <= 0; launched <= 0; state <= Idle; end
                end
                Poison: ;
                default: state <= Poison;
            endcase
        end
    end
endmodule
`default_nettype wire
