    // Optional test extension: real trained sign traffic -> the same fabric's
    // merger/table writes -> its five physical Size banks -> grouped K lookup.
    // Run AFTER predictor ownership drains: its backend resets precede this
    // epoch. Never reset the fabric between first merge and last broker K read.
    logic [2047:0] online_sign_words[5764],online_sign_data;
    logic [9:0] online_map_gold[12672],online_sign_counts[22];
    logic [10:0] online_positions[281];
    tri_oracle_merge_range_types::request_t online_merge_req;
    tri_oracle_merge_range_types::response_t online_merge_rsp;
    tri_oracle_token_size_types::request_t online_count_req;
    tri_oracle_token_size_types::response_t online_count_rsp;
    logic online_start_frame=0,online_configure_merge=0,online_offer_sign=0,online_accept_merge_done=0;
    logic online_prepare=0,online_prepare_ready,online_lookup_done,online_lookup_error;
    logic online_query_valid,online_size_ready;
    logic [9:0] online_query_position;
    logic [3:0][8:0] online_size_index;
    logic [3:0][9:0] online_selected_size;
    logic [8:0] online_scan_slot=0;
    logic online_sizes_ready=0,online_epoch_started=0;
    integer online_signs=0,online_maps=0,online_layer=0;
    integer online_frame_acks=0,online_merge_acks=0,online_native_queries=0;
    integer online_native_counts=0,online_native_sum=0;
    integer online_k_requests=0,online_k_responses=0;
    string online_merge_directory,online_causal_directory;

    always_comb begin
        online_merge_req='0;
        online_merge_req.cfg_valid=online_configure_merge;
        online_merge_req.cfg_new_image=(online_layer==0);
        online_merge_req.threshold=12'd1536;
        online_merge_req.sign_valid=online_offer_sign;
        online_merge_req.map_ready=online_count_rsp.map_ready;
        online_merge_req.done_ready=online_accept_merge_done;
        online_count_req='0;
        online_count_req.frame_valid=online_start_frame;
        online_count_req.map_valid=online_merge_rsp.map_valid;
        online_count_req.map_origin=online_merge_rsp.map_origin;
        online_count_req.map_last=online_merge_rsp.map_last;
        online_count_req.query_valid=online_query_valid;
        online_count_req.query_position=online_query_position;
        online_count_req.out_ready=online_size_ready;
        // Absolute compact tensor_req_key: the broker already applies sparse
        // scheduling, so the grouped cache must NOT apply streaming remapping.
        online_size_index='0;
        online_size_index[0]=online_sizes_ready ? a_req_key[8:0] : online_scan_slot;
    end

    tri_oracle_grouped_token_sizes online_lookup (
        .clk,.rst_n,.prepare_valid(online_prepare),.prepare_ready(online_prepare_ready),
        .first_position(online_positions[280]),.image_start(10'd5),
        .first_visible(10'd281),.second_visible(10'd0),
        .active_rows(4'b0001),.streaming_rows(4'b0000),
        .done(online_lookup_done),.error(online_lookup_error),.done_ready(1'b0),
        .native_query_valid(online_query_valid),.native_query_ready(online_count_rsp.query_ready),
        .native_query_position(online_query_position),.native_size_valid(online_count_rsp.out_valid),
        .native_size_ready(online_size_ready),.native_size_count(online_count_rsp.out_count),
        .native_size_last(online_count_rsp.out_last),.native_error(online_count_rsp.error),
        .size_index(online_size_index),.selected_size(online_selected_size)
    );
    task automatic online_require(input logic ok,input string message);
        if(ok!==1'b1)$fatal(1,"PREDICTED_ONLINE_SIZE_FAIL layer=%0d maps=%0d %s",online_layer,online_maps,message);
    endtask

    always @(posedge clk)if(rst_n && online_epoch_started)begin
        online_require(context_phase===1'b1 && physical_bus.rst_n===1'b1,
                       "fabric owner/reset changed during online Size epoch");
        online_require(online_count_rsp.error===1'b0,"native Size coordinator fault");
        if(online_start_frame && online_count_rsp.frame_ready)online_frame_acks++;
        if(online_configure_merge && online_merge_rsp.cfg_ready)online_merge_acks++;
        if(online_merge_rsp.map_valid && online_merge_req.map_ready)begin
            online_require(online_maps<11520 &&
                online_merge_rsp.map_index===10'(online_maps%576) &&
                online_merge_rsp.map_origin===online_map_gold[online_maps] &&
                online_merge_rsp.map_last===(online_maps%576==575),"accepted actual map differs");
            online_maps++;
        end
        if(online_query_valid && online_count_rsp.query_ready)begin
            online_require(online_query_position===10'd575,"wrong original-axis native query");
            online_native_queries++;
        end
        if(online_count_rsp.out_valid && online_size_ready)begin
            online_require(!$isunknown({online_count_rsp.out_count,online_count_rsp.out_last}) &&
                online_count_rsp.out_count>0 && online_native_counts<241 &&
                online_count_rsp.out_last===(online_native_counts==240),"native count output");
            online_native_counts++;
            online_native_sum+=int'(online_count_rsp.out_count);
        end
        if(a_req_valid && a_req_ready && a_req_kind==1)begin
            online_require(online_sizes_ready===1'b1 && online_lookup_done===1'b1 &&
                online_lookup_error===1'b0 && a_req_key<281 &&
                !$isunknown(online_selected_size[0]) && online_selected_size[0]>0 &&
                online_selected_size[0]===a_sizes[a_req_key],"K request not backed by actual grouped lookup");
            online_k_requests++;
            $display("PREDICTED_ONLINE_K_SIZE_REQUEST head=%0d key=%0d size=%0d",a_req_head,a_req_key,online_selected_size[0]);
        end
        if(a_rsp_valid && a_rsp_ready && a_rsp_kind==1)begin
            online_require(online_lookup_done===1'b1 && online_lookup_error===1'b0 &&
                a_rsp_size===a_sizes[a_rsp_key] && a_rsp_size>0,"accepted K Size response differs");
            online_k_responses++;
            $display("PREDICTED_ONLINE_K_SIZE_RESPONSE head=%0d key=%0d size=%0d",a_rsp_head,a_rsp_key,a_rsp_size);
        end
    end

    task automatic run_predicted_online_sizes;
        integer nonunit;
        online_require(mask_valid===1'b1 && mask_error===1'b0 &&
            !reading && !tensor_out_valid && !tensor_done_valid,"predictor did not drain");
        // The existing caller has switched to the constant global-reset owner.
        // Keep broker cfg/mask retirement fenced until the actual lookup ends.
        @(negedge clk);online_epoch_started=1;
        for(online_layer=0;online_layer<20;online_layer++)begin
            online_start_frame=1;
            do @(posedge clk);while(!online_count_rsp.frame_ready);
            @(negedge clk);online_start_frame=0;online_configure_merge=1;
            do @(posedge clk);while(!online_merge_rsp.cfg_ready);
            @(negedge clk);online_configure_merge=0;
            repeat(online_sign_counts[online_layer])begin
                online_require(online_signs<5283 && !$isunknown(online_sign_words[online_signs]),"trained sign input");
                online_offer_sign=1;online_sign_data=online_sign_words[online_signs];
                do @(posedge clk);while(!online_merge_rsp.sign_ready);
                @(negedge clk);online_signs++;
            end
            online_offer_sign=0;
            while(!online_merge_rsp.done_valid)@(negedge clk);
            online_require(online_merge_rsp.done_error===1'b0 && online_maps==(online_layer+1)*576,
                "incomplete actual merger frame");
            online_accept_merge_done=1;@(negedge clk);online_accept_merge_done=0;
        end
        online_require(online_signs==5283 && online_maps==11520 &&
            online_frame_acks==20 && online_merge_acks==20,"missing online frames/signs/maps");
        online_require(online_positions[280]===11'd615,"wrong trained original query position");
        online_prepare=1;
        do @(posedge clk);while(!online_prepare_ready);
        @(negedge clk);online_prepare=0;
        while(!online_lookup_done)@(negedge clk);
        online_require(online_lookup_error===1'b0 && online_native_queries==1 &&
            online_native_counts==241 && online_native_sum==576,"missing actual five-bank count walk");
        nonunit=0;
        for(int slot=0;slot<281;slot++)begin
            online_scan_slot=9'(slot);#1ps;
            online_require(online_selected_size[0]===a_sizes[slot] && online_selected_size[0]>0,
                "actual compact Size lookup differs from comparison");
            if(online_selected_size[0]>1)nonunit++;
        end
        online_require(nonunit==107,"missing trained nonunit Size values");
        @(negedge clk);online_sizes_ready=1;
        $display("PREDICTED_ONLINE_SIZE_READY layers=20 signs=5283 maps=11520 query=280 original_position=615 image_counts=241 image_sum=576 lookups=281 nonunit=107");
    endtask
    task automatic check_predicted_online_sizes;
        online_require(online_k_requests==4435 && online_k_responses==4435 &&
            online_lookup_done===1'b1 && online_lookup_error===1'b0 &&
            online_native_queries==1 && online_native_counts==241,"final owned hardware Size coverage");
        $display("PREDICTED_ONLINE_SIZE_SPOOL_PASS layers=20 signs=5283 maps=11520 query=280 visible=281 hardware_K_sizes=4435 probabilities=4435 raw_lanes=2048 codes=2048");
    endtask
    initial begin
        if(!$value$plusargs("MERGE_SOURCE=%s",online_merge_directory) ||
           !$value$plusargs("CAUSAL_FIXTURE=%s",online_causal_directory))
            $fatal(1,"PREDICTED_ONLINE_SIZE_INPUTS_REQUIRED");
        $readmemh({online_merge_directory,"/signs.hex"},online_sign_words);
        $readmemh({online_merge_directory,"/map.hex"},online_map_gold);
        $readmemh({online_merge_directory,"/sign_counts.hex"},online_sign_counts);
        $readmemh({online_causal_directory,"/positions.hex"},online_positions);
    end
