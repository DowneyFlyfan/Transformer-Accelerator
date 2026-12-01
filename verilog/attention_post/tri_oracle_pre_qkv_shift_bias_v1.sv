`timescale 1ns/1ps
`default_nettype none
// Resolve the image portion of one offered QKV batch before the tensor
// engine accepts it. Text lanes retain their separately supplied scale.
// Each image fetch uses the leased PRE store's compact descriptor address.
module tri_oracle_pre_qkv_shift_bias_v1 (
    input logic clk,rst_n,cancel,begin_frame,
    input logic signed [8:0] frame_common_unit,
    input logic [31:0] pre_tag,
    input logic [9:0] image_start,input_rows,kept,
    input logic new_image,
    input logic batch_offer,batch_accept,
    input logic [9:0] batch_slot,
    input logic [4:0] batch_tokens,
    input logic [31:0] batch_tag,batch_generation,
    input logic [95:0] text_biases,
    output logic prepared,busy,fault,
    output logic [95:0] biases,
    output logic req_valid,input logic req_ready,
    output logic [9:0] req_word,
    input logic rsp_valid,output logic rsp_ready,input logic rsp_error,
    input logic [63:0] rsp_data
);
    typedef enum logic [2:0] {Idle,ReadRequest,ReadResponse,Prepared,Faulted} state_t;
    state_t state;
    logic signed [8:0] common_unit;
    logic signed [9:0] delta;
    logic [10:0] image_end,batch_end,first_image,after_images;
    logic [9:0] rank,previous_rank,previous_root,previous_input_rank,held_slot;
    logic [4:0] lane,remaining,held_tokens;
    logic [31:0] held_tag,held_generation;
    logic [32:0] input_rank;
    logic [95:0] starting_bias;
    logic previous,request_changed,descriptor_bad,aborted;
    assign image_end=11'(image_start)+11'(kept);
    assign batch_end=11'(batch_slot)+11'(batch_tokens);
    assign first_image={1'b0,batch_slot}>{1'b0,image_start} ? {1'b0,batch_slot}:{1'b0,image_start};
    assign after_images=batch_end<image_end ? batch_end:image_end;
    assign input_rank={1'b0,rsp_data[31:0]}-{1'b0,pre_tag};
    assign delta=$signed({common_unit[8],common_unit})-$signed({rsp_data[60],rsp_data[60:52]});
    assign request_changed=!batch_offer || batch_slot!=held_slot || batch_tokens!=held_tokens ||
                           batch_tag!=held_tag || batch_generation!=held_generation;
    assign req_valid=state==ReadRequest;
    assign req_word=10'd256+rank;
    assign rsp_ready=state==ReadResponse;
    assign busy=state!=Idle;
    assign prepared=state==Prepared && !cancel && !request_changed;
    assign fault=aborted || state==Faulted;
    always_comb begin
        starting_bias='0;
        for(int i=0;i<16;i++) begin
            if(i<batch_tokens && (11'(batch_slot)+11'(i)<11'(image_start) ||
                                  11'(batch_slot)+11'(i)>=image_end))
                starting_bias[6*i+:6]=text_biases[6*i+:6];
        end
        descriptor_bad=rsp_error || rsp_data[63:61]!=3'b010 || rsp_data[51:42]!=rank ||
            rsp_data[41:32]>=576 || rsp_data[41:32]<rank || input_rank[32] ||
            input_rank>=33'(input_rows) || input_rank<33'(rank) ||
            (new_image && input_rank!=33'(rsp_data[41:32])) ||
            11'(image_start)+11'(rsp_data[41:32])>1023 ||
            (previous && rank==previous_rank+1'b1 &&
             (rsp_data[41:32]<=previous_root || input_rank<=33'(previous_input_rank))) ||
            delta<10'sd0 || delta>10'sd63;
        // synthesis translate_off
        if($isunknown({rsp_error,rsp_data,common_unit})) descriptor_bad=1;
        // synthesis translate_on
    end
    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            state<=Idle; aborted<=0; previous<=0; biases<='0; common_unit<='0;
            rank<=0; lane<=0; remaining<=0;
            held_slot<=0; held_tokens<=0; held_tag<=0; held_generation<=0;
            previous_rank<=0; previous_root<=0; previous_input_rank<=0;
        end else begin
            if(begin_frame && state==Idle) begin common_unit<=frame_common_unit; previous<=0; end
            // An already offered read and its response are drained even if the
            // job is cancelled. Its data never reach a projection command.
            if(state!=Idle && (cancel || request_changed)) aborted<=1;
            case(state)
                Idle: if(batch_offer && !cancel) begin
                    held_slot<=batch_slot; held_tokens<=batch_tokens; held_tag<=batch_tag;
                    held_generation<=batch_generation; biases<=starting_bias;
                    if(batch_tokens==0 || batch_tokens>16 || batch_end>1024 ||
                       kept==0 || kept>576 || input_rows<kept || image_end>1024) state<=Faulted;
                    else if(first_image<after_images) begin
                        rank<=10'(first_image-11'(image_start)); lane<=5'(first_image-11'(batch_slot));
                        remaining<=5'(after_images-first_image); state<=ReadRequest;
                    end else state<=Prepared;
                end
                ReadRequest: if(req_ready) state<=ReadResponse;
                ReadResponse: if(rsp_valid) begin
                    if(descriptor_bad || aborted || request_changed || cancel) state<=Faulted;
                    else begin
                        biases[6*lane+:6]<=delta[5:0];
                        previous<=1; previous_rank<=rank; previous_root<=rsp_data[41:32];
                        previous_input_rank<=input_rank[9:0];
                        if(remaining==1) state<=Prepared;
                        else begin
                            rank<=rank+1'b1; lane<=lane+1'b1;
                            remaining<=remaining-1'b1; state<=ReadRequest;
                        end
                    end
                end
                Prepared: if(aborted || request_changed || cancel) state<=Faulted;
                    else if(batch_accept) state<=Idle;
                Faulted: state<=Faulted;
                default: state<=Faulted;
            endcase
        end
    end
endmodule
`default_nettype wire
