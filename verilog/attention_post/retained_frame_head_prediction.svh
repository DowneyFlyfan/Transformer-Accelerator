// Observe prediction transfers through the same public memory port used by attention.
wire prediction_owned=dut.prediction_busy;
wire prediction_valid=dut.live_heads.mask_valid;
wire prediction_error=dut.live_heads.mask_error;
wire [31:0] prediction_mask=dut.active_row_mask, prediction_tag=dut.live_heads.mask_tag;
wire [15:0] prediction_epoch=dut.live_heads.mask_epoch;
logic [31:0] head_alphas[32],score_gold[32*185*96];
logic [7:0] region_counts[32*185*2],score_masks[32*185*12];
int pred_beats=0,pred_values=0,pred_heads=0,pred_rows=0,pred_reads=0,pred_row_accepts=0;
string predictor_dir;

// Change calibration after the first descriptor. Hardware must retain that descriptor.
for(genvar h=0;h<32;h++)
    assign cfg_head_alphas[32*h+:32]=(first==0 && cfg_valid) ? head_alphas[h] : ~head_alphas[h];
assign row_streaming=~row_config[0][31:0];

always @(posedge clk) if(rst_n) begin
    if(prediction_owned) begin
        check(frame_ready && !projection_owned && !row_valid && committed_tokens===11'd281 &&
              acks==40*SLOTS,"prediction owns an entire acknowledged frame");
        check(!row_ready && !retire_request_ready,"prediction excludes row acceptance and retirement");
        if(memory_read_valid && memory_read_ready) begin
            check(!$isunknown({memory_read_address,memory_read_length}) && memory_read_address>=CACHE &&
                  memory_read_address<CACHE+36*65536 && memory_read_address[2:0]==0 &&
                  memory_read_length inside {[1:2]},"predictor accepted cache burst");
            pred_reads<=pred_reads+1;
        end
        if(memory_rsp_valid && memory_rsp_ready) begin
            int head,slot;
            head=int'((cache_cursor-CACHE)>>16);slot=int'(cache_cursor[15:6]);
            check(slot<SLOTS && ((head==pred_heads && slot>=96) || head==32+pred_heads/8) &&
                  stored_valid[head*SLOTS+slot] && !$isunknown(memory_rsp_data),"predictor reads committed Q or grouped K");
        end
        if(dut.live_heads.head_stage.tensor_out_valid && dut.live_heads.head_stage.tensor_out_ready) pred_rows<=pred_rows+1;
        if(dut.live_heads.head_stage.predictor.score_valid && dut.live_heads.head_stage.predictor.score_ready)begin
            int row,beat,valid_lanes;
            row=(pred_beats/12)%185;beat=pred_beats%12;valid_lanes=0;
            check(pred_beats/(185*12)==pred_heads && !dut.live_heads.head_stage.predictor.score_error &&
                dut.live_heads.head_stage.predictor.score_tag==={TAG[31:5],5'(pred_heads)} &&
                int'(dut.live_heads.head_stage.predictor.tile.first_query)+int'(dut.live_heads.head_stage.predictor.tile.token_index)==96+row &&
                int'(dut.live_heads.head_stage.predictor.tile.score_beat)==beat &&
                dut.live_heads.head_stage.predictor.score_region===2'(beat/4) &&
                dut.live_heads.head_stage.predictor.score_lanes===score_masks[pred_beats],"ordered classifier lanes and row identity");
            for(int lane=0;lane<8;lane++) if(score_masks[pred_beats][lane]) begin
                check(dut.live_heads.head_stage.predictor.score_data[32*lane+:32]===score_gold[pred_beats*8+lane],
                    "trained predictor dot product from committed cache");
                valid_lanes++;
            end
            pred_beats<=pred_beats+1;pred_values<=pred_values+valid_lanes;
        end
        if(dut.live_heads.head_stage.out_valid && dut.live_heads.head_stage.result_ready) begin
            int inner,recent;
            inner=0;recent=0;
            for(int r=0;r<185;r++)begin
                inner+=int'(region_counts[(pred_heads*185+r)*2]);
                recent+=int'(region_counts[(pred_heads*185+r)*2+1]);
            end
            check(!dut.live_heads.head_stage.out_error && dut.live_heads.head_stage.out_tag==={TAG[31:5],5'(pred_heads)} &&
                dut.live_heads.head_stage.head===5'(pred_heads) && dut.live_heads.head_stage.out_inner===18'(inner) &&
                dut.live_heads.head_stage.out_outer===18'(recent) && dut.live_heads.head_stage.out_streaming===row_config[0][pred_heads] &&
                !memory_rsp_valid,"unique checked per-head classification");
            pred_heads<=pred_heads+1;
        end
    end
    if(row_valid && row_ready) begin
        check(!prediction_owned && prediction_valid && !prediction_error &&
              prediction_tag===row_tag && prediction_epoch===row_epoch &&
              prediction_mask===row_config[0][31:0],"row accepts held prediction for this frame");
        pred_row_accepts<=pred_row_accepts+1;
    end
end

task automatic load_prediction_vectors;
    check($value$plusargs("PREDICTOR=%s",predictor_dir),"trained classifier calibration and check vectors");
    $readmemh({predictor_dir,"/alpha.hex"},head_alphas);
    $readmemh({predictor_dir,"/counts.hex"},region_counts);
    $readmemh({predictor_dir,"/scores.hex"},score_gold);
    $readmemh({predictor_dir,"/masks.hex"},score_masks);
endtask

task automatic check_retained_heads;
    do @(negedge clk);while(dut.row_mask_ready!==1'b1);
    check(!prediction_error && prediction_tag===TAG && prediction_epoch===EPOCH &&
        prediction_mask===row_config[0][31:0] && pred_heads==32 && pred_rows==5920 &&
        pred_beats==71040 && pred_values==473760 && pred_reads>0 && !memory_rsp_valid,
        "complete trained cache-to-mask prediction");
    $display("RETAINED_HEAD_MASK heads=%0d rows=%0d beats=%0d values=%0d reads=%0d mask=%08h",
        pred_heads,pred_rows,pred_beats,pred_values,pred_reads,prediction_mask);
endtask
