// A failed beat in the first 16-beat operand read must drain before any flush.
int owner_edges = 0, fabric_edges = 0, low_cycles = 0;
int error_beats = 0, last_cycle = -1;
bit fault_case_finished = 0;

always @(negedge dut.projection.tensor.sequencer.rst_n)
    if (rst_n && jobs > 0 && !fault_case_finished) begin
        check(last_cycle >= 0, "sequencer reset before accepted last beat");
        owner_edges++;
    end

always @(negedge physical_drive.rst_n)
    if (rst_n && jobs > 0 && !fault_case_finished) begin
        check(last_cycle >= 0, "physical reset before accepted last beat");
        fabric_edges++;
    end

always @(posedge clk) if (rst_n && !fault_case_finished) begin
    check(cycles < 4000, "fault completion timeout");
    check({cache_write_valid, frame_ready, committed_valid, row_ready, row_done_valid,
           fabric_request.cmd_valid, dut.projection.tensor_out_valid} === '0,
          "fault cannot publish results or dispatch computation");
    if (operand_req_valid && operand_req_ready)
        check(headers == 0 && operand_req_address === ACT && operand_req_length === 5'd16,
              "only the original 16-beat request may be accepted");
    if (operand_rsp_valid && operand_rsp_ready) begin
        check(headers == 1 && operand_beats < 16 && operand_rsp_last === (operand_beats == 15) &&
              operand_rsp_error === (operand_beats == 2), "error on beat three, last on beat sixteen");
        if (operand_rsp_error) error_beats++;
        if (operand_rsp_last) last_cycle = cycles;
    end
    if (jobs > 0) begin
        if (last_cycle >= 0 && cycles > last_cycle && cycles <= last_cycle + 2) begin
            check({dut.projection.tensor.sequencer.rst_n, physical_drive.rst_n} === 2'b00,
                  "local sequencer and physical fabric held in reset for two clocks");
            low_cycles++;
        end else
            check({dut.projection.tensor.sequencer.rst_n, physical_drive.rst_n} === 2'b11,
                  "both reset paths deasserted outside the two-cycle flush");
    end
    if (dut.projection.tensor_done_valid)
        check(last_cycle >= 0 && cycles == last_cycle + 3 && operand_beats == 16 &&
              dut.projection.tensor.done_ready === 1'b1 &&
              dut.projection.tensor_done_error === 1'b1 && dut.projection.tensor_done_tag === TAG,
              "one tagged tensor error follows the two flush clocks");
end

task automatic finish_operand_fault;
    wait (batch_done_valid === 1'b1);
    repeat (3) begin
        @(negedge clk);
        check(batch_done_valid === 1'b1 && batch_done_error === 1'b1 &&
              batch_done_tag === TAG && batch_done_generation === GENERATION &&
              batch_done_ready === 1'b0, "batch error held until acknowledgment");
    end
    batch_done_ready = 1;
    @(negedge clk);
    batch_done_ready = 0;
    check(batch_done_valid === 1'b0 && reset_required === 1'b1 && cfg_ready === 1'b0 &&
          jobs == 1 && terminals == 1 && operand_beats == 16 && error_beats == 1 &&
          owner_edges == 1 && fabric_edges == 1 && low_cycles == 2 &&
          acks == 0 && writes == 0 && raw_values == 0, "failed frame quarantined after one completion");
    fault_case_finished = 1;
    rst_n = 0;
    repeat (3) @(negedge clk);
    rst_n = 1;
    @(negedge clk);
    check({cfg_ready, projection_owned, reset_required, frame_ready, committed_valid, batch_done_valid}
          === 6'b110000, "global reset restores the empty controller");
    $fflush(trace_fd);
    $display("OPERAND_FAULT_PASS beats=%0d errors=%0d flush_clocks=%0d owner_edges=%0d fabric_edges=%0d acks=%0d",
             operand_beats, error_beats, low_cycles, owner_edges, fabric_edges, acks);
    $finish;
endtask
