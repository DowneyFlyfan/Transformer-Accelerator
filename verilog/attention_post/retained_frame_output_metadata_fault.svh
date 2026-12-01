// Fail only the final metadata write response. Earlier RAW and metadata ACKs
// use the normal peer and remain part of the accepted output stream.
int failed_metadata_responses=0,good_raw_before_fault=0;
wire [9:0] fault_rank=10'(row_query)-row_post_job.image_start;
wire [63:0] fault_raw_base=row_post_job.target_raw_base+64'(row_query)*8192;
wire [63:0] fault_meta_base=row_post_job.target_metadata_base+64'(fault_rank)*16;
wire metadata_write_error=post_owned && rows_checked+1==requested_rows && post_reply &&
                          ack_delay==0 && post_wbase==fault_meta_base;

always @(posedge clk) if(rst_n && rows_checked+1==requested_rows && post_owned &&
                         wr_rsp_valid && wr_rsp_ready)begin
    if(wr_error)begin
        check(metadata_write_error && failed_metadata_responses==0 && good_raw_before_fault==128 &&
              post_wlen==2,"inject one rejected metadata response after 128 accepted RAW lines");
        failed_metadata_responses<=failed_metadata_responses+1;
    end else if(post_wbase>=fault_raw_base && post_wbase<fault_raw_base+8192)begin
        check(post_wbase===fault_raw_base+64'(good_raw_before_fault)*64 && post_wlen==8,
              "one ordered RAW write response per complete line before metadata failure");
        good_raw_before_fault<=good_raw_before_fault+1;
    end
end

task automatic finish_metadata_fault;
    int limit;
    logic [31:0] expected_tag;
    logic [15:0] expected_query,expected_epoch;
    logic [9:0] expected_rank,expected_root;
    do @(negedge clk);while(rows_started==rows_checked);
    row_valid=0;
    expected_rank=fault_rank;expected_root=10'(row_query_position)-row_post_job.image_start;
    expected_query=row_query;expected_epoch=row_post_job.target_epoch;
    expected_tag=row_post_job.target_tag_base+32'(expected_rank);
    wait(failed_metadata_responses==1);
    for(limit=0;limit<32 && row_done_valid!==1'b1;limit++)@(negedge clk);
    repeat(4)begin
        @(negedge clk);
        check(row_done_valid && row_done_error && error_code===8'h84 && reset_required && post_owned &&
              row_done_tag===expected_tag && row_done_query===expected_query && row_done_epoch===expected_epoch &&
              post_done_rank===expected_rank && post_done_root===expected_root && post_raw_acks===9'd128 &&
              !post_metadata_ack && !retire_request_ready && !cfg_ready && !row_ready,
              "metadata error holds the current tagged, unpublished terminal under backpressure");
    end
    check_row();
    row_done_ready=1;@(negedge clk);row_done_ready=0;
    retire_request=1;cfg_valid=1;row_valid=1;
    repeat(4)begin
        @(posedge clk);
        check(!row_done_valid && reset_required && !retire_request_ready && !cfg_ready && !row_ready &&
              !cache_write_valid && !memory_read_valid && !wr_req_valid && !wr_data_valid && !rd_req_valid &&
              !physical_drive.cmd_valid && !physical_drive.load_valid && retire_acks==0,
              "failed publication blocks new work and retirement until coupled reset");
    end
    @(negedge clk);retire_request=0;cfg_valid=0;row_valid=0;rst_n=0;
    repeat(2)@(negedge clk);rst_n=1;
    for(limit=0;limit<32 && cfg_ready!==1'b1;limit++)@(negedge clk);
    check(cfg_ready && !reset_required && !row_done_valid && !committed_valid &&
          !retire_request_ready && !post_owned,"coupled reset restores fresh-frame admission");
    $fclose(post_o_fd);$fclose(post_dot_fd);$fclose(post_raw_fd);$fclose(post_meta_fd);
    $fclose(trace_fd);$fclose(code_fd);
    $display("RETAINED_METADATA_FAULT_PASS query=%0d rank=%0d root=%0d raw_acks=%0d errors=%0d metadata_ack=0 recovered=1",
             expected_query,expected_rank,expected_root,good_raw_before_fault,failed_metadata_responses);
    $finish;
endtask
