// One physical array serves projection, prediction and attention in sequence.
// The predictor sees only the cache contents published by write acknowledgments.
logic prediction_owned=0, prediction_cfg=0, prediction_ready;
logic prediction_valid,prediction_error;
logic [31:0] prediction_mask,prediction_tag;
logic [15:0] prediction_epoch;
logic [399:0] predictor_head_request;
logic [72:0] predictor_head_response;
logic [31:0] head_alphas[32],score_gold[32*185*96];
logic [7:0] region_counts[32*185*2],score_masks[32*185*12];
logic [1023:0] packed_alphas;
logic pred_req,pred_req_ready,pred_rsp_ready;
logic [63:0] pred_addr,pred_cursor=0,pred_data;
logic [4:0] pred_length;
int pred_words=0,pred_beats=0,pred_values=0,pred_heads=0,pred_rows=0,pred_reads=0,pred_row_accepts=0;
string predictor_dir;
tri_oracle_fabric_owner_types::request_t predictor_drive;
tri_oracle_fabric_owner_types::response_t predictor_return;

for(genvar h=0;h<32;h++) assign packed_alphas[32*h+:32]=head_alphas[h];
tri_oracle_retained_head_prediction head_stage (
    .clk,.rst_n,.cfg_valid(prediction_cfg),.cfg_ready(prediction_ready),
    .cfg_cache_base(CACHE),.cfg_tokens(committed_tokens),.cfg_tag(TAG),.cfg_epoch(EPOCH),.cfg_alphas(packed_alphas),
    .mask_valid(prediction_valid),.mask_ready(retire_request && retire_request_ready),.mask_error(prediction_error),
    .mask_streaming(prediction_mask),.mask_tag(prediction_tag),.mask_epoch(prediction_epoch),
    .req_valid(pred_req),.req_ready(pred_req_ready),.req_address(pred_addr),.req_length(pred_length),
    .rsp_valid(pred_words!=0),.rsp_ready(pred_rsp_ready),.rsp_last(pred_words==1),.rsp_error(1'b0),.rsp_data(pred_data),
    .head_request(predictor_head_request),.head_response(predictor_head_response),
    .fabric_request(predictor_drive),.fabric_response(predictor_return)
);
tri_oracle_fabric_owner_mux prediction_mux (
    .rst_n,.projection_owned(prediction_owned),.projection_request(predictor_drive),.attention_request(fabric_request),
    .fabric_request(physical_drive),.fabric_response(physical_return),
    .projection_response(predictor_return),.attention_response(fabric_response)
);
assign classifier_reset_n=prediction_owned ? rst_n:physical_drive.rst_n;
assign physical_head_request=prediction_owned ? predictor_head_request:'0;
assign predictor_head_response=prediction_owned ? physical_head_response:'0;
assign pred_req_ready=prediction_owned && pred_words==0 && cycles%7!=0;
assign pred_data=pred_words==0 ? 64'd0:
    stored[int'((pred_cursor-CACHE)>>16)*SLOTS+int'(pred_cursor[15:6])][64*int'(pred_cursor[5:3])+:64];
assign row_streaming=prediction_mask;

always @(posedge clk) if(rst_n) begin
    if(prediction_owned) begin
        check(frame_ready && !projection_owned && !row_valid && committed_tokens===11'd281 &&
              acks==40*SLOTS,"prediction owns an entire acknowledged frame");
        if(pred_req && pred_req_ready) begin
            check(!$isunknown({pred_addr,pred_length}) && pred_addr>=CACHE && pred_addr<CACHE+36*65536 &&
                  pred_addr[2:0]==0 && pred_length inside {[1:2]},"predictor accepted cache burst");
            pred_words<=int'(pred_length);pred_cursor<=pred_addr;pred_reads<=pred_reads+1;
        end
        if(pred_words!=0 && pred_rsp_ready) begin
            int head,slot;
            head=int'((pred_cursor-CACHE)>>16);slot=int'(pred_cursor[15:6]);
            check(slot<SLOTS && ((head==pred_heads && slot>=96) || head==32+pred_heads/8) &&
                stored_valid[head*SLOTS+slot] && !$isunknown(pred_data),"predictor reads committed Q or grouped K");
            pred_words<=pred_words-1;pred_cursor<=pred_cursor+8;
        end
        if(head_stage.tensor_out_valid && head_stage.tensor_out_ready) pred_rows<=pred_rows+1;
        if(head_stage.predictor.score_valid && head_stage.predictor.score_ready)begin
            int row,beat,valid_lanes;
            row=(pred_beats/12)%185;beat=pred_beats%12;valid_lanes=0;
            check(pred_beats/(185*12)==pred_heads && !head_stage.predictor.score_error &&
                head_stage.predictor.score_tag==={TAG[31:5],5'(pred_heads)} &&
                int'(head_stage.predictor.tile.first_query)+int'(head_stage.predictor.tile.token_index)==96+row &&
                int'(head_stage.predictor.tile.score_beat)==beat &&
                head_stage.predictor.score_region===2'(beat/4) &&
                head_stage.predictor.score_lanes===score_masks[pred_beats],"ordered classifier lanes and row identity");
            for(int lane=0;lane<8;lane++) if(score_masks[pred_beats][lane]) begin
                check(head_stage.predictor.score_data[32*lane+:32]===score_gold[pred_beats*8+lane],
                    "trained predictor dot product from committed cache");
                valid_lanes++;
            end
            pred_beats<=pred_beats+1;pred_values<=pred_values+valid_lanes;
        end
        if(head_stage.out_valid && head_stage.result_ready) begin
            int inner,recent;
            inner=0;recent=0;
            for(int r=0;r<185;r++)begin
                inner+=int'(region_counts[(pred_heads*185+r)*2]);
                recent+=int'(region_counts[(pred_heads*185+r)*2+1]);
            end
            check(!head_stage.out_error && head_stage.out_tag==={TAG[31:5],5'(pred_heads)} &&
                head_stage.head===5'(pred_heads) && head_stage.out_inner===18'(inner) &&
                head_stage.out_outer===18'(recent) && head_stage.out_streaming===row_config[0][pred_heads] &&
                pred_words==0,"unique checked per-head classification");
            pred_heads<=pred_heads+1;
        end
    end
    if(row_valid && row_ready) begin
        check(!prediction_owned && prediction_valid && !prediction_error &&
              prediction_tag===row_tag && prediction_epoch===row_epoch &&
              row_streaming===row_config[0][31:0],"row accepts held prediction for this frame");
        pred_row_accepts<=pred_row_accepts+1;
    end
end

task automatic predict_retained_heads;
    check($value$plusargs("PREDICTOR=%s",predictor_dir),"trained classifier calibration and check vectors");
    $readmemh({predictor_dir,"/alpha.hex"},head_alphas);
    $readmemh({predictor_dir,"/counts.hex"},region_counts);
    $readmemh({predictor_dir,"/scores.hex"},score_gold);
    $readmemh({predictor_dir,"/masks.hex"},score_masks);
    prediction_owned=1;prediction_cfg=1;
    @(posedge clk);check(prediction_ready,"accept committed frame for classification");
    @(negedge clk);prediction_cfg=0;
    do @(negedge clk);while(prediction_valid!==1'b1);
    check(!prediction_error && prediction_tag===TAG && prediction_epoch===EPOCH &&
        prediction_mask===row_config[0][31:0] && pred_heads==32 && pred_rows==5920 &&
        pred_beats==71040 && pred_values==473760 && pred_reads>0 && pred_words==0,
        "complete trained cache-to-mask prediction");
    prediction_owned=0;
    $display("RETAINED_HEAD_MASK heads=%0d rows=%0d beats=%0d values=%0d reads=%0d mask=%08h",
        pred_heads,pred_rows,pred_beats,pred_values,pred_reads,prediction_mask);
endtask
