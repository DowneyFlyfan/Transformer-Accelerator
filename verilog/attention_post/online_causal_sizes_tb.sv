`timescale 1ns/1ps
`default_nettype none
// Trained sign inputs -> shared local merge/table/count banks -> grouped K
// lookup -> real key reader -> real proportional normalizer on that same fabric.
// Captured keys and precomputed dot scores bound this component test.
module tri_oracle_online_causal_sizes_tb;
    logic clk=0, rst_n=0;
    always #5 clk=~clk;
    logic [2047:0] sign_words[5764], sign_data;
    logic [9:0] origin_gold[12672], signs_per_layer[22], size_gold[39621];
    logic [10:0] position[281];
    logic [31:0] score_probability[432];
    logic [511:0] key_words[1124];
    string merge_dir, causal_dir, key_path;
    integer signs=0, maps=0, checked_sizes=0, nonunit=0, taken_sizes=0, probabilities=0;
    integer rank=0, layer=0;
    logic start_frame=0, configure_merge=0, offer_sign=0, accept_merge_done=0;
    logic prepare_valid=0, prepare_ready, done, error, done_ready=0;
    logic native_query_valid, native_size_ready;
    logic [9:0] native_query_position;
    logic [3:0][8:0] size_index;
    logic [3:0][9:0] selected_size;
    logic [8:0] scan_slot=0;
    logic exercising_reader=0;
    tri_oracle_merge_range_types::request_t merge_req;
    tri_oracle_merge_range_types::response_t merge_rsp;
    tri_oracle_token_size_types::request_t count_req;
    tri_oracle_token_size_types::response_t count_rsp;
    tri_oracle_wac_softmax_types::request_t norm_req;
    tri_oracle_wac_softmax_types::response_t norm_rsp;
    logic norm_cfg=0, norm_out_ready=0;
    logic signed [15:0] offered_score;
    localparam logic [31:0] TAG=32'h1900ca51,GEN=32'h00001901;
    localparam logic [15:0] EPOCH=16'h1219;
    logic position_cfg=0, position_cfg_ready, capture_map=0, position_map_ready;
    logic position_frame_valid, position_map_error, position_req=0, position_req_ready;
    logic position_rsp, position_rsp_ready=0, position_error;
    logic [31:0] requested_generation=GEN, scan_generation=GEN;
    logic [15:0] requested_rank=0, response_rank;
    logic service_owns_banks=0, service_query_valid, service_size_ready, service_req_ready, service_error, release_ready;
    logic [9:0] service_query_position, test_slot=0;
    logic [10:0] scan_position=0, response_position;
    logic scan_valid=0, scan_ready=0;
    integer service_lookups=0, rejected_lookups=0;
    logic [10:0] position_result, resolved_position=0;
    integer accepted_position_maps=0, resolved_positions=0;

    always_comb begin
        merge_req='0;
        merge_req.cfg_valid=configure_merge; merge_req.cfg_new_image=(layer==0);
        merge_req.threshold=12'd1536; merge_req.sign_valid=offer_sign;
        merge_req.map_ready=count_rsp.map_ready && (!capture_map || position_map_ready);
        merge_req.done_ready=accept_merge_done;
        count_req='0;
        count_req.frame_valid=start_frame;
        count_req.map_valid=merge_rsp.map_valid && (!capture_map || position_map_ready);
        count_req.map_origin=merge_rsp.map_origin;
        count_req.map_last=merge_rsp.map_last; count_req.query_valid=service_owns_banks ? service_query_valid : native_query_valid;
        count_req.query_position=service_owns_banks ? service_query_position : native_query_position;
        count_req.out_ready=service_owns_banks ? service_size_ready : native_size_ready;
    end

    tri_oracle_compute_fabric #(
        .AGGREGATOR_SIGN_BANK(1),.AGGREGATOR_MERGE_TABLE(1),.LOCAL_TOKEN_SIZES(1),
        .LOCAL_TOKEN_MERGE(1),.CORE_STRIP_PREDICTOR(1),.CORE_HEAD_PREDICTOR(1)
    ) fabric (
        .clk,.rst_n,.load_valid(1'b0),.load_core('0),.load_kind('0),.load_addr('0),
        .load_data('0),.load_row_enable('0),.load_error(),.cmd_valid(1'b0),.cmd_ready(),
        .cmd_clusters('0),.cmd_weight('0),.cmd_mask('0),.cmd_activation('0),.cmd_output('0),
        .cmd_accumulate(1'b0),.cmd_reduce('0),.out_valid(),.out_ready('0),.out_output(),.out_data(),
        .core_score_select('0),.activation_reloaded('0),.merge_sign_data(sign_data),
        .merge_sign_control('0),.merge_sign_counts(),.merge_table_request('0),.merge_table_word(),
        .merge_request(merge_req),.merge_response(merge_rsp),.token_sizes_request(count_req),
        .token_sizes_response(count_rsp),.softmax_request(norm_req),.softmax_response(norm_rsp),
        .strip_rst_n(rst_n),.strip_request('0),.strip_response(),.head_request('0),.head_response()
    );
    tri_oracle_grouped_token_sizes lookup (
        .clk,.rst_n,.prepare_valid,.prepare_ready,.first_position(resolved_position),.image_start(10'd5),
        .first_visible(10'(rank+1)),.second_visible('0),.active_rows(4'b0001),.streaming_rows('0),
        .done,.error,.done_ready,.native_query_valid,.native_query_ready(count_rsp.query_ready),
        .native_query_position,.native_size_valid(count_rsp.out_valid),.native_size_ready,
        .native_size_count(count_rsp.out_count),.native_size_last(count_rsp.out_last),.native_error(count_rsp.error),
        .size_index,.selected_size
    );

    logic tensor_req_valid=0,tensor_req_ready,tensor_rsp_valid,tensor_rsp_ready,tensor_rsp_error;
    logic [9:0] tensor_req_key=0,tensor_rsp_key,tensor_rsp_size,read_slot,size_req_slot;
    logic [15:0] tensor_rsp_query;
    logic [511:0] tensor_rsp_data;
    logic read_valid,read_result_valid=0,read_result_ready,size_req_valid,size_rsp_valid,size_rsp_ready;
    logic [31:0] read_tag,read_generation,size_req_tag,size_req_generation;
    logic [4:0] read_layer,size_req_layer;
    logic [15:0] read_epoch,size_req_epoch;
    logic [5:0] read_head;
    logic [9:0] held_read_slot,held_size_slot,held_size;
    logic [31:0] held_read_tag,held_read_generation,held_size_tag,held_size_generation;
    logic [4:0] held_read_layer,held_size_layer;
    logic [15:0] held_read_epoch,held_size_epoch;
    logic [5:0] held_read_head;
    logic [511:0] held_key_word;
    tri_oracle_retained_row_sizes row_sizes (
        .clk,.rst_n,.cfg_valid(position_cfg),.cfg_ready(position_cfg_ready),
        .cfg_tag(TAG),.cfg_generation(GEN),.cfg_layer(5'd19),.cfg_epoch(EPOCH),
        .cfg_frame_tokens(11'd281),.cfg_image_start(10'd5),
        .map_valid(capture_map && merge_rsp.map_valid && count_rsp.map_ready),.map_ready(position_map_ready),
        .map_index(merge_rsp.map_index),.map_origin(merge_rsp.map_origin),.map_last(merge_rsp.map_last),
        .frame_valid(position_frame_valid),.map_error(position_map_error),
        .prepare_valid(position_req),.prepare_ready(position_req_ready),.prepare_tag(TAG),
        .prepare_generation(requested_generation),.prepare_layer(5'd19),.prepare_epoch(EPOCH),.prepare_query(requested_rank),
        .prepared(position_rsp),.prepared_error(position_error),.prepared_position(position_result),
        .release_valid(position_rsp_ready),.release_ready(release_ready),
        .native_query_valid(service_query_valid),.native_query_ready(count_rsp.query_ready && service_owns_banks),
        .native_query_position(service_query_position),.native_size_valid(count_rsp.out_valid && service_owns_banks),
        .native_size_ready(service_size_ready),.native_size_count(count_rsp.out_count),.native_size_last(count_rsp.out_last),
        .native_error(count_rsp.error),
        .size_req_valid(exercising_reader ? size_req_valid : scan_valid),.size_req_ready(service_req_ready),
        .size_req_tag(exercising_reader ? size_req_tag : TAG),.size_req_generation(exercising_reader ? size_req_generation : scan_generation),
        .size_req_layer(exercising_reader ? size_req_layer : 5'd19),.size_req_epoch(exercising_reader ? size_req_epoch : EPOCH),
        .size_req_query(16'(rank)),.size_req_position(exercising_reader ? resolved_position : scan_position),
        .size_req_slot(exercising_reader ? size_req_slot : test_slot),
        .size_rsp_valid,.size_rsp_ready(exercising_reader ? size_rsp_ready : scan_ready),.size_rsp_error(service_error),
        .size_rsp_tag(held_size_tag),.size_rsp_generation(held_size_generation),.size_rsp_layer(held_size_layer),
        .size_rsp_epoch(held_size_epoch),.size_rsp_query(response_rank),.size_rsp_position(response_position),
        .size_rsp_slot(held_size_slot),.size_rsp_size(held_size)
    );
    tri_oracle_broker_qkv_reader reader (
        .clk,.rst_n,.cancel(1'b0),.busy(),.binding_valid(exercising_reader),.binding_tag(TAG),
        .binding_generation(GEN),.binding_layer(5'd19),.binding_epoch(EPOCH),
        .tensor_req_valid,.tensor_req_ready,.tensor_req_kind(2'd1),.tensor_req_head(5'd6),
        .tensor_req_key,.tensor_req_query(16'(rank)),.tensor_req_epoch(EPOCH),.tensor_req_tag(TAG),
        .tensor_rsp_valid,.tensor_rsp_ready,.tensor_rsp_error,.tensor_rsp_kind(),.tensor_rsp_head(),
        .tensor_rsp_key,.tensor_rsp_query,.tensor_rsp_epoch(),.tensor_rsp_tag(),.tensor_rsp_size,
        .tensor_rsp_value_exponent(),.tensor_rsp_data,
        .read_valid,.read_ready(!read_result_valid),.read_tag,.read_generation,.read_layer,.read_epoch,.read_head,.read_slot,
        .read_result_valid,.read_result_ready,.read_result_error(1'b0),.read_result_tag(held_read_tag),
        .read_result_generation(held_read_generation),.read_result_layer(held_read_layer),
        .read_result_epoch(held_read_epoch),.read_result_head(held_read_head),.read_result_slot(held_read_slot),
        .read_result_unit(9'sd0),.read_result_data(held_key_word),
        .size_req_valid,.size_req_ready(service_req_ready && exercising_reader),.size_req_tag,.size_req_generation,.size_req_layer,
        .size_req_epoch,.size_req_slot,.size_rsp_valid(size_rsp_valid && exercising_reader),.size_rsp_ready,.size_rsp_error(service_error),
        .size_rsp_tag(held_size_tag),.size_rsp_generation(held_size_generation),.size_rsp_layer(held_size_layer),
        .size_rsp_epoch(held_size_epoch),.size_rsp_slot(held_size_slot),.size_rsp_size(held_size)
    );
    always_comb begin
        size_index='0;
        size_index[0]=exercising_reader ? size_req_slot[8:0] : scan_slot;
        norm_req='0;
        norm_req.owner=5'd6; norm_req.cfg_valid=norm_cfg; norm_req.cfg_length=11'(rank+1);
        norm_req.in_valid=tensor_rsp_valid; norm_req.size=tensor_rsp_size;
        norm_req.score=offered_score; norm_req.out_ready=norm_out_ready;
        tensor_rsp_ready=norm_rsp.in_ready;
    end

    task automatic check(input logic ok,input string message);
        if (ok!==1'b1) $fatal(1,"ONLINE_CAUSAL_SIZE_FAIL layer=%0d query=%0d %s",layer,rank,message);
    endtask

    always @(posedge clk) if(rst_n) begin
        if (count_rsp.error) $fatal(1,"native causal table rejected online map or query");
        if (merge_rsp.map_valid && merge_req.map_ready) begin
            check(maps<11520 && merge_rsp.map_index===10'(maps%576) &&
                  merge_rsp.map_origin===origin_gold[maps] && merge_rsp.map_last===(maps%576==575),
                  "actual accepted merger map differs");
            maps<=maps+1;
            if (capture_map) accepted_position_maps<=accepted_position_maps+1;
        end
        if (read_valid && !read_result_valid) begin
            check(read_slot<=rank && read_head===6'd32 && read_tag===TAG && read_generation===GEN &&
                  read_layer===5'd19 && read_epoch===EPOCH,"wrong exposed K cache address");
            held_key_word<=key_words[read_slot]; held_read_tag<=read_tag; held_read_generation<=read_generation;
            held_read_layer<=read_layer; held_read_epoch<=read_epoch; held_read_head<=read_head;
            held_read_slot<=read_slot; read_result_valid<=1;
        end
        if(read_result_valid && read_result_ready) read_result_valid<=0;
        if(exercising_reader && size_req_valid && service_req_ready) begin
            check(done && !error && size_req_slot<=rank && size_req_tag===TAG && size_req_generation===GEN &&
                  size_req_layer===5'd19 && size_req_epoch===EPOCH,"unbound causal Size read");
        end
        if(norm_req.in_valid && norm_rsp.in_ready) begin
            check(!tensor_rsp_error && tensor_rsp_query===16'(rank) && tensor_rsp_key===tensor_req_key &&
                  tensor_rsp_data===key_words[tensor_req_key] &&
                  norm_req.size===size_gold[rank*(rank+1)/2+int'(tensor_req_key)],"wrong live Size at WAC input");
            taken_sizes<=taken_sizes+1;
        end
    end

    task automatic run_merge;
        @(negedge clk); start_frame=1;
        do @(posedge clk); while(!count_rsp.frame_ready);
        @(negedge clk); start_frame=0; configure_merge=1;
        do @(posedge clk); while(!merge_rsp.cfg_ready);
        @(negedge clk); configure_merge=0;
        repeat(signs_per_layer[layer]) begin
            offer_sign=1; sign_data=sign_words[signs];
            do @(posedge clk); while(!merge_rsp.sign_ready);
            @(negedge clk); signs++;
        end
        offer_sign=0;
        while(!merge_rsp.done_valid) @(negedge clk);
        check(!merge_rsp.done_error && maps==(layer+1)*576,"incomplete native merger frame");
        accept_merge_done=1; @(negedge clk); accept_merge_done=0;
    endtask

    task automatic resolve_rank(input integer wanted,input logic [31:0] gen_id,input logic expect_error);
        @(negedge clk); service_owns_banks=1; requested_rank=16'(wanted); requested_generation=gen_id; position_req=1;
        do @(posedge clk); while(!position_req_ready);
        @(negedge clk); position_req=0;
        while(!position_rsp) @(negedge clk);
        repeat(2) begin
            check(position_rsp && position_error===expect_error,"held prepared row");
            if(!expect_error) check(position_result===position[wanted],"hardware original position differs");
            else check(position_result===0,"rejected position response carried data");
            @(negedge clk);
        end
        if(!expect_error) begin resolved_position=position_result; resolved_positions++; end
        service_owns_banks=0;
        if(expect_error) begin
            check(release_ready,"bad row must be releasable");
            position_rsp_ready=1; @(negedge clk); position_rsp_ready=0;
        end
    endtask

    task automatic check_size(input int key,input logic [10:0] original,input logic [31:0] gen_id,input bit reject);
        @(negedge clk); test_slot=10'(key); scan_position=original; scan_generation=gen_id; scan_valid=1;
        do @(posedge clk); while(!service_req_ready);
        @(negedge clk); scan_valid=0;
        while(!size_rsp_valid) @(negedge clk);
        if(key%13==0) @(negedge clk);
        check(size_rsp_valid && !release_ready && service_error===reject && response_rank===16'(rank) &&
              response_position===original && held_size_tag===TAG && held_size_generation===gen_id &&
              held_size_layer===5'd19 && held_size_epoch===EPOCH && held_size_slot===10'(key),"registered size binding");
        if(reject) begin check(held_size===0,"bad size reply"); rejected_lookups++; end
        else begin
            check(held_size===size_gold[rank*(rank+1)/2+key] && held_size===selected_size[0],"prepared causal size");
            service_lookups++;
        end
        scan_ready=1; @(negedge clk); scan_ready=0;
    endtask

    task automatic check_normalizer(input integer offset);
        exercising_reader=1; norm_cfg=1;
        do @(posedge clk); while(!norm_rsp.cfg_ready);
        @(negedge clk); norm_cfg=0;
        check(!norm_rsp.cfg_error,"normalizer rejected trained row");
        for(integer k=0;k<=rank;k++) begin
            offered_score=$signed(score_probability[offset+k][31:16]);
            tensor_req_key=10'(k); tensor_req_valid=1;
            do @(posedge clk); while(!tensor_req_ready);
            @(negedge clk); tensor_req_valid=0;
            do @(posedge clk); while(!(tensor_rsp_valid && tensor_rsp_ready));
            @(negedge clk);
        end
        for(integer k=0;k<=rank;k++) begin
            norm_out_ready=0;
            if(k%7==0) @(negedge clk);
            norm_out_ready=1;
            do @(posedge clk); while(!norm_rsp.out_valid);
            check(norm_rsp.out_last===(k==rank) && norm_rsp.probability===score_probability[offset+k][15:0],
                  "trained normalized probability differs");
            @(negedge clk); probabilities++;
        end
        norm_out_ready=0; exercising_reader=0;
    endtask

    initial begin
        if(!$value$plusargs("MERGE_SOURCE=%s",merge_dir) || !$value$plusargs("CAUSAL_FIXTURE=%s",causal_dir) ||
           !$value$plusargs("TRAINED_KEYS=%s",key_path)) $fatal(1,"Missing trained paths");
        $readmemh({merge_dir,"/signs.hex"},sign_words); $readmemh({merge_dir,"/map.hex"},origin_gold);
        $readmemh({merge_dir,"/sign_counts.hex"},signs_per_layer); $readmemh(key_path,key_words);
        $readmemh({causal_dir,"/positions.hex"},position); $readmemh({causal_dir,"/lookup_gold.hex"},size_gold);
        $readmemh({causal_dir,"/softmax_gold.hex"},score_probability);
        repeat(4) @(negedge clk); rst_n=1;
        for(layer=0;layer<20;layer++) begin
            if(layer==19) begin
                @(negedge clk); position_cfg=1;
                do @(posedge clk); while(!position_cfg_ready);
                @(negedge clk); position_cfg=0; capture_map=1;
            end
            run_merge();
        end
        capture_map=0;
        check(signs==5283 && maps==11520,"missing trained source signs or checked origins");
        check(accepted_position_maps==576 && position_frame_valid && !position_map_error,"position map did not commit");
        resolve_rank(150,GEN+1,1);
        resolve_rank(281,GEN,1);
        for(rank=0;rank<281;rank++) begin
            resolve_rank(rank,GEN,0);
            @(negedge clk); prepare_valid=1;
            do @(posedge clk); while(!prepare_ready);
            @(negedge clk); prepare_valid=0;
            while(!done) @(negedge clk);
            check(!error,"grouped lookup rejected original query/compact visible extent");
            for(int k=0;k<=rank;k++) begin
                scan_slot=9'(k); #1ps;
                check(selected_size[0]===size_gold[checked_sizes] && selected_size[0]>0,"wrong compact-key lookup");
                check_size(k,resolved_position,GEN,0);
                if(selected_size[0]>1) nonunit++;
                checked_sizes++;
            end
            @(negedge clk);
            if(rank==150) begin
                check_size(127,resolved_position+1'b1,GEN,1);
                check_size(127,resolved_position,GEN+1,1);
                check_size(151,resolved_position,GEN,1);
            end
            if(rank==150 || rank==280) check_normalizer(rank==150 ? 0 : 151);
            check(release_ready,"prepared row must drain before release");
            position_rsp_ready=1; done_ready=1; @(negedge clk); done_ready=0; position_rsp_ready=0;
        end
        check(checked_sizes==39621 && nonunit==16738 && taken_sizes==432 && probabilities==432,
              "missing actual lookup or normalized consumption");
        check(resolved_positions==281,"missing hardware-derived original positions");
        check(service_lookups==39621 && rejected_lookups==3,"missing bound size coverage");
        $display("RETAINED_ROW_SIZES_PASS lookups=%0d rejected=%0d normalized=%0d",service_lookups,rejected_lookups,probabilities);
        $display("RETAINED_POSITIONS_PASS maps=%0d positions=%0d rejected=2",accepted_position_maps,resolved_positions);
        $display("ONLINE_CAUSAL_SIZE_PASS layers=20 signs=%0d maps=%0d queries=281 lookups=%0d nonunit=%0d key_size_handshakes=%0d probabilities=%0d",signs,maps,checked_sizes,nonunit,taken_sizes,probabilities);
        $finish;
    end
    initial begin repeat(1100000) @(posedge clk); $fatal(1,"ONLINE_CAUSAL_SIZE_WATCHDOG"); end
endmodule
`default_nettype wire
