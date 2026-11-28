    // Explicit external scratch model. Data becomes readable only at write ACK.
    // This model supplies no tensor products, probabilities or context values.
    localparam logic [63:0] SPOOL_BASE=64'h400,CODE_BASE=64'h4000;
    localparam integer SP_WORDS=2304;
    logic sp_wr_req_valid,sp_wr_req_ready,sp_wr_data_valid,sp_wr_data_ready,sp_wr_last;
    logic sp_wr_rsp_valid,sp_wr_rsp_ready,sp_wr_error;
    logic sp_rd_req_valid,sp_rd_req_ready,sp_rd_rsp_valid,sp_rd_rsp_ready,sp_rd_last,sp_rd_error;
    logic [63:0] sp_wr_address,sp_wr_data,sp_rd_address,sp_rd_data;
    logic [4:0] sp_wr_length,sp_rd_length;
    logic [63:0] sp_memory[SP_WORDS],sp_pending[16];
    logic [7:0] sp_code_gold[2048];
    bit sp_written[SP_WORDS];
    bit sp_writing=0,sp_acknowledging=0,sp_reading=0;
    integer sp_write_base,sp_write_len,sp_write_index,sp_write_delay;
    integer sp_read_base,sp_read_len,sp_read_index,sp_read_delay;
    integer sp_write_bursts=0,sp_read_bursts=0,sp_output_words=0;
    integer sp_probabilities=0,sp_query_counts[32],sp_probability_counts[32];
    bit sp_key_seen[32][281],sp_value_seen[32][281];

    task automatic spool_require(input logic cond,input string reason);
        if(cond!==1'b1)$fatal(1,"PREDICTED_SPOOL_ASSERT cycle=%0d %s",cycles,reason);
    endtask
    function automatic bit spool_selected(input integer head,key);
        return !a_committed_mask[head] || key<32 || key>=249;
    endfunction
    function automatic bit spool_burst(input logic [63:0] address,input logic [4:0] length,
                                       input bit is_write);
        if($isunknown({address,length}) || address[2:0]!=0)return 0;
        if(address>=SPOOL_BASE && address<SPOOL_BASE+8192)
            return address[6:0]==0 && length==16;
        if(address>=SPOOL_BASE+8192 && address<SPOOL_BASE+8448)return length==1;
        if(address>=CODE_BASE && address<CODE_BASE+2048)
            return is_write && address[4:0]==0 && length==4;
        return 0;
    endfunction
    assign sp_wr_req_ready=rst_n && !sp_writing && !sp_acknowledging && cycles%5!=0;
    assign sp_wr_data_ready=rst_n && sp_writing && cycles%4!=0;
    assign sp_wr_rsp_valid=rst_n && sp_acknowledging && sp_write_delay==0;
    assign sp_wr_error=0;
    assign sp_rd_req_ready=rst_n && !sp_reading && cycles%4!=2;
    assign sp_rd_rsp_valid=rst_n && sp_reading && sp_read_delay==0;
    assign sp_rd_data=sp_reading ? sp_memory[sp_read_base+sp_read_index]:'0;
    assign sp_rd_last=sp_reading && sp_read_index==sp_read_len-1;
    assign sp_rd_error=0;

    always @(posedge clk)begin : spool_external_memory
        if(!rst_n)begin
            sp_writing<=0;sp_acknowledging<=0;sp_reading<=0;
            sp_write_bursts<=0;sp_read_bursts<=0;sp_output_words<=0;
            foreach(sp_written[w])sp_written[w]<=0;
        end else begin
            if(sp_wr_req_valid && sp_wr_req_ready)begin
                spool_require(spool_burst(sp_wr_address,sp_wr_length,1),"invalid write burst");
                sp_writing<=1;sp_write_base<=int'(sp_wr_address>>3);sp_write_len<=int'(sp_wr_length);
                sp_write_index<=0;sp_write_bursts<=sp_write_bursts+1;
            end
            if(sp_wr_data_valid && sp_wr_data_ready)begin
                spool_require(!$isunknown(sp_wr_data) && sp_wr_last===(sp_write_index==sp_write_len-1),"write payload/LAST");
                sp_pending[sp_write_index]<=sp_wr_data;
                if(sp_wr_last)begin sp_writing<=0;sp_acknowledging<=1;sp_write_delay<=2;end
                else sp_write_index<=sp_write_index+1;
            end
            if(sp_acknowledging && sp_write_delay>0)sp_write_delay<=sp_write_delay-1;
            if(sp_wr_rsp_valid && sp_wr_rsp_ready)begin
                for(int j=0;j<sp_write_len;j++)begin
                    spool_require(!sp_written[sp_write_base+j],"duplicate scratch/context write");
                    sp_memory[sp_write_base+j]<=sp_pending[j];sp_written[sp_write_base+j]<=1;
                end
                if(sp_write_base>=int'(CODE_BASE>>3))sp_output_words<=sp_output_words+sp_write_len;
                sp_acknowledging<=0;
            end
            if(sp_rd_req_valid && sp_rd_req_ready)begin
                spool_require(spool_burst(sp_rd_address,sp_rd_length,0),"invalid read burst");
                sp_read_base<=int'(sp_rd_address>>3);sp_read_len<=int'(sp_rd_length);
                sp_read_index<=0;sp_reading<=1;sp_read_delay<=2;sp_read_bursts<=sp_read_bursts+1;
            end
            if(sp_reading && sp_read_delay>0)sp_read_delay<=sp_read_delay-1;
            if(sp_rd_rsp_valid && sp_rd_rsp_ready)begin
                spool_require(sp_written[sp_read_base+sp_read_index],"read before actual write ACK");
                if(sp_rd_last)sp_reading<=0;
                else begin sp_read_index<=sp_read_index+1;sp_read_delay<=cycles%3;end
            end
        end
    end

    always @(posedge clk)begin : predicted_spool_traversal
        integer probability_head;
        if(!rst_n)begin
            sp_probabilities<=0;
            foreach(sp_key_seen[h,k])sp_key_seen[h][k]<=0;
            foreach(sp_value_seen[h,k])sp_value_seen[h][k]<=0;
            foreach(sp_query_counts[h])sp_query_counts[h]<=0;
            foreach(sp_probability_counts[h])sp_probability_counts[h]<=0;
        end else if(context_phase)begin
            if(mask_valid && mask_ready)begin
                spool_require(!a_cfg_error && mask_heads===32'hffffffff &&
                    mask_streaming===a_cfg[0][31:0],"actual mask/configuration not accepted unchanged");
                $display("PREDICTED_SPOOL_CFG_ACCEPT query=280 visible=281 streaming=%08h tag=%08h epoch=%04h",mask_streaming,mask_tag,mask_epoch);
            end
            if(a_req_valid && a_req_ready)begin
                if(a_req_kind==0)begin
                    spool_require(a_req_key===10'd0,"query request key index");
                    sp_query_counts[a_req_head]<=sp_query_counts[a_req_head]+1;
                end else begin
                    spool_require(spool_selected(int'(a_req_head),int'(a_req_key)),"unselected key/value request");
                    if(a_req_kind==1)begin
                        spool_require(!sp_key_seen[a_req_head][a_req_key],"duplicate key request");
                        sp_key_seen[a_req_head][a_req_key]<=1;
                    end else if(a_req_kind==2)begin
                        spool_require(!sp_value_seen[a_req_head][a_req_key],"duplicate value request");
                        sp_value_seen[a_req_head][a_req_key]<=1;
                    end
                end
            end
            if(attention_softmax_response.out_valid && attention_softmax.out_ready)begin
                spool_require(!$isunknown({attention_softmax.owner,attention_softmax_response.out_last,
                    attention_softmax_response.probability}) && attention_softmax.owner<20,"probability descriptor");
                probability_head=int'(attention.broker.wave_heads[attention_softmax.owner]);
                spool_require(!$isunknown(attention.broker.wave_heads[attention_softmax.owner]),"probability head binding");
                spool_require(sp_probability_counts[probability_head]<(a_committed_mask[probability_head]?64:281),"extra probability");
                spool_require(attention_softmax_response.out_last===
                    (sp_probability_counts[probability_head]+1==(a_committed_mask[probability_head]?64:281)),"probability LAST");
                sp_probability_counts[probability_head]<=sp_probability_counts[probability_head]+1;
                sp_probabilities<=sp_probabilities+1;
            end
        end
    end

    task automatic check_spool_row;
        integer raw_word,code_word,unit_word,selected;
        spool_require(a_done===1'b1 && a_error===1'b0 && a_reset===1'b0 &&
            a_done_tag===PredictionTag && a_done_query===16'd280 && a_done_epoch===PredictionEpoch,
            "successful completion identity");
        spool_require(a_done_unit===a_cfg[5][9:0],"common signed10 row unit");
        spool_require(sp_write_bursts==160 && sp_read_bursts==96 && sp_output_words==256 &&
            !sp_reading && !sp_writing && !sp_acknowledging,"spool extent/ACK/quiet coverage");
        spool_require(sp_probabilities==4435,"probability count");
        for(int h=0;h<32;h++)begin
            selected=a_committed_mask[h]?64:281;
            spool_require(sp_probability_counts[h]==selected && sp_query_counts[h]==(selected+31)/32,"per-head probability/query count");
            for(int k=0;k<281;k++)
                spool_require(sp_key_seen[h][k]===spool_selected(h,k) &&
                    sp_value_seen[h][k]===spool_selected(h,k),"exact per-head key/value set");
            unit_word=int'(SPOOL_BASE>>3)+1024+h;
            spool_require(sp_written[unit_word] && sp_memory[unit_word]==={55'd0,a_cfg[2][(h/8)*9+:9]},"persisted unit");
            for(int lane=0;lane<64;lane++)begin
                raw_word=int'(SPOOL_BASE>>3)+32*h+lane/2;
                code_word=int'(CODE_BASE>>3)+8*h+lane/8;
                spool_require(sp_written[raw_word] &&
                    sp_memory[raw_word][32*(lane%2)+:32]===a_gold[h][32*lane+:32],"raw signed32 accumulator");
                spool_require(sp_written[code_word] &&
                    sp_memory[code_word][8*(lane%8)+:8]===sp_code_gold[64*h+lane],"calibrated output code");
            end
        end
        $display("PREDICTED_CURRENT_SPOOL_PASS heads=32 query=280 visible=281 streaming=%08h selected_pairs=4435 probabilities=4435 raw_lanes=2048 codes=2048 unit=%0d",a_committed_mask,a_done_unit);
    endtask
