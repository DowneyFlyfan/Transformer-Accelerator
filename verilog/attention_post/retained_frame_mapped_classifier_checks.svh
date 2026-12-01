        if (dut.\live_heads.head_stage .tensor_out_valid && dut.\live_heads.head_stage .tensor_out_ready)
            pred_rows<=pred_rows+1;
        if (physical_head_request[393] && physical_head_response[71]) begin
            int row,beat,count;
            row=pred_beats/12%185;
            beat=pred_beats%12;
            count=0;
            check(pred_beats/(185*12)==pred_heads &&
                  physical_head_request[399:395]===5'(pred_heads%20) &&
                  physical_head_request[297:266]==={TAG[31:5],5'(pred_heads)} &&
                  physical_head_request[298]===(row==184 && beat==11) &&
                  physical_head_request[265:264]===2'(beat/4) &&
                  physical_head_request[263:256]===score_masks[pred_beats],"mapped classifier score identity");
            for(int lane=0;lane<8;lane++) if(score_masks[pred_beats][lane]) begin
                check(physical_head_request[32*lane+:32]===score_gold[pred_beats*8+lane],
                      "mapped classifier trained score");
                count++;
            end
            pred_beats<=pred_beats+1;
            pred_values<=pred_values+count;
        end
        if (physical_head_request[392] && physical_head_response[70]) begin
            int inner,recent;
            inner=0;
            recent=0;
            for(int r=0;r<185;r++) begin
                inner+=int'(region_counts[(pred_heads*185+r)*2]);
                recent+=int'(region_counts[(pred_heads*185+r)*2+1]);
            end
            check(!physical_head_response[69] && physical_head_response[67:36]==={TAG[31:5],5'(pred_heads)} &&
                  physical_head_request[399:395]===5'(pred_heads%20) &&
                  physical_head_response[35:18]===18'(inner) && physical_head_response[17:0]===18'(recent) &&
                  physical_head_response[68]===row_config[0][pred_heads] && !memory_rsp_valid,
                  "mapped classifier trained result");
            pred_heads<=pred_heads+1;
        end
