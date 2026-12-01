// Opt-in fixture for the production mixed row. The memory peer connects only
// to its public scalar port. Hierarchical signals below are observations.
localparam logic [31:0] TARGET_TAG=32'h50540000;
localparam logic [15:0] TARGET_EPOCH=16'h42f2;
logic mixed_cfg_valid=0,mixed_cfg_ready,mixed_active,descriptor_live=0;
logic [8:0] mixed_acks;
logic [9:0] mixed_rank,mixed_root;
logic [63:0] mixed_meta,mixed_eps;
logic signed [7:0] mixed_unit;
logic mixed_meta_ack;
int accepted_text_rows=0;
tri_oracle_attention_raw_row_types_v1::job_t job,offered_job;
wire [31:0] expected_done_tag=TARGET_TAG+(query==0 ? 32'd241 : 32'(query));
wire [15:0] expected_done_epoch=TARGET_EPOCH;
always_comb begin
    job='0;
    job.source_tag=tag;
    job.target_tag_base=TARGET_TAG;
    job.layer=19;
    job.source_epoch=EPOCH;
    job.target_epoch=TARGET_EPOCH;
    job.image_start=5;
    job.row_count=241;
    job.frame_tokens=281;
    job.raw_rank=10'(query);
    job.original_root=sample==0 ? 10'd0 : 10'd581;
    job.O_base=O;
    job.O_bytes=2048;
    job.O_units=units[1];
    job.text_source_base=SRC;
    job.text_source_bytes=64'd281<<14;
    job.text_target_base=DST;
    job.text_target_bytes=64'd281<<13;
    job.text_source_unit=$signed(units[4][9:0]);
    offered_job=descriptor_live ? job : ~job;
end

tri_oracle_attention_output_row_v1 #(.SUPPORT_TEXT(1)) mixed(
    .clk,.rst_n,.cancel(1'b0),.owner_held(1'b1),.cfg_valid(mixed_cfg_valid),.cfg_ready(mixed_cfg_ready),
    .cfg_job(offered_job),.cfg_query(descriptor_live ? query : ~query),
    .cfg_code_base(descriptor_live ? CTX : ~CTX),.cfg_code_bytes(descriptor_live ? 64'd2048 : 64'd0),
    .cfg_weight_base(descriptor_live ? W : ~W),.cfg_weight_bytes(descriptor_live ? 64'd4194304 : 64'd0),
    .cfg_weight_units(descriptor_live ? units[0] : ~units[0]),
    .spool_done_valid(start),.spool_done_ready(start_ready),.spool_done_error(1'b0),.spool_done_tag(tag),
    .spool_done_query(query),.spool_done_epoch(EPOCH),.spool_done_unit($signed(units[2+sample][9:0])),
    .done_valid,.done_ready,.done_error,.done_tag,.done_query,.done_epoch,.done_rank(mixed_rank),.done_root(mixed_root),
    .done_raw_address(done_target_base),.done_metadata_address(mixed_meta),.selected_unit(mixed_unit),
    .selected_epsilon(mixed_eps),.raw_ACK_count(mixed_acks),.metadata_ACK(mixed_meta_ack),
    .memory_owned(),.busy(mixed_active),.fault,.reset_required,.fabric_request,.fabric_response,
    `TEXT_TEST_MEMORY(bus, 1'b1)
);
// The peer uses the actual publisher phase to classify the shared transactions.
assign busy=mixed.raw_selected;
assign done_acks=mixed_acks[7:0];
assign projected_valid=mixed.O_done_valid;
assign projected_ready=mixed.O_done_ready;
assign projected_error=mixed.O_done_error;
assign projected_tag=mixed.O_done_tag;
assign projected_query=mixed.O_done_query;
assign projected_epoch=mixed.O_done_epoch;
assign projected_base=mixed.O_done_base;
assign projected_units=mixed.O_done_units;

task automatic configure_mixed;
    descriptor_live=1;
    mixed_cfg_valid=1;
    do @(posedge clk);while(mixed_cfg_ready!==1'b1);
    @(negedge clk);
    mixed_cfg_valid=0;
    descriptor_live=0;
endtask

always @(posedge clk) if(rst_n)begin
    check(!mixed.publisher.cfg_valid,"text row must never launch the image publisher");
    if(mixed.text_path.publisher.projection_done_valid && mixed.text_path.publisher.projection_done_ready)begin
        check(mixed.saved_text && mixed.projected_query===query &&
              mixed.text_path.publisher.projection_done_code_base===O &&
              mixed.text_path.publisher.projection_done_tag===tag &&
              mixed.text_path.publisher.projection_done_epoch===EPOCH &&
              mixed.text_path.publisher.projection_done_output_units===units[1] &&
              projection_acks==32 && !descriptor_live,"held O receipt enters the production text publisher");
        accepted_text_rows<=accepted_text_rows+1;
    end
    if(done_valid)begin
        check(mixed.saved_text && accepted_text_rows==sample+1 && mixed_acks===9'(text_acks) &&
              mixed_rank===10'(query) && mixed_root===(sample==0 ? 10'd0 : 10'd581) &&
              {mixed_meta,mixed_eps,mixed_unit,mixed_meta_ack}==='0,"text-only public fields");
        if(done_ready)
            $display("MIXED_OUTPUT_ROW query=%0d root=%0d tag=%08h epoch=%04h acks=%0d error=%0d",query,
                     mixed_root,done_tag,done_epoch,mixed_acks,done_error);
    end
end
