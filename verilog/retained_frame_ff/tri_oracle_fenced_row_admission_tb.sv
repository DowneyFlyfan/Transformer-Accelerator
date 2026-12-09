`timescale 1ns / 1ps
// Focused protocol test. Seed the registered POST lease and row phase, then
// exercise the real frame source, code writer and feature-store handshakes.
module tri_oracle_fenced_row_admission_tb;
  bit clk;
  logic rst_n, abort_valid, post_epoch_fault;
  always #5 clk = !clk;

  tri_oracle_pre_post_normalizer_frame_next_c_fenced_v1 dut (
      .new_grant_permitted(1'b1), .next_c_request('0), .clk, .rst_n, .abort_valid,
      .cfg_valid('0), .cfg_new_image('0), .cfg_minimum_matches('0), .cfg_tag_base('0),
      .cfg_layer('0), .cfg_epoch('0), .cfg_image_start('0), .cfg_input_rows('0),
      .cfg_raw_frame_base('0), .cfg_raw_frame_bytes('0), .cfg_metadata_base('0),
      .cfg_metadata_bytes('0), .cfg_gamma_base('0), .cfg_gamma_bytes('0),
      .cfg_compact_output_base('0), .cfg_gamma_exponent('0), .read_req_ready('0),
      .read_rsp_valid('0), .read_rsp_last('0), .read_rsp_error('0), .read_rsp_data('0),
      .store_acquire_ready('0), .store_release_ready('0), .store_context_owned(1'b1),
      .store_req_ready('0), .store_rsp_valid('0), .store_rsp_error('0), .store_rsp_data('0),
      .next_req_valid('0), .next_req_write('0), .next_rsp_ready('0),
      .next_release_valid('0), .next_req_word('0), .next_req_data('0),
      .vector_req_ready('0), .vector_rsp_valid('0), .vector_rsp_error('0), .done_ready('0),
      .metadata_rebuilt('0), .fabric_merge_response('0), .fabric_size_response('0),
      .fabric_size_out_origin('0), .next_size_request('0), .post_cfg_valid('0),
      .post_cfg_tag_base('0), .post_cfg_raw_frame_base('0), .post_cfg_raw_frame_bytes('0),
      .post_cfg_metadata_base('0), .post_cfg_metadata_bytes('0), .post_cfg_gamma_base('0),
      .post_cfg_gamma_bytes('0), .post_cfg_feature_base('0), .post_cfg_feature_bytes('0),
      .post_cfg_gamma_exponent('0), .post_cfg_bundle_id('0), .post_done_ready('0),
      .feature_req_ready('0), .feature_data_ready('0), .feature_rsp_valid('0),
      .feature_rsp_error('0), .post_epoch_fault
  );

  wire [2:0] ready = {dut.src_row_request_ready, dut.writer_cfg_ready, dut.feature_cfg_ready};
  wire [2:0] valid = {dut.source.row_request_valid, dut.writer.cfg_valid, dut.features.cfg_valid};
  wire [2:0] accepted = {dut.source.demand_fire, dut.writer.cfg_fire, dut.features.cfg_fire};

  task automatic check(input logic condition, input string reason);
    if (condition !== 1'b1)
      $fatal(1, "%s at %0t phase=%0d ready=%b valid=%b accepted=%b fault=%b",
             reason, $time, dut.phase, ready, valid, accepted, post_epoch_fault);
  endtask

  // Only use on clocked registers. Release before observing or clocking the DUT.
`define SEED(regpath,value) force regpath = value; release regpath;

  task automatic seed_row(input bit at_ack);
    @(negedge clk);
    rst_n = 0;
    abort_valid = 0;
    repeat (2) @(posedge clk);
    @(negedge clk);
    rst_n = 1;
    // The post-normalizer frame test supplies these non-overlapping regions.
    // The original-root identity differs from the dense writer rank.
    `SEED(dut.post_reserved, 1'b1)
    `SEED(dut.saved_post_tag_base, 32'h504f0000)
    `SEED(dut.saved_kept_rows, 10'd1)
    `SEED(dut.saved_epoch, 16'd1)
    `SEED(dut.post_root, 10'd17)
    `SEED(dut.saved_code_base, 64'h20000000)
    `SEED(dut.saved_code_bytes, 64'd2048)
    `SEED(dut.saved_immutable_base, 64'h30000000)
    `SEED(dut.saved_immutable_bytes, 64'd8192)
    `SEED(dut.saved_feature_base, 64'h40000000)
    `SEED(dut.saved_feature_bytes, 64'd768)
    `SEED(dut.source.state, dut.source.AwaitDemand)
    `SEED(dut.source.frame_active, 1'b1)
    `SEED(dut.source.saved_input_rows, 10'd1)
    `SEED(dut.source.saved_tag_base, 32'h504f0000)
    `SEED(dut.source.saved_epoch, 16'd1)
    if (at_ack) begin
      `SEED(dut.phase, dut.RowAcknowledge)
      `SEED(dut.source.accepted_rows, 10'd1)
      `SEED(dut.source.completed_rows, 10'd1)
    end else begin
      `SEED(dut.phase, dut.RowAdmit)
    end
  endtask

  task automatic check_stall(input logic [2:0] expected_ready);
    #1;
    check(ready === expected_ready, "stall must isolate the selected client");
    repeat (2) begin
      @(posedge clk);
      check(dut.phase == dut.RowAdmit && !post_epoch_fault, "stalled admission changed phase/fault");
      check(valid == 0 && accepted == 0, "partial or premature row admission");
      @(negedge clk);
    end
  endtask

  task automatic exercise_row;
    seed_row(0);
    `SEED(dut.source.state, dut.source.Idle)
    check_stall(3'b011);
    `SEED(dut.source.state, dut.source.AwaitDemand)
    `SEED(dut.writer.state, dut.writer.Receive)
    check_stall(3'b101);
    `SEED(dut.writer.state, dut.writer.Idle)
    `SEED(dut.features.state, dut.features.Collect)
    check_stall(3'b110);
    `SEED(dut.features.state, dut.features.Idle)
    #1;
    check(ready == 3'b111 && valid == 3'b111 && accepted == 3'b111 && !post_epoch_fault,
          "row must admit all three clients together");
    check(dut.writer.cfg_original_root == 17 && dut.features.cfg_original_root == 17 &&
          dut.source.row_request_original_root == 17 && dut.source.row_request_input_rank == 0 &&
          dut.writer.cfg_kept_rank == 0 && dut.features.cfg_kept_rank == 0 &&
          dut.writer.cfg_tag == 32'h504f0000 && dut.features.cfg_tag == dut.writer.cfg_tag &&
          dut.source.row_request_tag == dut.writer.cfg_tag, "row identity disagrees across clients");
    check(!dut.writer.idle && !dut.features.idle, "clients must mask idle during configuration");
    @(posedge clk);
    check(accepted == 3'b111, "missing handshake on the sampling edge");
    #1;
    check(dut.phase == dut.RowWait && valid == 0 && accepted == 0 && !post_epoch_fault &&
          dut.source.accepted_rows == 1 && dut.writer.active && dut.features.active,
          "real clients did not consume exactly one row");
    @(posedge clk);
    check(accepted == 0 && dut.source.accepted_rows == 1, "duplicate row admission");
  endtask

  task automatic exercise_abort;
    seed_row(0);
    #1;
    check(accepted == 3'b111 && !post_epoch_fault, "abort precondition");
    abort_valid = 1;
    // Keep the candidate-ready inputs high to isolate the controller fault gate.
    force dut.source.row_request_ready = 1'b1;
    force dut.writer.cfg_ready = 1'b1;
    force dut.features.cfg_ready = 1'b1;
    #1;
    check(ready == 3'b111 && valid == 0 && accepted == 0 && post_epoch_fault,
          "same-cycle abort admitted the row");
    @(posedge clk);
    #1;
    check(dut.phase == dut.FaultLock && dut.post_fault_latched && dut.source.accepted_rows == 0,
          "abort did not leave the row unconsumed and locked");
    release dut.source.row_request_ready;
    release dut.writer.cfg_ready;
    release dut.features.cfg_ready;
  endtask

  task automatic exercise_ack(input bit bad_accepted, input bit bad_completed);
    seed_row(1);
    if (bad_accepted) begin
      `SEED(dut.source.accepted_rows, 10'd0)
    end
    if (bad_completed) begin
      `SEED(dut.source.completed_rows, 10'd0)
    end
    // Preserve count diagnostics until the feature writer has returned idle.
    `SEED(dut.features.state, dut.features.Collect)
    #1;
    check(dut.writer_idle && !dut.feature_idle && dut.source_row_quiet &&
          !post_epoch_fault && valid == 0, "acknowledgment checked nonquiescent peers");
    @(posedge clk);
    #1;
    check(dut.phase == dut.RowAcknowledge && !dut.post_fault_latched, "stalled ack advanced");
    @(negedge clk);
    `SEED(dut.features.state, dut.features.Idle)
    #1;
    check(dut.writer_idle && dut.feature_idle && dut.source_row_quiet && valid == 0,
          "acknowledgment fixture did not settle");
    check(post_epoch_fault == (bad_accepted || bad_completed) && !dut.post_fault_latched,
          "immediate acknowledge count comparison");
    @(posedge clk);
    #1;
    if (bad_accepted || bad_completed)
      check(dut.phase == dut.FaultLock && dut.post_fault_latched, "count fault did not latch");
    else
      check(dut.phase == dut.RetirePost && !post_epoch_fault, "matching final row did not retire");
  endtask

  initial begin
    rst_n = 0;
    abort_valid = 0;
    exercise_row();
    exercise_abort();
    exercise_ack(1, 0);
    exercise_ack(0, 1);
    exercise_ack(0, 0);
    $display("FENCED_ROW_ADMISSION_PASS stalls=3 atomic_rows=1 abort=1 count_faults=2 matching_ack=1");
    $finish;
  end

  initial #2000 $fatal(1, "fenced row regression timeout");
`undef SEED
endmodule
