`timescale 1ns/1ps
`default_nettype none
module tri_oracle_layer19_native_pre_tb;
    localparam int ROWS=241, LANES=2048, LINES=ROWS*32, PATCHES=576;
    localparam logic [63:0] RAW=64'h40000000, META=64'h48000000, GAIN=64'h49000000;
    localparam logic [63:0] COMPACT=64'h10002800, FIRST_RAW=RAW+5*8192;
    localparam logic [31:0] TAG=32'h19000000;
    localparam logic [15:0] EPOCH=16'h42f1;
    logic clk=0, rst_n=0;
    always #5 clk=~clk;
    integer tick=0, terminal_tick=0, journal;
    string pre_dir, merge_dir, journal_path;
    task automatic check(input logic good, input string reason);
        if(good!==1'b1) $fatal(1,"LAYER19_NATIVE_PRE cycle=%0d %s",tick,reason);
    endtask

    tri_oracle_merge_range_types::request_t pre_merge, warm_merge, real_merge;
    tri_oracle_merge_range_types::response_t pre_merge_back, real_merge_back;
    tri_oracle_token_size_types::request_t pre_size, warm_size, real_size;
    tri_oracle_token_size_types::response_t pre_size_back, real_size_back;
    tri_oracle_fabric_owner_types::request_t fx;
    tri_oracle_fabric_owner_types::response_t fx_back;
    tri_oracle_wac_softmax_types::request_t softmax;
    tri_oracle_wac_softmax_types::response_t softmax_back;
    logic [2047:0] pre_sign, real_sign;
    logic classifier_reset; logic [399:0] head; logic [72:0] head_back;
    logic pre_cfg_valid=0, pre_cfg_ready, pre_done_valid, pre_done_ready=0, pre_done_error;
    logic epoch_fault, post_fault, reset_required, protect, needs_rebuild;
    logic [31:0] done_tag;
    logic [4:0] done_layer;
    logic [15:0] done_epoch;
    logic [9:0] input_count, kept_count, physical_origin;
    logic rd_req, rd_ready, rd_valid=0, rd_rsp_ready, rd_last=0;
    logic [63:0] rd_address, rd_data=0;
    logic [4:0] rd_length;
    logic v_req, v_ready, v_ack=0, v_ack_ready;
    logic [511:0] v_data;
    logic [63:0] v_address;
    logic acquire, acq_ready, release_req, release_ack, owned;
    logic st_req, st_ready, st_write, st_rp, st_error, st_consume;
    logic [9:0] st_word;
    logic [63:0] st_data, st_result;
    logic op_req, append_req, cache_rd, wr_req, wr_data, feature_req, feature_data, post_done;

    tri_oracle_retained_image_post_normalizer_v1 dut (
        .clk,.rst_n,.cancel(1'b0),.pre_cfg_valid,.pre_cfg_ready,.pre_cfg_new_image(1'b0),
        .pre_cfg_minimum_matches(12'd1536),.pre_cfg_tag_base(TAG),.pre_cfg_layer(5'd19),
        .pre_cfg_epoch(EPOCH),.pre_cfg_image_start(10'd5),.pre_cfg_input_rows(10'd241),
        .pre_cfg_raw_frame_base(RAW),.pre_cfg_raw_frame_bytes(64'(246*8192)),
        .pre_cfg_metadata_base(META),.pre_cfg_metadata_bytes(64'(ROWS*16)),
        .pre_cfg_gamma_base(GAIN),.pre_cfg_gamma_bytes(64'd6144),.pre_cfg_compact_output_base(COMPACT),
        .pre_cfg_gamma_exponent(-8'sd22),.pre_cfg_common_unit(-9'sd3),.pre_done_valid,.pre_done_ready,.pre_done_error,
        .pre_done_tag_base(done_tag),.pre_done_layer(done_layer),.pre_done_epoch(done_epoch),
        .pre_done_input_count(input_count),.pre_done_kept_count(kept_count),.epoch_fault,
        .metadata_needs_rebuild(needs_rebuild),.frame_protect(protect),.metadata_rebuilt(1'b0),
        .fabric_merge_request(pre_merge),.fabric_merge_response(pre_merge_back),.fabric_sign_data(pre_sign),
        .fabric_size_request(pre_size),.fabric_size_response(pre_size_back),.fabric_size_out_origin(physical_origin),
        .next_size_request('0),.next_c_request('0),.next_req_valid(1'b0),.next_req_write(1'b0),
        .next_req_word('0),.next_req_data('0),.next_rsp_ready(1'b0),.next_release_valid(1'b0),
        .store_acquire_valid(acquire),.store_acquire_ready(acq_ready),.store_release_valid(release_req),
        .store_release_ready(release_ack),.store_context_owned(owned),.store_req_valid(st_req),
        .store_req_ready(st_ready),.store_req_write(st_write),.store_req_word(st_word),.store_req_data(st_data),
        .store_rsp_valid(st_rp),.store_rsp_ready(st_consume),.store_rsp_error(st_error),.store_rsp_data(st_result),
        .vector_req_valid(v_req),.vector_req_ready(v_ready),.vector_req_address(v_address),.vector_req_data(v_data),
        .vector_rsp_valid(v_ack),.vector_rsp_ready(v_ack_ready),.vector_rsp_error(1'b0),
        .rd_req_valid(rd_req),.rd_req_ready(rd_ready),.rd_address,.rd_length,
        .rd_rsp_valid(rd_valid),.rd_rsp_ready,.rd_data,.rd_last,.rd_error(1'b0),
        .image_cfg_valid(1'b0),.image_cfg('0),.cfg_valid(1'b0),.cfg_frame_tokens(11'd281),
        .cfg_tag('0),.cfg_generation('0),.cfg_layer(5'd19),.cfg_epoch(EPOCH),.cfg_slot('0),.cfg_tokens('0),
        .cfg_weight_base('0),.cfg_weight_bytes('0),.cfg_cache_base('0),.cfg_cache_bytes('0),
        .cfg_shifts('0),.cfg_shift_biases('0),.cfg_head_units('0),.cfg_head_alphas('0),
        .angle_valid(1'b0),.angle_last(1'b0),.angle_cos('0),.angle_sin('0),
        .operand_req_valid(op_req),.operand_req_ready(1'b0),.operand_rsp_valid(1'b0),.operand_rsp_last(1'b0),
        .operand_rsp_error(1'b0),.operand_rsp_data('0),.cache_write_valid(append_req),.cache_write_ready(1'b0),
        .cache_write_rsp_valid(1'b0),.cache_write_rsp_error(1'b0),
        .memory_read_valid(cache_rd),.memory_read_ready(1'b0),.memory_rsp_valid(1'b0),.memory_rsp_last(1'b0),
        .memory_rsp_error(1'b0),.memory_rsp_data('0),.batch_done_ready(1'b0),.reset_required,
        .fabric_request(fx),.fabric_response(fx_back),.softmax_request(softmax),.softmax_response(softmax_back),
        .classifier_rst_n(classifier_reset),.head_request(head),.head_response(head_back),
        .wr_req_valid(wr_req),.wr_req_ready(1'b0),.wr_data_valid(wr_data),.wr_data_ready(1'b0),
        .wr_rsp_valid(1'b0),.wr_error(1'b0),.post_done_valid(post_done),.post_done_ready(1'b0),
        .post_epoch_fault(post_fault),.feature_req_valid(feature_req),.feature_req_ready(1'b0),
        .feature_data_valid(feature_data),.feature_data_ready(1'b0),.feature_rsp_valid(1'b0),.feature_rsp_error(1'b0),
        .image_cfg_ready(),.text_rows_pending(),.next_c_response(),.cfg_ready(),.angle_ready(),
        .operand_req_address(),.operand_req_length(),.operand_rsp_ready(),.cache_write_address(),.cache_write_data(),
        .cache_write_length(),.cache_write_rsp_ready(),.memory_read_address(),.memory_read_length(),.memory_rsp_ready(),
        .batch_done_valid(),.batch_done_error(),.batch_done_tag(),.batch_done_generation(),.committed_valid(),
        .committed_first_slot(),.committed_tokens(),.frame_ready(),.projection_owned(),.wr_address(),
        .wr_length(),.wr_data(),.wr_last(),.wr_rsp_ready(),.next_req_ready(),
        .next_rsp_valid(),.next_rsp_error(),.next_release_ready(),.next_rsp_data(),.normalizer_port_idle(),
        .idle(),.next_size_response(),.next_size_out_origin(),.post_done_error(),.post_active(),
        .post_done_tag_base(),.post_done_layer(),.post_done_epoch(),.post_done_count(),.post_done_code_base(),
        .post_done_feature_base(),.post_done_bundle_id(),.feature_req_address(),.feature_req_length(),.feature_data_last(),
        .feature_data(),.feature_strobe(),.feature_rsp_ready()
    );

    // The warm client and the PRE controller take turns on the same five
    // physical aggregator banks. No origin map is written from a fixture.
    logic warm=1, warm_cfg=0, warm_size_frame=0, warm_valid=0, warm_done=0;
    int layer=0, sign_count=0, map_count=0, size_maps=0, configs=0, size_frames=0;
    logic [2047:0] signs[0:5763];
    logic [9:0] map_gold[0:22*PATCHES-1], signs_per_layer[0:21];
    logic [2047:0] warm_sign='0;
    always_comb begin
        warm_merge='0; warm_size='0;
        warm_merge.cfg_valid=warm_cfg; warm_merge.cfg_new_image=layer==0;
        warm_merge.threshold=1536; warm_merge.sign_valid=warm_valid; warm_merge.done_ready=warm_done;
        warm_merge.map_ready=real_size_back.map_ready;
        warm_size.frame_valid=warm_size_frame; warm_size.map_valid=real_merge_back.map_valid;
        warm_size.map_origin=real_merge_back.map_origin; warm_size.map_last=real_merge_back.map_last;
        real_merge=warm ? warm_merge:pre_merge; real_size=warm ? warm_size:pre_size;
        real_sign=warm ? warm_sign:pre_sign;
        pre_merge_back=warm ? '0:real_merge_back; pre_size_back=warm ? '0:real_size_back;
    end
    tri_oracle_compute_fabric #(.AGGREGATOR_SIGN_BANK(1),.AGGREGATOR_MERGE_TABLE(1),
        .LOCAL_TOKEN_SIZES(1),.LOCAL_TOKEN_MERGE(1),.CORE_STRIP_PREDICTOR(1),.CORE_HEAD_PREDICTOR(1)) fabric(
        .clk,.rst_n(fx.rst_n),.persistent_rst_n(rst_n),.load_valid(fx.load_valid),.load_core(fx.load_core),.load_kind(fx.load_kind),
        .load_addr(fx.load_addr),.load_data(fx.load_data),.load_row_enable(fx.load_rows),.load_error(fx_back.load_error),
        .cmd_valid(fx.cmd_valid),.cmd_ready(fx_back.cmd_ready),.cmd_clusters(fx.cmd_clusters),.cmd_weight(fx.cmd_weight),
        .cmd_mask(fx.cmd_mask),.cmd_activation(fx.cmd_activation),.cmd_output(fx.cmd_output),
        .cmd_accumulate(fx.cmd_accumulate),.cmd_reduce(fx.cmd_reduce),.core_score_select(fx.core_select),
        .activation_reloaded(fx.activation_reloaded),.out_valid(fx_back.out_valid),.out_ready(fx.out_ready),
        .out_output(fx_back.out_output),.out_data(fx_back.out_data),.merge_sign_data(real_sign),
        .merge_sign_control('0),.merge_sign_counts(),.merge_table_request('0),.merge_table_word(),
        .merge_request(real_merge),.merge_response(real_merge_back),.token_sizes_request(real_size),
        .token_sizes_response(real_size_back),.token_sizes_out_origin(physical_origin),
        .strip_rst_n(classifier_reset),.strip_request('0),.strip_response(),
        .softmax_request(softmax),.softmax_response(softmax_back),.head_request(head),.head_response(head_back)
    );

    // The terminal retains the physical store lease for the next consumer.
    // Borrow it read-only once PRE has completed and its request port is
    // quiescent. Read through both vendor SRAM macros' ordinary interface.
    logic inspect=0, peek_req=0, peek_ready, peek_rsp, peek_error;
    logic [9:0] peek_word;
    logic [63:0] peek_result;
    logic port_ready, port_rsp, port_error;
    logic [63:0] port_data;
    assign peek_ready=inspect && port_ready; assign peek_rsp=inspect && port_rsp;
    assign peek_error=port_error; assign peek_result=port_data;
    assign st_ready=!inspect && port_ready; assign st_rp=!inspect && port_rsp;
    assign st_error=!inspect && port_error; assign st_result=port_data;
    tri_oracle_shared_metadata_store store(.clk,.rst_n,.ff_idle(1'b1),.ff_ce_n(2'b11),.ff_we_n(2'b11),
        .ff_address('0),.ff_write_data('0),.ff_read_data(),.acquire_valid(acquire),.acquire_ready(acq_ready),
        .release_valid(release_req),.release_ready(release_ack),.context_owned(owned),
        .req_valid(inspect ? peek_req:st_req),.req_ready(port_ready),.req_write(!inspect && st_write),
        .req_word(inspect ? peek_word:st_word),.req_data(st_data),.rsp_valid(port_rsp),
        .rsp_ready(inspect || st_consume),.rsp_error(port_error),.rsp_data(port_data));

    byte unsigned raw_bytes[0:ROWS*8192-1], gamma_bytes[0:6143], meta_bytes[0:ROWS*16-1];
    logic [511:0] compact_memory[0:LINES-1];
    logic [63:0] current_address=0, requested_address=0;
    logic [4:0] read_left=0;
    logic [31:0] raw_beats=0, gain_beats=0, meta_beats=0;
    logic read_busy=0;
    function automatic logic [63:0] read_word(input logic [63:0] address);
        logic [63:0] value;
        if(address[2:0]!==0)$fatal(1,"Unaligned PRE read address %h",address);
        for(int n=0;n<8;n++) begin
            if(address>=FIRST_RAW && address+8<=FIRST_RAW+ROWS*8192)
                value[n*8+:8]=raw_bytes[int'(address-FIRST_RAW)+n];
            else if(address>=GAIN && address+8<=GAIN+6144)
                value[n*8+:8]=gamma_bytes[int'(address-GAIN)+n];
            else if(address>=META && address+8<=META+ROWS*16)
                value[n*8+:8]=meta_bytes[int'(address-META)+n];
            else $fatal(1,"Unexpected PRE read address %h",address);
        end
        return value;
    endfunction
    assign rd_ready=rst_n && !read_busy && !rd_valid && tick%7!=0;
    assign v_ready=rst_n && !v_ack && tick%5!=1;
    int vectors=0, v_acks=0, descriptors=0, d_acks=0;
    logic desc_pending=0;
    logic [63:0] desc_data[0:ROWS-1];
    always @(posedge clk) begin
        tick<=tick+1;
        if(tick>16000000)$fatal(1,"Native PRE exceeded cycle bound layer=%0d signs=%0d maps=%0d vectors=%0d rd=%h",layer,sign_count,map_count,vectors,current_address);
        if(rst_n) begin
            check(!reset_required && !epoch_fault && !post_fault,"unexpected outer fault");
            check(!op_req && !append_req && !cache_rd && !wr_req && !wr_data && !post_done && !feature_req && !feature_data,"unexpected downstream traffic");
            check(!real_size_back.error && !real_size.query_valid,"physical size service fault or unexpected query");
            if(real_merge.cfg_valid && real_merge_back.cfg_ready) begin
                check(configs==layer && real_merge.threshold==1536 && real_merge.cfg_new_image==(layer==0),"merger start");
                configs<=configs+1;
            end
            if(real_size.frame_valid && real_size_back.frame_ready) size_frames<=size_frames+1;
            if(real_merge.sign_valid && real_merge_back.sign_ready) begin
                check(sign_count<5764 && real_sign===signs[sign_count],"physical sign mismatch");
                $fdisplay(journal,"SIGN %0d %0d",layer,sign_count); sign_count<=sign_count+1;
            end
            if(real_merge_back.map_valid && real_merge.map_ready) begin
                check(map_count/PATCHES==layer && real_merge_back.map_index==map_count%PATCHES &&
                      real_merge_back.map_origin===map_gold[map_count] && real_merge_back.map_last==(map_count%PATCHES==PATCHES-1),"physical merger map");
                $fdisplay(journal,"MAP %0d %0d %0d",layer,real_merge_back.map_index,real_merge_back.map_origin);
                map_count<=map_count+1;
            end
            if(real_size.map_valid && real_size_back.map_ready) begin
                check(size_maps/PATCHES==layer && real_size.map_origin===map_gold[size_maps] &&
                      real_size.map_last==(size_maps%PATCHES==PATCHES-1),"physical size bank map");
                size_maps<=size_maps+1;
            end
            if(rd_req && rd_ready) begin
                check(rd_length>=1 && rd_length<=16,"bad source burst");
                requested_address<=rd_address; current_address<=rd_address; read_left<=rd_length; read_busy<=1;
            end
            if(read_busy && !rd_valid && tick%9!=4) begin
                rd_data<=read_word(current_address); rd_last<=read_left==1; rd_valid<=1;
            end
            if(rd_valid && rd_rsp_ready) begin
                rd_valid<=0; read_left<=read_left-1'b1; current_address<=current_address+8;
                if(rd_last)read_busy<=0;
                if(requested_address>=FIRST_RAW && requested_address<FIRST_RAW+ROWS*8192)raw_beats<=raw_beats+1;
                else if(requested_address>=GAIN && requested_address<GAIN+6144)gain_beats<=gain_beats+1;
                else meta_beats<=meta_beats+1;
            end
            if(v_req && v_ready) begin
                check(vectors<LINES && v_address==COMPACT+64'(vectors)*64 && !$isunknown(v_data),"compact write address or data");
                compact_memory[vectors]<=v_data; vectors<=vectors+1; v_ack<=1;
            end
            if(v_ack && v_ack_ready) begin
                check(v_acks<vectors,"vector acknowledgement without write");
                $fdisplay(journal,"VECTOR %016h %0128h",COMPACT+64'(v_acks)*64,compact_memory[v_acks]);
                v_ack<=0; v_acks<=v_acks+1;
            end
            if(st_req && st_ready && st_write && st_word>=256) begin
                check(!desc_pending && descriptors<ROWS && st_word==256+descriptors &&
                      v_acks==(descriptors+1)*32 && !$isunknown(st_data),"descriptor order or premature publication");
                desc_data[descriptors]<=st_data; descriptors<=descriptors+1; desc_pending<=1;
            end
            if(st_rp && st_consume) begin
                check(!st_error, "physical stage/descriptor SRAM acknowledgement failed");
                if(desc_pending) begin
                    $fdisplay(journal,"DESC %0d %016h",d_acks,desc_data[d_acks]);
                    d_acks<=d_acks+1; desc_pending<=0;
                end
            end
            if(inspect) check(owned && !st_req && !release_req && !acquire,"descriptor inspection overlaps functional ownership");
        end
    end

    task automatic warm_layer;
        int start_sign;
        start_sign=sign_count;
        // The merger receives configuration only after the size service has
        // opened its frame, so the first map can never outrun a size frame.
        warm_size_frame=1;
        do @(posedge clk); while(!real_size_back.frame_ready);
        @(negedge clk); warm_size_frame=0; warm_cfg=1;
        do @(posedge clk); while(!real_merge_back.cfg_ready);
        @(negedge clk); warm_cfg=0;
        for(int s=0;s<signs_per_layer[layer];s++) begin
            warm_valid=1; warm_sign=signs[start_sign+s];
            do @(posedge clk); while(!real_merge_back.sign_ready);
            @(negedge clk);
        end
        warm_valid=0;
        while(!real_merge_back.done_valid) @(negedge clk);
        check(!real_merge_back.done_error && map_count==(layer+1)*PATCHES && size_maps==map_count &&
              sign_count==start_sign+signs_per_layer[layer] && size_frames==layer+1,"warm layer retirement");
        warm_done=1; @(posedge clk); @(negedge clk); warm_done=0;
    endtask

    initial begin : test
        integer fd,n;
        check($value$plusargs("PRE=%s",pre_dir) && $value$plusargs("MERGE=%s",merge_dir) &&
              $value$plusargs("JOURNAL=%s",journal_path),"missing fixture or journal");
        journal=$fopen(journal_path,"w");check(journal!=0,"open journal");
        fd=$fopen({pre_dir,"/pre_image_raw32.bin"},"rb"); check(fd!=0,"open RAW");
        n=$fread(raw_bytes,fd);check(n==$size(raw_bytes) && $fgetc(fd)==-1,"RAW size");$fclose(fd);
        fd=$fopen({pre_dir,"/pre_gain24.bin"},"rb");check(fd!=0,"open gain");
        n=$fread(gamma_bytes,fd);check(n==$size(gamma_bytes) && $fgetc(fd)==-1,"gain size");$fclose(fd);
        fd=$fopen({pre_dir,"/pre_metadata.bin"},"rb");check(fd!=0,"open metadata");
        n=$fread(meta_bytes,fd);check(n==$size(meta_bytes) && $fgetc(fd)==-1,"metadata size");$fclose(fd);
        $readmemh({merge_dir,"/signs.hex"},signs);$readmemh({merge_dir,"/sign_counts.hex"},signs_per_layer);
        $readmemh({merge_dir,"/map.hex"},map_gold);
        repeat(5) @(negedge clk);rst_n=1;
        @(negedge clk);
        for(layer=0;layer<19;layer++)warm_layer();
        check(sign_count==5042 && configs==19 && map_count==19*PATCHES,"layer-18 physical continuation state");
        warm=0; pre_cfg_valid=1;
        do @(posedge clk); while(!pre_cfg_ready);
        @(negedge clk); pre_cfg_valid=0;
        while(!pre_done_valid) @(negedge clk);
        repeat(3) begin
            check(pre_done_valid && !pre_done_error && done_tag==TAG && done_epoch==EPOCH && done_layer==19 &&
                  input_count==ROWS && kept_count==ROWS && owned && protect && needs_rebuild,
                  "public PRE terminal under backpressure");
            @(negedge clk);
        end
        pre_done_ready=1; @(posedge clk); terminal_tick=tick; @(negedge clk); pre_done_ready=0;
        check(configs==20 && size_frames==20 && map_count==20*PATCHES && size_maps==map_count &&
              sign_count==5283 && v_acks==LINES && vectors==LINES && descriptors==ROWS && d_acks==ROWS &&
              !desc_pending && !read_busy && !rd_valid && raw_beats==ROWS*2*1024 &&
              gain_beats==ROWS*2*768 && meta_beats==ROWS*2,"missing PRE terminal evidence");
        inspect=1;
        for(int r=0;r<ROWS;r++) begin
            peek_req=1;peek_word=10'(256+r);
            do @(posedge clk); while(!peek_ready);
            @(negedge clk);peek_req=0;
            do @(posedge clk); while(!peek_rsp);
            check(!peek_error && peek_result===desc_data[r],"physical SRAM data changed after acknowledgement");
            $fdisplay(journal,"READBACK %0d %016h",r,peek_result);
            @(negedge clk);
        end
        inspect=0;
        $fdisplay(journal,"DONE %08h %0d %04h %0d %0d %0d %0d %0d",TAG,19,EPOCH,ROWS,ROWS,terminal_tick,v_acks,d_acks);
        $fclose(journal); $display("LAYER19_NATIVE_PRE_PASS cycles=%0d",terminal_tick); $finish;
    end
endmodule
`default_nettype wire
