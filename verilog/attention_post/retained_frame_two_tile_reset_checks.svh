// Include in the trained-frame bench when replaying its first projection group.
int tile_starts = 0;
int tile_completions = 0;

always @(negedge dut.projection.tensor.sequencer.rst_n or negedge physical_drive.rst_n)
    if (rst_n && jobs > 0 && !reset_required)
        $fatal(1, "Unexpected projection reset at cycle %0d", cycles);

always @(posedge clk) if (rst_n) begin
    if (dut.projection.tensor.sequencer.in_valid && dut.projection.tensor.sequencer.in_ready) begin
        check(dut.projection.tensor.sequencer.in_accumulate === (tile_starts == 1) &&
              dut.projection.tensor.sequencer.in_publish === (tile_starts == 1),
              "accumulate and publish only the second feature tile");
        tile_starts++;
    end
    if (dut.projection.tensor.sequencer.done_valid && dut.projection.tensor.sequencer.done_ready) begin
        check(dut.projection.tensor.sequencer.done_error === 1'b0, "successful tile completion");
        tile_completions++;
    end
    if (acks == 32 && terminals == 1) begin
        // The next descriptor may already have been accepted while the prior writes drain.
        $display("TWO_TILE_COUNTS starts=%0d done=%0d descriptors=%0d dots=%0d writes=%0d commands=%0d headers=%0d",
                 tile_starts, tile_completions, jobs, raw_values, writes, commands, headers);
        check(tile_starts == 2 && tile_completions == 2 &&
              raw_values == 2048 && writes == 32 && commands == 1024 && headers == 2304,
              "both trained tiles, checked dot products, commands, vectors and headers");
        $fflush(trace_fd);
        $display("TWO_TILE_RESET_PASS tiles=%0d dots=%0d acks=%0d commands=%0d headers=%0d",
                 tile_completions, raw_values, acks, commands, headers);
        $finish;
    end
end
