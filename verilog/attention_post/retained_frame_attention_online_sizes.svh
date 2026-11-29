  // Feed the same accepted layer map to the physical size banks and the
  // retained-position resolver. Captured maps are used only at the monitor.
  tri_oracle_merge_range_types::request_t live_merge_request;
  tri_oracle_merge_range_types::response_t live_merge_response;
  tri_oracle_token_size_types::request_t live_count_request;
  tri_oracle_token_size_types::response_t live_count_response;
  logic [2047:0] live_signs[5764], live_sign_data;
  logic [9:0] live_map_gold[12672], live_sign_counts[22];
  logic live_new=0,live_cfg=0,live_sign_valid=0,live_accept=0,live_capture=0;
  logic live_descriptor=0,live_descriptor_ready,live_map_ready,live_frame_valid,live_map_error;
  logic live_prepare=0,live_prepare_ready,live_prepared,live_prepare_error,live_release=0,live_release_ready;
  logic live_query_valid,live_count_ready;
  logic [9:0] live_native_position;
  logic [10:0] live_position;
  integer live_layer=0,live_sign_index=0,live_maps=0,live_final_maps=0,live_responses=0;
  string live_directory;
  always_comb begin
    live_merge_request='0;
    live_merge_request.cfg_valid=live_cfg; live_merge_request.cfg_new_image=live_layer==0;
    live_merge_request.threshold=12'd1536; live_merge_request.sign_valid=live_sign_valid;
    live_merge_request.map_ready=live_count_response.map_ready && (!live_capture || live_map_ready);
    live_merge_request.done_ready=live_accept;
    live_count_request='0; live_count_request.frame_valid=live_new;
    live_count_request.map_valid=live_merge_response.map_valid && (!live_capture || live_map_ready);
    live_count_request.map_origin=live_merge_response.map_origin; live_count_request.map_last=live_merge_response.map_last;
    live_count_request.query_valid=live_query_valid; live_count_request.query_position=live_native_position;
    live_count_request.out_ready=live_count_ready;
  end
  tri_oracle_retained_row_sizes live_sizes (
    .clk,.rst_n,.cfg_valid(live_descriptor),.cfg_ready(live_descriptor_ready),.cfg_tag(done_tag),
    .cfg_generation(done_generation),.cfg_layer(5'd19),.cfg_epoch(EPOCH),.cfg_frame_tokens(committed_tokens),.cfg_image_start(10'd5),
    .map_valid(live_capture && live_merge_response.map_valid && live_count_response.map_ready),.map_ready(live_map_ready),
    .map_index(live_merge_response.map_index),.map_origin(live_merge_response.map_origin),.map_last(live_merge_response.map_last),
    .frame_valid(live_frame_valid),.map_error(live_map_error),
    .prepare_valid(live_prepare),.prepare_ready(live_prepare_ready),.prepare_tag(TAG),.prepare_generation(GENERATION),
    .prepare_layer(5'd19),.prepare_epoch(EPOCH),.prepare_query(16'(active_rank)),
    .prepared(live_prepared),.prepared_error(live_prepare_error),.prepared_position(live_position),
    .release_valid(live_release),.release_ready(live_release_ready),
    .native_query_valid(live_query_valid),.native_query_ready(live_count_response.query_ready),
    .native_query_position(live_native_position),.native_size_valid(live_count_response.out_valid),
    .native_size_ready(live_count_ready),.native_size_count(live_count_response.out_count),
    .native_size_last(live_count_response.out_last),.native_error(live_count_response.error),
    .size_req_valid(size_req_valid),.size_req_ready(size_req_ready),.size_req_tag(size_req_tag),
    .size_req_generation(size_req_generation),.size_req_layer(size_req_layer),.size_req_epoch(size_req_epoch),
    .size_req_query(size_req_query),.size_req_position(size_req_position),.size_req_slot(size_req_slot),
    .size_rsp_valid(size_rsp_valid),.size_rsp_ready(size_rsp_ready),.size_rsp_error(size_rsp_error),
    .size_rsp_tag(size_rsp_tag),.size_rsp_generation(size_rsp_generation),.size_rsp_layer(size_rsp_layer),
    .size_rsp_epoch(size_rsp_epoch),.size_rsp_query(size_rsp_query),.size_rsp_position(size_rsp_position),
    .size_rsp_slot(size_rsp_slot),.size_rsp_size(size_rsp_size)
  );
  always @(posedge clk) if(rst_n) begin
    if(live_merge_response.map_valid && live_merge_request.map_ready) begin
      check(live_maps<11520 && live_merge_response.map_index===10'(live_maps%576) &&
            live_merge_response.map_origin===live_map_gold[live_maps] &&
            live_merge_response.map_last===(live_maps%576==575),"cumulative online map output");
      live_maps<=live_maps+1;
      if(live_capture) live_final_maps<=live_final_maps+1;
    end
    if(size_rsp_valid && size_rsp_ready) begin
      check(!size_rsp_error && size_rsp_slot<=active_rank && size_rsp_query===16'(active_rank) &&
            size_rsp_position===positions[active_rank] && size_rsp_tag===TAG && size_rsp_generation===GENERATION &&
            size_rsp_layer===5'd19 && size_rsp_epoch===EPOCH &&
            size_rsp_size===causal_sizes[active_rank*(active_rank+1)/2+int'(size_rsp_slot)],"consumed physical causal size");
      live_responses<=live_responses+1;
      if(size_rsp_size>1) nonunit_sizes<=nonunit_sizes+1;
    end
    if(size_req_valid && size_req_ready) size_reads<=size_reads+1;
  end
  task automatic build_live_sizes;
    check(frame_complete && !fault_mode,"live size generation requires complete captured cache");
    if(!$value$plusargs("MERGE_SOURCE=%s",live_directory)) $fatal(1,"Missing trained sign/map source");
    $readmemh({live_directory,"/signs.hex"},live_signs);
    $readmemh({live_directory,"/sign_counts.hex"},live_sign_counts);
    $readmemh({live_directory,"/map.hex"},live_map_gold);
    for(live_layer=0;live_layer<20;live_layer++) begin
      if(live_layer==19) begin
        @(negedge clk); live_descriptor=1;
        do @(posedge clk); while(!live_descriptor_ready);
        @(negedge clk); live_descriptor=0; live_capture=1;
      end
      @(negedge clk); live_new=1;
      do @(posedge clk); while(!live_count_response.frame_ready);
      @(negedge clk); live_new=0; live_cfg=1;
      do @(posedge clk); while(!live_merge_response.cfg_ready);
      @(negedge clk); live_cfg=0;
      repeat(live_sign_counts[live_layer]) begin
        live_sign_valid=1; live_sign_data=live_signs[live_sign_index];
        do @(posedge clk); while(!live_merge_response.sign_ready);
        @(negedge clk); live_sign_index++;
      end
      live_sign_valid=0;
      while(!live_merge_response.done_valid) @(negedge clk);
      check(!live_merge_response.done_error && live_maps==576*(live_layer+1),"online layer merge completion");
      live_accept=1; @(negedge clk); live_accept=0;
    end
    live_capture=0;
    check(live_frame_valid && !live_map_error && live_maps==11520 && live_final_maps==576 && live_sign_index==5283,
          "missing accepted same-frame merge evidence");
  endtask
  task automatic prepare_live_row;
    @(negedge clk); live_prepare=1;
    do @(posedge clk); while(!live_prepare_ready);
    @(negedge clk); live_prepare=0;
    while(!live_prepared) @(negedge clk);
    check(!live_prepare_error && live_position===positions[active_rank],"resolved hardware original position");
    row_position=live_position; live_responses=0;
  endtask
  task automatic release_live_row;
    check(live_release_ready && live_responses==size_reads,"row-size drain before release");
    $display("LIVE_SIZE_ROW rank=%0d position=%0d maps=%0d sizes=%0d nonunit=%0d",
             active_rank,live_position,live_final_maps,live_responses,nonunit_sizes);
    live_release=1; @(negedge clk); live_release=0;
  endtask
