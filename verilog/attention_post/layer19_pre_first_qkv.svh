// First 16 compact tokens: five external text rows and eleven real PRE rows.
// Operand memory and passive transcript generation are independent of golden
// projection outputs. The host checks native file contents after completion.
`ifdef PRE_FIRST_QKV_DECLARATIONS
localparam logic [63:0] ACT = COMPACT - 5*2048, WBASE=64'h20000000, CBASE=64'h30000000;
localparam logic [31:0] GENERATION=32'h19000001;
logic qkv_active=0, command_valid=0, command_ready, angles_valid=0, angles_ready, batch_ready=0;
logic complete_valid, complete_error, committed, projection_owner, qkv_frame_ready;
logic [31:0] complete_tag, complete_generation;
logic [9:0] committed_base;
logic [10:0] committed_count;
logic [359:0] constants[2];
logic [63:0] text_prefix[5*256], weight_words[655360];
logic [5:0] text_bias[5];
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
`else
always_comb begin
    incoming_bias='1;
    for(int i=0;i<5;i++) incoming_bias[6*i+:6]=text_bias[i];
end
function automatic logic [63:0] qkv_operand(input logic [63:0] addr);
    int line;
    if(addr>=WBASE && addr<WBASE+5242880) return weight_words[int'((addr-WBASE)>>3)];
    if(addr>=ACT && addr<COMPACT) return text_prefix[int'((addr-ACT)>>3)];
    if(addr>=COMPACT && addr<ACT+16*2048) begin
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
    if(st_req && st_ready) begin
        check(!inspect && !st_write && desc_owner==0 && desc_reads<11 && st_word==10'(256+desc_reads),
              "unique ordered functional descriptor lookup");
        desc_reads<=desc_reads+1; desc_owner<=1;
    end
    if(st_rp && st_consume) begin
        check(desc_owner==1 && !st_error && st_result===desc_data[desc_returns] && desc_returns<11,
              "functional SRAM read returns an actual committed PRE descriptor");
        published_unit=$signed(st_result[60:52]);
        hardware_bias=-3-int'(published_unit);
        check(hardware_bias>=0 && hardware_bias<63,"trained image bias fits and differs from poison");
        observed_bias[(5+desc_returns)*6+:6]<=6'(hardware_bias);
        for(int b=0;b<8;b++)$fwrite(desc_fd,"%c",st_result[b*8+:8]);
        desc_returns<=desc_returns+1; desc_owner<=0;
    end
    if(`PRE_QKV_PROJECTION.cfg_valid && `PRE_QKV_PROJECTION.cfg_ready) begin
        check(desc_returns==11 && desc_owner==0 && `PRE_QKV_PROJECTION.cfg_shift_biases===observed_bias &&
              `PRE_QKV_PROJECTION.cfg_tokens===16 && `PRE_QKV_PROJECTION.cfg_slot===0,
              "native projection admission uses eleven actual descriptor returns and five text shifts");
    end
    if(op_req && operand_ready) begin
        burst_end={1'b0,operand_address}+65'(operand_len)*8;
        check(projection_owner && operand_address[2:0]==0 && operand_len inside {[1:16]} &&
              !burst_end[64] && ((operand_address>=ACT && burst_end<=ACT+16*2048) ||
              (operand_address>=WBASE && burst_end<=WBASE+5242880)),"bounded owned operand header");
        for(int b=7;b>=0;b--)$fwrite(headers_fd,"%c",operand_address[b*8+:8]);
        $fwrite(headers_fd,"%c",8'(operand_len));
        headers<=headers+1; operand_cursor<=operand_address; operand_left<=int'(operand_len);
    end
    if(operand_valid && operand_consumed) begin
        check(!$isunknown(operand_data),"real initialized activation or weights");
        if(operand_cursor>=COMPACT && operand_cursor<ACT+16*2048)
            check(((operand_cursor-COMPACT)>>6)<64'(v_acks),"activation read before PRE write acknowledgment");
        if(operand_cursor>=ACT && operand_cursor<COMPACT)text_beats<=text_beats+1;
        else if(operand_cursor>=COMPACT && operand_cursor<ACT+16*2048)image_beats<=image_beats+1;
        operand_cursor<=operand_cursor+8; operand_left<=operand_left-1; operand_beats<=operand_beats+1;
    end
    if(fx.cmd_valid && fx_back.cmd_ready) commands<=commands+1;
    if(`PRE_QKV_PROJECTION.tensor_cfg_valid && `PRE_QKV_PROJECTION.tensor_cfg_ready) begin
        check(jobs<20 && projection_owner && `PRE_QKV_PROJECTION.tensor_cfg_tag===TAG &&
              `PRE_QKV_PROJECTION.tensor_cfg_tokens===16 && `PRE_QKV_PROJECTION.tensor_cfg_count===128 &&
              `PRE_QKV_PROJECTION.tensor_cfg_activation_base===ACT && `PRE_QKV_PROJECTION.tensor_cfg_weight_base===WBASE &&
              `PRE_QKV_PROJECTION.tensor_cfg_keep==='1,"native head-pair command");
        for(int i=0;i<160;i++) check(`PRE_QKV_PROJECTION.tensor_cfg_channels[16*i+:16]===
            (i<128 ? 16'(jobs*128+i):16'd0),"ordered head-pair channels");
        jobs<=jobs+1; raw_slot<=0;
    end
    if(`PRE_QKV_PROJECTION.tensor_out_valid && `PRE_QKV_PROJECTION.tensor_out_ready) begin
        check(`PRE_QKV_PROJECTION.tensor_out_tag===TAG && `PRE_QKV_PROJECTION.tensor_out_count===128 &&
              `PRE_QKV_PROJECTION.tensor_out_token===4'(raw_slot) && raw_slot<16 &&
              `PRE_QKV_PROJECTION.tensor_out_last===(raw_slot==15) && !$isunknown(`PRE_QKV_PROJECTION.tensor_out_data),
              "real native dot packet");
        for(int i=0;i<128;i++)begin
            check(`PRE_QKV_PROJECTION.tensor_out_channels[i*16+:16]===16'((jobs-1)*128+i),"returned dot channel");
            for(int b=0;b<4;b++)$fwrite(raw_fd,"%c",`PRE_QKV_PROJECTION.tensor_out_data[i*32+b*8+:8]);
        end
        raw_slot<=raw_slot+1; raw_values<=raw_values+128;
    end
    if(`PRE_QKV_PROJECTION.tensor_done_valid && `PRE_QKV_PROJECTION.tensor_done_ready) begin
        check(!`PRE_QKV_PROJECTION.tensor_done_error && `PRE_QKV_PROJECTION.tensor_done_tag===TAG &&
              raw_slot==16 && operand_left==0,"complete native job drained");
        tensors<=tensors+1;
    end
    if(append_req && cache_ready) begin
        head=(received/32)*2+received%2; slot=(received%32)/2;
        check(received<640 && cache_len==8 && cache_address==CBASE+64'(head)*65536+64'(slot)*64 &&
              !$isunknown(cache_value),"ordered 64-byte native QKV cache write");
        saved_cache_address<=cache_address; saved_cache<=cache_value; cache_pending<=1;
        ack_latency<=received==639 ? 19 : 2; received<=received+1;
    end
    if(cache_pending) begin
        if(ack_latency==0) begin cache_pending<=0; cache_ack<=1; end
        else ack_latency<=ack_latency-1;
    end
    if(cache_ack && cache_consumed) begin
        for(int i=0;i<8;i++)$fwrite(cache_fd,"%c",saved_cache_address[i*8+:8]);
        for(int i=0;i<64;i++)$fwrite(cache_fd,"%c",saved_cache[i*8+:8]);
        cache_ack<=0; confirmed<=confirmed+1;
    end
end
`undef PRE_QKV_PROJECTION

task automatic first_qkv_batch;
    string qdir, pdir;
    check($value$plusargs("QKV=%s",qdir) && $value$plusargs("PREFIX=%s",pdir),"QKV fixture input");
    $readmemh({pdir,"/text_only.hex"},text_prefix);
    $readmemh({pdir,"/text_bias_only.hex"},text_bias);
    $readmemh({qdir,"/weights.hex"},weight_words);
    $readmemh({qdir,"/constants.hex"},constants);
    $readmemh({qdir,"/angles_cos.hex"},cos_words);
    $readmemh({qdir,"/angles_sin.hex"},sin_words);
    headers_fd=$fopen("first_qkv_headers.bin","wb"); raw_fd=$fopen("first_qkv_dots.bin","wb");
    cache_fd=$fopen("first_qkv_cache.bin","wb"); desc_fd=$fopen("first_qkv_descriptors.bin","wb");
    check(headers_fd!=0 && raw_fd!=0 && cache_fd!=0 && desc_fd!=0,"fresh QKV transcripts");
    for(int i=0;i<5;i++)observed_bias[6*i+:6]=text_bias[i];
    @(negedge clk); qkv_active=1; command_valid=1;
    do @(posedge clk); while(command_ready!==1'b1);
    @(negedge clk); command_valid=0; angles_valid=1;
    for(angle_slot=0;angle_slot<16;angle_slot++)begin
        do @(posedge clk); while(angles_ready!==1'b1);
        @(negedge clk);
    end
    angles_valid=0;
    while(complete_valid!==1'b1) @(negedge clk);
    repeat(3)begin
        check(complete_valid && !complete_error && complete_tag===TAG && complete_generation===GENERATION &&
              projection_owner && !qkv_frame_ready && !cache_ack && !cache_pending && !operand_valid &&
              headers==46080 && operand_beats==737280 && text_beats==25600 && image_beats==56320 &&
              tensors==20 && jobs==20 && raw_values==40960 && commands==20480 && received==640 && confirmed==640 &&
              desc_reads==11 && desc_returns==11,"held complete first batch with every source accounted");
        @(negedge clk);
    end
    batch_ready=1; @(posedge clk); @(negedge clk); batch_ready=0;
    check(committed && committed_base===0 && committed_count===16 && projection_owner && !qkv_frame_ready &&
          owned && !reset_required,"the sixteen-slot cache prefix committed while the remaining frame waits");
    $fclose(headers_fd); $fclose(cache_fd); $fclose(raw_fd); $fclose(desc_fd);
    $display("PRE_FIRST_QKV_PASS tokens=16 text=5 image=11 descriptors=11 headers=%0d beats=%0d dots=%0d cache_acks=%0d",headers,operand_beats,raw_values,confirmed);
endtask
`endif
