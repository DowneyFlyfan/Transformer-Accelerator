`timescale 1ns/1ps
`default_nettype none

package tri_oracle_attention_raw_row_types_v1;
    typedef struct packed {
        // Mixed frames retain these separate signed-35 text / replay arenas.
        // New fields precede the original image descriptor to preserve its bit order.
        logic [63:0] text_source_base,text_source_bytes,text_target_base,text_target_bytes;
        logic signed [9:0] text_source_unit;
        logic [10:0] frame_tokens;
        logic [31:0] source_tag,target_tag_base;
        logic [4:0] layer;
        logic [15:0] source_epoch,target_epoch;
        logic [9:0] image_start,row_count,raw_rank,original_root;
        logic [63:0] raw_base,raw_bytes,metadata_base,metadata_bytes,O_base,O_bytes;
        logic [63:0] target_raw_base,target_raw_bytes,target_metadata_base,target_metadata_bytes;
        logic [287:0] O_units;
    } job_t;
endpackage

package tri_oracle_attention_raw_row_math_v1;
    // Calibrated O units[-13,-4], original RAW unit[-32,127]. For the row
    // common unit m=min(raw unit,min O units), shifts are at most140 and28.
    // |sum|<=2^171+2^35<2^172; signed173 is sufficient, signed172 is not.
    function automatic logic signed [172:0] exact_sum(
        input logic signed [31:0] raw_code,input logic signed [7:0] O_code,
        input integer raw_unit,O_unit,common_unit);
        logic signed [172:0] r,o;
        r={{141{raw_code[31]}},raw_code};o={{165{O_code[7]}},O_code};
        return (r<<<(raw_unit-common_unit))+(o<<<(O_unit-common_unit));
    endfunction
    function automatic logic [172:0] magnitude(input logic signed [172:0] value);
        return value[172] ? (~$unsigned(value)+173'd1):$unsigned(value);
    endfunction
    function automatic logic unit_fits(input logic [172:0] peak,input integer common_unit,unit);
        integer delta;logic [172:0] upper,mask;
        delta=unit-common_unit;
        if(delta<0)return peak<=(173'd2147483647>>(-delta));
        if(delta>=173)return 1;
        upper=peak>>delta;mask=(173'd1<<delta)-173'd1;
        return upper<173'd2147483647 || (upper==173'd2147483647 && (peak&mask)==0);
    endfunction
    typedef struct packed {logic bad;logic signed [31:0] code;} recode_t;
    function automatic recode_t recode(input logic signed [172:0] value,input integer common_unit,unit);
        logic [172:0] absolute_value,rounded;integer delta;recode_t result;
        absolute_value=magnitude(value);delta=unit-common_unit;rounded=0;result='0;
        if(delta>0)begin
            if(delta<173)rounded=absolute_value>>delta;
            if(delta<=173 && absolute_value[delta-1])rounded=rounded+173'd1;
        end else if(delta==0)rounded=absolute_value;
        else if(-delta<173)begin
            if(absolute_value>(173'd2147483647>>(-delta)))result.bad=1;
            rounded=absolute_value<<(-delta);
        end else if(absolute_value!=0)result.bad=1;
        if(unit < -32 || unit>127 || rounded>173'd2147483647)result.bad=1;
        result.code=value[172] ? -$signed(rounded[31:0]):$signed(rounded[31:0]);
        return result;
    endfunction
endpackage

// A row publisher, not a frame sequencer. Caller supplies only an actually
// committed O-code archive and retains the source/target allocations and owner.
// Two passes reread original RAW and O codes: exact row peak, then ONE recode.
// Only128successful64B targetRAW responses permit the16B metadata write; only
// its successful response permits healthy rowDone. No POSTcfg/full-frame grant.
// The general signed9 O-unit ABI is preserved, but this implementation explicitly
// REJECTS units outside the frozen calibrated[-13,-4] domain; it never clamps.
module tri_oracle_attention_raw_row_publisher_v1 (
    input wire logic clk,rst_n,cancel,owner_held,cfg_valid,
    output logic cfg_ready,
    input wire tri_oracle_attention_raw_row_types_v1::job_t cfg_job,
    output wire tri_oracle_attention_raw_row_types_v1::job_t held_job,
    output logic row_done_valid,row_done_error,
    input wire logic row_done_ready,
    output logic [31:0] row_done_tag,
    output logic [9:0] row_done_rank,row_done_root,
    output logic signed [7:0] selected_unit,
    output logic [63:0] selected_epsilon,
    output logic [8:0] raw_ACK_count,
    output logic metadata_ACK,busy,fault,reset_required,
    output logic rd_req_valid,
    input wire logic rd_req_ready,
    output logic [63:0] rd_address,
    output logic [4:0] rd_length,
    input wire logic rd_rsp_valid,rd_last,rd_error,
    output logic rd_rsp_ready,
    input wire logic [63:0] rd_data,
    output logic wr_req_valid,
    input wire logic wr_req_ready,
    output logic [63:0] wr_address,
    output logic [4:0] wr_length,
    output logic wr_data_valid,
    input wire logic wr_data_ready,
    output logic [63:0] wr_data,
    output logic wr_last,wr_rsp_ready,
    input wire logic wr_rsp_valid,wr_error
);
    import tri_oracle_attention_raw_row_types_v1::*;
    import tri_oracle_attention_raw_row_math_v1::*;
    typedef enum logic [3:0] {Idle,ReadHeader,ReadData,DrainRead,CheckMetadata,Process,
        SelectUnit,WriteHeader,WriteData,WriteAck,Done,Poison} state_t;
    typedef enum logic [1:0] {Metadata,Raw,OCode} read_kind_t;
    state_t state;read_kind_t read_kind;
    job_t saved;
    logic failed,launched,replay,write_metadata,cfg_bad,cfg_unknown,data_unknown;
    logic [6:0] line_index;
    logic [3:0] beat,lane;
    logic [511:0] raw_line,result_line;
    logic [127:0] source_metadata,O_line,target_metadata,expected_source_metadata;
    logic signed [7:0] raw_unit,unit_scan;
    logic signed [9:0] common_unit,min_O_unit,saved_min_O_unit;
    logic signed [31:0] raw_value;
    logic signed [7:0] O_value;
    integer O_unit,channel;
    logic signed [172:0] lane_sum;
    logic [172:0] peak,lane_magnitude;
    recode_t converted;
    logic [64:0] read_end[3],write_end[2];
    logic [63:0] read_base[3],write_base[2];
    logic [32:0] target_tag;
    logic [10:0] global_position;

    function automatic logic overlap(input logic [63:0] a,b,input logic [64:0] ae,be);
        return {1'b0,a}<=be && {1'b0,b}<=ae;
    endfunction
    always_comb begin
        cfg_unknown=0;data_unknown=0;
        // synthesis translate_off
        cfg_unknown=$isunknown({cfg_job.source_tag,cfg_job.target_tag_base,cfg_job.layer,
            cfg_job.source_epoch,cfg_job.target_epoch,cfg_job.image_start,cfg_job.row_count,
            cfg_job.raw_rank,cfg_job.original_root,cfg_job.raw_base,cfg_job.raw_bytes,
            cfg_job.metadata_base,cfg_job.metadata_bytes,cfg_job.O_base,cfg_job.O_bytes,
            cfg_job.target_raw_base,cfg_job.target_raw_bytes,cfg_job.target_metadata_base,
            cfg_job.target_metadata_bytes,cfg_job.O_units});
        data_unknown=$isunknown(rd_data);
        // synthesis translate_on
    end
    always_comb begin
        read_base[0]=cfg_job.raw_base;read_base[1]=cfg_job.metadata_base;read_base[2]=cfg_job.O_base;
        write_base[0]=cfg_job.target_raw_base;write_base[1]=cfg_job.target_metadata_base;
        read_end[0]={1'b0,cfg_job.raw_base}+{1'b0,cfg_job.raw_bytes}-1;
        read_end[1]={1'b0,cfg_job.metadata_base}+{1'b0,cfg_job.metadata_bytes}-1;
        read_end[2]={1'b0,cfg_job.O_base}+{1'b0,cfg_job.O_bytes}-1;
        write_end[0]={1'b0,cfg_job.target_raw_base}+{1'b0,cfg_job.target_raw_bytes}-1;
        write_end[1]={1'b0,cfg_job.target_metadata_base}+{1'b0,cfg_job.target_metadata_bytes}-1;
        cfg_bad=cfg_unknown || cfg_job.layer>=22 || cfg_job.row_count==0 || cfg_job.row_count>576 ||
            cfg_job.raw_rank>=cfg_job.row_count || cfg_job.original_root>=576 ||
            (11'(cfg_job.image_start)+11'(cfg_job.original_root))>1023 ||
            (11'(cfg_job.image_start)+11'(cfg_job.row_count))>1024 ||
            ({1'b0,cfg_job.target_tag_base}+33'd575)>33'hffffffff ||
            cfg_job.raw_base[5:0]!=0 || cfg_job.raw_bytes[5:0]!=0 || cfg_job.metadata_base[3:0]!=0 ||
            cfg_job.metadata_bytes[3:0]!=0 || cfg_job.O_base[5:0]!=0 || cfg_job.O_bytes<2048 ||
            cfg_job.target_raw_base[5:0]!=0 || cfg_job.target_raw_bytes[5:0]!=0 ||
            cfg_job.target_metadata_base[3:0]!=0 || cfg_job.target_metadata_bytes[3:0]!=0 ||
            65'(cfg_job.raw_bytes)<(65'(cfg_job.image_start)+65'(cfg_job.row_count))*8192 ||
            65'(cfg_job.target_raw_bytes)<(65'(cfg_job.image_start)+65'(cfg_job.row_count))*8192 ||
            65'(cfg_job.metadata_bytes)<65'(cfg_job.row_count)*16 ||
            65'(cfg_job.target_metadata_bytes)<65'(cfg_job.row_count)*16;
        min_O_unit=10'sd255;
        for(int g=0;g<32;g++)begin
            if($signed(cfg_job.O_units[g*9+:9]) < -13 || $signed(cfg_job.O_units[g*9+:9]) > -4)cfg_bad=1;
            if(10'($signed(cfg_job.O_units[g*9+:9]))<min_O_unit)min_O_unit=10'($signed(cfg_job.O_units[g*9+:9]));
        end
        for(int i=0;i<3;i++)if(read_end[i][64])cfg_bad=1;
        for(int i=0;i<2;i++)begin
            if(write_end[i][64])cfg_bad=1;
            for(int j=0;j<3;j++)if(overlap(write_base[i],read_base[j],write_end[i],read_end[j]))cfg_bad=1;
        end
        if(overlap(write_base[0],write_base[1],write_end[0],write_end[1]))cfg_bad=1;
    end
    always_comb begin
        global_position={1'b0,saved.image_start}+{1'b0,saved.original_root};
        target_tag={1'b0,saved.target_tag_base}+33'(saved.raw_rank);
        expected_source_metadata={5'd0,saved.source_epoch,saved.layer,global_position[9:0],saved.raw_rank,saved.original_root,
            source_metadata[71:64],raw32_residual_math_v1::physical_epsilon($signed(source_metadata[71:64]))};
        target_metadata={5'd0,saved.target_epoch,saved.layer,global_position[9:0],saved.raw_rank,saved.original_root,selected_unit,selected_epsilon};
        channel=int'(line_index)*16+int'(lane);
        raw_value=$signed(raw_line[int'(lane)*32+:32]);O_value=$signed(O_line[int'(lane)*8+:8]);
        O_unit=int'($signed(saved.O_units[(channel/64)*9+:9]));
        lane_sum=exact_sum(raw_value,O_value,int'(raw_unit),O_unit,int'(common_unit));
        lane_magnitude=magnitude(lane_sum);converted=recode(lane_sum,int'(common_unit),int'(selected_unit));
    end
    assign held_job=saved;
    assign cfg_ready=rst_n && state==Idle && owner_held===1'b1 && cancel===1'b0;
    assign busy=state!=Idle;assign fault=failed;assign reset_required=failed&&launched;
    assign row_done_valid=rst_n&&state==Done;assign row_done_error=failed;
    assign row_done_tag=target_tag[31:0];assign row_done_rank=saved.raw_rank;assign row_done_root=saved.original_root;
    assign rd_req_valid=rst_n&&state==ReadHeader;
    assign rd_rsp_ready=rst_n&&(state==ReadData||state==DrainRead);
    assign rd_address=read_kind==Metadata ? saved.metadata_base+64'(saved.raw_rank)*16 : read_kind==Raw ?
        saved.raw_base+(64'(saved.image_start)+64'(saved.raw_rank))*8192+64'(line_index)*64 : saved.O_base+64'(line_index)*16;
    assign rd_length=read_kind==Metadata ? 5'd2 : read_kind==Raw ? 5'd8:5'd2;
    assign wr_req_valid=rst_n&&state==WriteHeader;
    assign wr_address=write_metadata ? saved.target_metadata_base+64'(saved.raw_rank)*16 :
        saved.target_raw_base+(64'(saved.image_start)+64'(saved.raw_rank))*8192+64'(line_index)*64;
    assign wr_length=write_metadata ? 5'd2:5'd8;
    assign wr_data_valid=rst_n&&state==WriteData;
    assign wr_data=write_metadata ? target_metadata[int'(beat)*64+:64]:result_line[int'(beat)*64+:64];
    assign wr_last={1'b0,beat}==wr_length-1;
    assign wr_rsp_ready=rst_n&&state==WriteAck;

    always_ff @(posedge clk or negedge rst_n)begin
        if(!rst_n)begin
            state<=Idle;read_kind<=Metadata;saved<='0;failed<=0;launched<=0;replay<=0;write_metadata<=0;
            line_index<=0;beat<=0;lane<=0;raw_line<=0;O_line<=0;result_line<=0;source_metadata<=0;
            raw_unit<=0;common_unit<=0;saved_min_O_unit<=0;unit_scan<=-32;selected_unit<=0;selected_epsilon<=0;peak<=0;raw_ACK_count<=0;metadata_ACK<=0;
        end else begin
            if(state!=Idle&&state!=Done&&state!=Poison&&(owner_held!==1'b1||cancel!==1'b0))failed<=1;
            case(state)
                Idle: if(cfg_valid&&cfg_ready)begin
                    saved<=cfg_job;saved_min_O_unit<=min_O_unit;failed<=cfg_bad;launched<=0;replay<=0;line_index<=0;beat<=0;lane<=0;peak<=0;
                    raw_ACK_count<=0;metadata_ACK<=0;selected_unit<=0;selected_epsilon<=0;unit_scan<=-32;write_metadata<=0;
                    read_kind<=Metadata;state<=cfg_bad?Done:ReadHeader;
                end
                ReadHeader: if(rd_req_ready)begin launched<=1;beat<=0;state<=ReadData;end
                ReadData: if(rd_rsp_valid)begin
                    if(rd_error!==1'b0||data_unknown)failed<=1;
                    case(read_kind)
                        Metadata:source_metadata[int'(beat)*64+:64]<=rd_data;
                        Raw:raw_line[int'(beat)*64+:64]<=rd_data;
                        default:O_line[int'(beat)*64+:64]<=rd_data;
                    endcase
                    if(rd_last!==({1'b0,beat}==rd_length-1))begin
                        failed<=1;state <= rd_last === 1'b1 ? Done : DrainRead;
                    end else if(rd_last===1'b1)begin
                        if(failed||rd_error!==1'b0||data_unknown||cancel!==1'b0||owner_held!==1'b1)state<=Done;
                        else case(read_kind)
                            Metadata:state<=CheckMetadata;
                            Raw:begin read_kind<=OCode;state<=ReadHeader;end
                            default:begin lane<=0;state<=Process;end
                        endcase
                    end else beat<=beat+1;
                end
                DrainRead: if(rd_rsp_valid&&rd_last===1'b1)state<=Done;
                CheckMetadata:begin
                    if(failed||cancel!==1'b0||owner_held!==1'b1||source_metadata!==expected_source_metadata||$signed(source_metadata[71:64]) < -32)begin failed<=1;state<=Done;end
                    else begin
                        raw_unit<=$signed(source_metadata[71:64]);
                        common_unit<=10'($signed(source_metadata[71:64]))<saved_min_O_unit ? 10'($signed(source_metadata[71:64])):saved_min_O_unit;
                        read_kind<=Raw;state<=ReadHeader;
                    end
                end
                Process:begin
                    if(failed||cancel!==1'b0||owner_held!==1'b1)begin failed<=1;state<=Done;end
                    else begin
                        if(!replay)begin if(lane_magnitude>peak)peak<=lane_magnitude;end
                        else if(converted.bad)begin failed<=1;state<=Done;end
                        else result_line[int'(lane)*32+:32]<=converted.code;
                        if(!replay||!converted.bad)begin
                            if(lane==15)begin
                                if(replay)begin write_metadata<=0;beat<=0;state<=WriteHeader;end
                                else if(line_index==127)state<=SelectUnit;
                                else begin line_index<=line_index+1;read_kind<=Raw;state<=ReadHeader;end
                            end else lane<=lane+1;
                        end
                    end
                end
                SelectUnit:begin
                    if(failed||cancel!==1'b0||owner_held!==1'b1)begin failed<=1;state<=Done;end
                    else if(peak==0||unit_fits(peak,int'(common_unit),int'(unit_scan)))begin
                        selected_unit<=peak==0 ? 8'sd0:unit_scan;
                        selected_epsilon<=raw32_residual_math_v1::physical_epsilon(peak==0 ? 8'sd0:unit_scan);
                        replay<=1;line_index<=0;read_kind<=Raw;state<=ReadHeader;
                    end else if(unit_scan==127)begin failed<=1;state<=Done;end
                    else unit_scan<=unit_scan+1;
                end
                WriteHeader: if(wr_req_ready)begin beat<=0;state<=WriteData;end
                WriteData: if(wr_data_ready)begin if(wr_last)state<=WriteAck;else beat<=beat+1;end
                WriteAck: if(wr_rsp_valid)begin
                    if(wr_error!==1'b0)begin failed<=1;state<=Done;end
                    else if(failed||cancel!==1'b0||owner_held!==1'b1)begin failed<=1;state<=Done;end
                    else if(write_metadata)begin metadata_ACK<=1;state<=Done;end
                    else begin
                        raw_ACK_count<=raw_ACK_count+1;
                        if(line_index==127)begin write_metadata<=1;beat<=0;state<=WriteHeader;end
                        else begin line_index<=line_index+1;read_kind<=Raw;state<=ReadHeader;end
                    end
                end
                Done: if(row_done_ready)state<=failed&&launched?Poison:Idle;
                default:begin end
            endcase
        end
    end
endmodule
`default_nettype wire
