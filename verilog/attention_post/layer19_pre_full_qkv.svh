// Multi-batch peer for one physical layer-19 PRE, append cache and predictor.
`ifdef PRE_FULL_QKV_DECLARATIONS
localparam logic [63:0] ACT = COMPACT - 5*2048, WBASE=64'h20000000, CBASE=64'h30000000;
localparam logic [31:0] GENERATION=32'h19000001;
logic qkv_active=0, command_valid=0, command_ready, angles_valid=0, angles_ready, batch_ready=0;
logic complete_valid, complete_error, committed, projection_owner, qkv_frame_ready;
logic [31:0] complete_tag, complete_generation;
logic [9:0] committed_base;
logic [10:0] committed_count;
logic [359:0] constants[2];
logic [63:0] text_slots[40*256], weight_words[655360];
logic [5:0] text_bias[40];
logic [511:0] cos_words[281], sin_words[281];
logic [95:0] incoming_bias;
integer angle_slot=0, headers=0, operand_beats=0, text_beats=0, image_beats=0;
integer jobs=0, raw_values=0, tensors=0, commands=0, received=0, confirmed=0, raw_slot=0;
integer desc_reads=0, desc_returns=0, raw_fd, cache_fd, headers_fd, desc_fd;
logic [2:0] desc_owner=0;
logic [95:0] observed_bias;
logic [63:0] operand_address, operand_cursor, cache_address, saved_cache_address;
logic [4:0] operand_len, cache_len;
logic [511:0] cache_value, saved_cache;
integer operand_left=0, ack_latency=0;
logic cache_ack=0, cache_pending=0;
logic cache_consumed, operand_consumed;
wire operand_ready = qkv_active && operand_left==0 && tick%5!=1;
wire operand_valid = operand_left>0;
wire cache_ready = qkv_active && !cache_pending && !cache_ack && tick%7!=2;

wire [63:0] operand_data;
localparam int SLOTS=281;
integer first=0, tokens=0, expected_descriptors=0, desc_before=0;
integer total_acks=0, batch_number=0, cfg_accepts=0;
integer persistent_flushes=0;
logic prior_compute_reset=1;
logic [511:0] stored[40*SLOTS];
bit stored_valid[40*SLOTS];
logic [63:0] cache_cursor=0, memory_read_address;
logic [4:0] memory_read_length;
logic memory_rsp_ready;
integer cache_words_left=0;
wire memory_read_ready = rst_n && cache_words_left==0 && tick%4!=2;
wire memory_rsp_valid = cache_words_left>0;
wire [63:0] memory_rsp_data = memory_rsp_valid ?
    stored[int'((cache_cursor-CBASE)>>16)*SLOTS+int'(cache_cursor[15:6])][int'(cache_cursor[5:3])*64+:64] : 64'd0;
wire memory_rsp_last = cache_words_left==1;
wire [1023:0] cfg_head_alphas;
wire cfg_valid=command_valid;
wire frame_ready=qkv_frame_ready;
wire projection_owned=projection_owner;
wire [10:0] committed_tokens=committed_count;
wire row_valid=dut.attention.frame.row_valid;
wire row_ready=dut.attention.frame.row_ready;
wire retire_request_ready=dut.attention.frame.retire_request_ready;
wire [31:0] row_tag=dut.attention.frame.row_tag;
wire [15:0] row_epoch=dut.attention.frame.row_epoch;
wire memory_read_valid=cache_rd;
wire [31:0] row_streaming;
wire [31:0] row_config[1];
assign row_config[0]=32'hfd6c64bf;
localparam logic [63:0] CACHE=CBASE;
wire [31:0] acks=32'(total_acks);
`else
// Only text words are provided externally, packed in prefix-then-suffix order.
function automatic int text_index(input int query);
    return query<5 ? query : query-241;
endfunction
function automatic bit image_token(input int query);
    return query>=5 && query<246;
endfunction
always_comb begin
    incoming_bias='1;
    for(int i=0;i<16;i++)
        if(i<tokens && !image_token(first+i)) incoming_bias[6*i+:6]=text_bias[text_index(first+i)];
