`timescale 1ns/1ps
// Passive testbench measurement from accepted PRE configuration through the
// final mixed-frame receipt. Counts bus traffic under the actual memory peer's
// backpressure. The numbers alone do not determine external DRAM energy.
module retained_frame_traffic_meter(
    input wire clk, rst_n, start_frame, finish_frame,
    input wire [2:0] phase_index,
    input wire [6:0] request_fire, data_fire, complete_fire,
    input wire [6:0][4:0] request_words,
    input wire [6:0][6:0] data_bytes
);
    localparam integer PHASES = 7, PORTS = 7;
    bit active;
    longint unsigned cycles[PHASES];
    longint unsigned headers[PHASES][PORTS], requested[PHASES][PORTS];
    longint unsigned transferred[PHASES][PORTS], completions[PHASES][PORTS];

    // Each phase is the owner at the edge of the handshake. A final response
    // may fall in a later phase, so reconciliation is across the entire frame.
    always @(posedge clk) begin
        if (rst_n && (active || start_frame)) begin
            if (start_frame && active) $fatal(1,"Traffic measurement overlapping frames");
            if (start_frame) begin
                foreach (cycles[p]) cycles[p]=0;
                foreach (headers[p,k]) begin
                    headers[p][k]=0;
                    requested[p][k]=0;
                    transferred[p][k]=0;
                    completions[p][k]=0;
                end
            end
            active=1;
            cycles[phase_index]++;
            for (int k=0;k<PORTS;k++) begin
                if (request_fire[k]) begin
                    headers[phase_index][k]++;
                    requested[phase_index][k]+=64'(request_words[k])*8;
                end
                if (data_fire[k]) transferred[phase_index][k]+=64'(data_bytes[k]);
                if (complete_fire[k]) completions[phase_index][k]++;
            end
            if (finish_frame) begin
                for (int k=0;k<PORTS;k++) begin
                    longint unsigned nr,nc,nb,nt;
                    nr=0; nc=0; nb=0; nt=0;
                    for (int p=0;p<PHASES;p++) begin
                        nr+=headers[p][k]; nc+=completions[p][k];
                        nb+=requested[p][k]; nt+=transferred[p][k];
                        $display("RETAINED_TRAFFIC phase=%0d port=%0d cycles=%0d headers=%0d requested_bytes=%0d transferred_bytes=%0d completions=%0d",
                            p,k,cycles[p],headers[p][k],requested[p][k],transferred[p][k],completions[p][k]);
                    end
                    if (nr!=nc || nb!=nt)
                        $fatal(1,"Incomplete retained traffic port=%0d headers=%0d completions=%0d requested=%0d transferred=%0d",k,nr,nc,nb,nt);
                end
                active=0;
            end
        end
    end
endmodule

// Phase order: PRE, QKV, head prediction, attention and causal sizes,
// output projection/residual, POST, consumer/retirement.
// Port order (packed low to high): projection operands, QKV cache writes,
// retained cache reads, scalar reads, scalar writes, vector writes, features.
bind tri_oracle_retained_image_post_normalizer_v1 retained_frame_traffic_meter traffic_meter (
    .clk,.rst_n,.start_frame(pre_cfg_valid && pre_cfg_ready),
    .finish_frame(mixed_done_valid && mixed_done_ready && !mixed_done_error),
    .phase_index((phase==AwaitPre || phase==Pre) ? 3'd0 :
                 phase==Prepare ? (attention.frame.prediction_busy ? 3'd2 : 3'd1) :
                 (phase==Normalize || phase==PostOffer) ? 3'd5 :
                 (phase==Consumers || phase==Retire || phase==WaitRetire || phase==MixedComplete) ? 3'd6 :
                 post_owned ? 3'd4 : 3'd3),
    .request_fire({feature_req_valid && feature_req_ready, vector_req_valid && vector_req_ready,
        wr_req_valid && wr_req_ready,rd_req_valid && rd_req_ready,memory_read_valid && memory_read_ready,
        cache_write_valid && cache_write_ready,operand_req_valid && operand_req_ready}),
    .request_words({feature_req_length,5'd8,wr_length,rd_length,memory_read_length,
        cache_write_length,operand_req_length}),
    .data_fire({feature_data_valid && feature_data_ready,vector_req_valid && vector_req_ready,
        wr_data_valid && wr_data_ready,rd_rsp_valid && rd_rsp_ready,memory_rsp_valid && memory_rsp_ready,
        cache_write_valid && cache_write_ready,operand_rsp_valid && operand_rsp_ready}),
    .data_bytes({7'($countones(feature_strobe)),7'd64,7'd8,7'd8,7'd8,7'd64,7'd8}),
    .complete_fire({feature_rsp_valid && feature_rsp_ready,vector_rsp_valid && vector_rsp_ready,
        wr_rsp_valid && wr_rsp_ready,rd_rsp_valid && rd_rsp_ready && rd_last,
        memory_rsp_valid && memory_rsp_ready && memory_rsp_last,cache_write_rsp_valid && cache_write_rsp_ready,
        operand_rsp_valid && operand_rsp_ready && operand_rsp_last})
);
