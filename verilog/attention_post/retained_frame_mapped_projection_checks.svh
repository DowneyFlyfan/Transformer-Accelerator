        // Optimized descriptor constants disappear from the exported netlist.
        // Observe accepted jobs and compare every live fabric word consumed by the producer.
        if (dut.projection.tensor_cfg_valid && dut.projection.tensor_cfg_ready) begin
            ordinal=jobs-first_job;
            check(projection_owned && ordinal inside {[0:19]} && dut.projection.tensor_cfg_tag===TAG &&
                  dut.projection.tensor_cfg_tokens===5'(tokens),"mapped projection descriptor");
            tensor_token<=0;
            jobs<=jobs+1;
        end
        if (dut.projection.tensor_out_valid && dut.projection.tensor_out_ready) begin
            check(projection_owned && dut.projection.tensor_out_tag===TAG &&
                  dut.projection.tensor_out_token===4'(tensor_token) &&
                  dut.projection.tensor_out_last===(tensor_token==tokens-1),"mapped tensor response");
            for(int lane=0;lane<128;lane++) begin
                head=(jobs-first_job-1)*2+lane/64;
                check(dut.projection.projection_cache.tensor_out_data[lane*32+:32]===
                      raw[head*SLOTS+first+tensor_token][(lane%64)*32+:32],
                      $sformatf("mapped projection dot head=%0d slot=%0d lane=%0d",head,first+tensor_token,lane%64));
            end
            tensor_token<=tensor_token+1;
            raw_values<=raw_values+128;
        end
        if (dut.projection.tensor_done_valid && dut.projection.tensor.done_ready) begin
            check(!dut.projection.tensor_done_error && dut.projection.tensor_done_tag===TAG &&
                  tensor_token==tokens && operand_left==0,"mapped tensor terminal");
            terminals<=terminals+1;
        end