end
function automatic logic [63:0] qkv_operand(input logic [63:0] addr);
    int line,query,lane;
    if(addr>=WBASE && addr<WBASE+5242880) return weight_words[int'((addr-WBASE)>>3)];
    if(addr>=ACT && addr<ACT+SLOTS*2048)begin
        query=int'((addr-ACT)>>11);
        lane=int'(addr[10:3]);
        if(!image_token(query)) return text_slots[256*text_index(query)+lane];
        line=int'((addr-COMPACT)>>6);
        return compact_memory[line][addr[5:3]*64+:64];
    end
    return 'x;
endfunction
assign operand_data = operand_valid ? qkv_operand(operand_cursor) : '0;

`define PRE_QKV_PROJECTION dut.attention.frame.projection
always @(posedge clk) if(rst_n && qkv_active) begin : projection_peer
    int head, slot;
    logic [64:0] burst_end;
    logic signed [8:0] published_unit;
    integer hardware_bias;
    check(configs==20 && size_frames==20 && real_size_back.query_ready && !real_size_back.error,
          "PRE banks lost their committed map on a compute reset");
    if(prior_compute_reset && !fx.rst_n) persistent_flushes<=persistent_flushes+1;
    prior_compute_reset<=fx.rst_n;
    if(st_req && st_ready) begin
        check(!inspect && !st_write && desc_owner==0 && desc_reads<241 && st_word==10'(256+desc_reads),
              "unique ordered functional descriptor lookup");
        desc_reads<=desc_reads+1; desc_owner<=1;
    end
    if(st_rp && st_consume) begin
        check(desc_owner==1 && !st_error && st_result===desc_data[desc_returns] && desc_returns<241,
              "functional SRAM read returns an actual committed PRE descriptor");
        published_unit=$signed(st_result[60:52]);
        hardware_bias=-3-int'(published_unit);
        check(hardware_bias>=0 && hardware_bias<63,"trained image bias fits and differs from poison");
        observed_bias[(5+desc_returns-first)*6+:6]<=6'(hardware_bias);
        for(int b=0;b<8;b++)$fwrite(desc_fd,"%c",st_result[b*8+:8]);
        desc_returns<=desc_returns+1; desc_owner<=0;
    end
    if(`PRE_QKV_PROJECTION.cfg_valid && `PRE_QKV_PROJECTION.cfg_ready) begin
        check(desc_returns==desc_before+expected_descriptors && desc_owner==0 && `PRE_QKV_PROJECTION.cfg_shift_biases===observed_bias &&
              `PRE_QKV_PROJECTION.cfg_tokens===5'(tokens) && `PRE_QKV_PROJECTION.cfg_slot===10'(first),
              "native projection uses actual image descriptor returns, text shifts and zero inactive lanes");
        cfg_accepts<=cfg_accepts+1;
    end
    if(op_req && operand_ready) begin
        burst_end={1'b0,operand_address}+65'(operand_len)*8;
        check(projection_owner && operand_address[2:0]==0 && operand_len inside {[1:16]} &&
              !burst_end[64] && ((operand_address>=ACT+64'(first)*2048 && burst_end<=ACT+64'(first+tokens)*2048) ||
              (operand_address>=WBASE && burst_end<=WBASE+5242880)),"bounded owned operand header");
        for(int b=7;b>=0;b--)$fwrite(headers_fd,"%c",operand_address[b*8+:8]);
        $fwrite(headers_fd,"%c",8'(operand_len));
        headers<=headers+1; operand_cursor<=operand_address; operand_left<=int'(operand_len);
    end
    if(operand_valid && operand_consumed) begin
        check(!$isunknown(operand_data),"real initialized activation or weights");
        if(operand_cursor>=COMPACT && operand_cursor<COMPACT+ROWS*2048)
            check(((operand_cursor-COMPACT)>>6)<64'(v_acks),"activation read before PRE write acknowledgment");
        if(operand_cursor>=ACT && operand_cursor<ACT+SLOTS*2048 &&
           (operand_cursor<COMPACT || operand_cursor>=COMPACT+ROWS*2048))text_beats<=text_beats+1;
        else if(operand_cursor>=COMPACT && operand_cursor<COMPACT+ROWS*2048)image_beats<=image_beats+1;
        operand_cursor<=operand_cursor+8; operand_left<=operand_left-1; operand_beats<=operand_beats+1;
    end
    if(fx.cmd_valid && fx_back.cmd_ready) commands<=commands+1;
    if(`PRE_QKV_PROJECTION.tensor_cfg_valid && `PRE_QKV_PROJECTION.tensor_cfg_ready) begin
        check(jobs<20 && projection_owner && `PRE_QKV_PROJECTION.tensor_cfg_tag===TAG &&
              `PRE_QKV_PROJECTION.tensor_cfg_tokens===5'(tokens) && `PRE_QKV_PROJECTION.tensor_cfg_count===128 &&
              `PRE_QKV_PROJECTION.tensor_cfg_activation_base===ACT+64'(first)*2048 && `PRE_QKV_PROJECTION.tensor_cfg_weight_base===WBASE &&
              `PRE_QKV_PROJECTION.tensor_cfg_keep==='1,"native head-pair command");
        for(int i=0;i<160;i++) check(`PRE_QKV_PROJECTION.tensor_cfg_channels[16*i+:16]===
            (i<128 ? 16'(jobs*128+i):16'd0),"ordered head-pair channels");
        jobs<=jobs+1; raw_slot<=0;
    end
    if(`PRE_QKV_PROJECTION.tensor_out_valid && `PRE_QKV_PROJECTION.tensor_out_ready) begin
        check(`PRE_QKV_PROJECTION.tensor_out_tag===TAG && `PRE_QKV_PROJECTION.tensor_out_count===128 &&
              `PRE_QKV_PROJECTION.tensor_out_token===4'(raw_slot) && raw_slot<tokens &&
              `PRE_QKV_PROJECTION.tensor_out_last===(raw_slot==tokens-1) && !$isunknown(`PRE_QKV_PROJECTION.tensor_out_data),
              "real native dot packet");
        for(int i=0;i<128;i++)begin
            check(`PRE_QKV_PROJECTION.tensor_out_channels[i*16+:16]===16'((jobs-1)*128+i),"returned dot channel");
            for(int b=0;b<4;b++)$fwrite(raw_fd,"%c",`PRE_QKV_PROJECTION.tensor_out_data[i*32+b*8+:8]);
        end
        raw_slot<=raw_slot+1; raw_values<=raw_values+128;
    end
    if(`PRE_QKV_PROJECTION.tensor_done_valid && `PRE_QKV_PROJECTION.tensor_done_ready) begin
        check(!`PRE_QKV_PROJECTION.tensor_done_error && `PRE_QKV_PROJECTION.tensor_done_tag===TAG &&
              raw_slot==tokens && operand_left==0,"complete native job drained");
        tensors<=tensors+1;
    end
    if(append_req && cache_ready) begin
        head=(received/(2*tokens))*2+received%2; slot=first+(received%(2*tokens))/2;
        check(received<40*tokens && cache_len==8 && cache_address==CBASE+64'(head)*65536+64'(slot)*64 &&
              !$isunknown(cache_value),"ordered 64-byte native QKV cache write");
        saved_cache_address<=cache_address; saved_cache<=cache_value; cache_pending<=1;
        ack_latency<=received==40*tokens-1 ? 19 : 2; received<=received+1;
    end
    if(cache_pending) begin
        if(ack_latency==0) begin cache_pending<=0; cache_ack<=1; end
        else ack_latency<=ack_latency-1;
    end
    if(cache_ack && cache_consumed) begin
        for(int i=0;i<8;i++)$fwrite(cache_fd,"%c",saved_cache_address[i*8+:8]);
        for(int i=0;i<64;i++)$fwrite(cache_fd,"%c",saved_cache[i*8+:8]);
        head=int'((saved_cache_address-CBASE)>>16);
        slot=int'(saved_cache_address[15:6]);
        check(!stored_valid[head*SLOTS+slot],"duplicate physical cache write");
        stored[head*SLOTS+slot]<=saved_cache; stored_valid[head*SLOTS+slot]<=1;
        cache_ack<=0; confirmed<=confirmed+1; total_acks<=total_acks+1;
    end
end
`undef PRE_QKV_PROJECTION

// cache_words_left and the physical word cursor are retained across burst
// stalls. Both the classifier and a later attention reader see only ACKed data.
always @(posedge clk) if(rst_n) begin : committed_memory
    int head_index, slot_index;
    if(cache_rd && memory_read_ready) begin
        head_index=int'((memory_read_address-CBASE)>>16);
        slot_index=int'(memory_read_address[15:6]);
        check(qkv_frame_ready && !projection_owner && total_acks==40*SLOTS &&
              !$isunknown({memory_read_address,memory_read_length}) && memory_read_address>=CBASE &&
              head_index<40 && slot_index<SLOTS && memory_read_address[2:0]==0 &&
              memory_read_length>=1 && int'(memory_read_address[5:3])+int'(memory_read_length)<=8 &&
              stored_valid[head_index*SLOTS+slot_index],"aligned in-bounds acknowledged cache read");
        cache_cursor<=memory_read_address; cache_words_left<=int'(memory_read_length);
    end
    if(memory_rsp_valid && memory_rsp_ready) begin
        check(!$isunknown(memory_rsp_data),"cache returned initialized physical payload");
        cache_words_left<=cache_words_left-1; cache_cursor<=cache_cursor+8;
    end
end

task automatic run_full_qkv;
    string qdir, tdir;
    int total_dots, total_image_beats, total_text_beats, previous_returns;
    check($value$plusargs("QKV=%s",qdir) && $value$plusargs("TEXT=%s",tdir),"trained frame inputs");
    $readmemh({tdir,"/text_only.hex"},text_slots);
    $readmemh({tdir,"/text_bias_only.hex"},text_bias);
    $readmemh({qdir,"/weights.hex"},weight_words);
    $readmemh({qdir,"/constants.hex"},constants);
    $readmemh({qdir,"/angles_cos.hex"},cos_words);
    $readmemh({qdir,"/angles_sin.hex"},sin_words);
    load_prediction_vectors();
    headers_fd=$fopen("all_qkv_headers.bin","wb"); raw_fd=$fopen("all_qkv_dots.bin","wb");
    cache_fd=$fopen("all_qkv_cache.bin","wb"); desc_fd=$fopen("all_qkv_descriptors.bin","wb");
    check(headers_fd!=0 && raw_fd!=0 && cache_fd!=0 && desc_fd!=0,"fresh projection transcripts");
    total_dots=0; total_image_beats=0; total_text_beats=0; previous_returns=0;
    for(int base=0;base<SLOTS;base+=16)begin
        @(negedge clk); first=base; tokens=SLOTS-base<16?SLOTS-base:16;
        jobs=0; tensors=0; headers=0; operand_beats=0; image_beats=0; text_beats=0;
        raw_values=0; commands=0; received=0; confirmed=0; cfg_accepts=0;
        desc_before=desc_returns; expected_descriptors=0; observed_bias='0;
        for(int lane=0;lane<tokens;lane++)begin
            if(image_token(base+lane))expected_descriptors++;
            else observed_bias[6*lane+:6]=text_bias[text_index(base+lane)];
        end
        qkv_active=1; command_valid=1;
        do @(posedge clk); while(command_ready!==1'b1);
        @(negedge clk); command_valid=0; angles_valid=1;
        for(angle_slot=0;angle_slot<tokens;angle_slot++)begin
            do @(posedge clk); while(angles_ready!==1'b1);
            @(negedge clk);
        end
        angles_valid=0;
        while(complete_valid!==1'b1) @(negedge clk);
        repeat(3)begin
            check(complete_valid && !complete_error && complete_tag===TAG && complete_generation===GENERATION &&
                  projection_owner && !qkv_frame_ready && !operand_valid && !cache_ack && !cache_pending &&
                  cfg_accepts==1 && jobs==20 && tensors==20 && raw_values==2560*tokens &&
                  received==40*tokens && received==confirmed && total_acks==40*(base+tokens) &&
                  desc_reads==desc_returns && desc_returns-previous_returns==expected_descriptors &&
                  text_beats==(tokens-expected_descriptors)*5120 && image_beats==expected_descriptors*5120,
                  "held batch requires all physical operands, descriptors, commands and cache acknowledgements");
            @(negedge clk);
        end
        previous_returns=desc_returns;
        $display("PRE_FULL_QKV_BATCH first=%0d tokens=%0d descriptors=%0d headers=%0d beats=%0d commands=%0d dots=%0d acks=%0d",
                 base,tokens,expected_descriptors,headers,operand_beats,commands,raw_values,confirmed);
        total_dots+=raw_values; total_image_beats+=image_beats; total_text_beats+=text_beats;
        batch_number++;
        batch_ready=1; @(posedge clk); @(negedge clk); batch_ready=0;
        check(committed && committed_base===0 && committed_count===11'(base+tokens) && owned && !reset_required,
              "acknowledged frame prefix");
        if(base+tokens<SLOTS)check(projection_owner && !qkv_frame_ready,"incomplete frame remains assigned to projection");
    end
    check(desc_returns==241 && batch_number==18 && total_dots==719360 && total_acks==11240 &&
          total_image_beats==241*5120 && total_text_beats==40*5120,
          "complete compact-frame projection and physical image/text inputs");
    qkv_active=0;
    $fclose(headers_fd); $fclose(raw_fd); $fclose(cache_fd); $fclose(desc_fd);
    check_retained_heads();
    repeat(5)begin
        @(negedge clk);
        check(prediction_valid && !prediction_error && prediction_mask===32'hfd6c64bf &&
              prediction_tag===TAG && prediction_epoch===EPOCH && !prediction_owned && !memory_rsp_valid &&
              committed && committed_count==281 && owned && !reset_required && !row_valid && !post_done,
              "stable complete predicted image/text frame awaiting the real attention operation");
    end
    $display("PRE_FULL_QKV_PASS batches=%0d descriptors=%0d dots=%0d cache_acks=%0d compute_flushes=%0d mask=%08h",
             batch_number,desc_returns,total_dots,total_acks,persistent_flushes,prediction_mask);
endtask
`endif
