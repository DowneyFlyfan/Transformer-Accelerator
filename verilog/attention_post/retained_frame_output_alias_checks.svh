// Between two good rows, corrupt only the attempted output allocation and tag.
// The current configuration pins deliberately disagree with the leased address.
bit alias_probe=0;
tri_oracle_attention_raw_row_types_v1::job_t probed_row_job;
always_comb begin
    probed_row_job=row_post_job;
    if(alias_probe)begin
        probed_row_job.O_base=CACHE;
        probed_row_job.target_tag_base=row_post_job.target_tag_base ^ 32'h10000000;
    end
end

task automatic probe_cache_alias;
    logic [31:0] expected_tag;
    logic [15:0] expected_query,expected_epoch;
    check(rows_checked==1 && rows_started==1 && committed_valid && frame_ready && !reset_required,
          "a completed good row precedes the cache alias probe");
    @(negedge clk);alias_probe=1;row_valid=1;
    @(posedge clk);
    expected_tag=probed_row_job.target_tag_base+32'(row_query)-32'(probed_row_job.image_start);
    expected_query=row_query;expected_epoch=probed_row_job.target_epoch;
    check(row_ready && row_cfg_error && dut.cfg_cache_base!=CACHE &&
          probed_row_job.O_base==CACHE && !dut.frame.row_valid && !dut.output_row.cfg_valid,
          "reject an O write to the held cache before either child accepts it");
    @(negedge clk);row_valid=0;alias_probe=0;
    repeat(4)begin
        @(posedge clk);
        check(row_done_valid && row_done_error && error_code===8'h80 && row_done_tag===expected_tag &&
              row_done_query===expected_query && row_done_epoch===expected_epoch &&
              {post_done_rank,post_done_root,post_raw_address,post_metadata_address,
               post_unit,post_epsilon,post_raw_acks,post_metadata_ack}==='0,
              "held rejection has a fresh identity and no previous publication receipt");
        check(!reset_required && frame_ready && committed_valid && !post_owned && !row_ready &&
              !retire_request_ready && !cache_write_valid && !memory_read_valid && !size_req_valid &&
              !wr_req_valid && !wr_data_valid && !rd_req_valid && !physical_drive.cmd_valid &&
              !physical_drive.load_valid,"rejected row produces no traffic and keeps the original frame");
    end
    @(negedge clk);row_done_ready=1;
    @(posedge clk);check(row_done_valid && row_done_error,"consume exactly one cache-alias rejection");
    @(negedge clk);row_done_ready=0;
    check(!row_done_valid && !reset_required && frame_ready && committed_valid && rows_started==1,
          "a valid second row may use the same frame");
    $display("RETAINED_CACHE_ALIAS_REJECT query=%0d tag=%08h raw_acks=0 metadata_ack=0",expected_query,expected_tag);
endtask
