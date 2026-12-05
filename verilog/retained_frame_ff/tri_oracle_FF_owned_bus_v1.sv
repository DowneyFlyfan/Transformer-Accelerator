`timescale 1ns/1ps
// Source candidate. Register each physical header BEFORE exposure; accept no
// fresh header after an independent fault. A previously exposed header and its
// owned response/data/ACK remain drainable. No payload RAM or arithmetic exists.
module tri_oracle_FF_owned_read_v1 #(
  parameter int unsigned Clients=3
)(
  input logic clk,rst_n,fresh_permitted,
  input logic [Clients-1:0] client_valid,
  output logic [Clients-1:0] client_ready,
  input logic [Clients-1:0][63:0] client_address,
  input logic [Clients-1:0][4:0] client_length,
  output logic [Clients-1:0] client_rsp_valid,
  input logic [Clients-1:0] client_rsp_ready,
  output logic [Clients-1:0] client_rsp_last,client_rsp_error,
  output logic [Clients-1:0][63:0] client_rsp_data,
  output logic req_valid,input logic req_ready,
  output logic [63:0] req_address,output logic [4:0] req_length,
  input logic rsp_valid,rsp_last,rsp_error,input logic [63:0] rsp_data,
  output logic rsp_ready,output logic fault,unowned_response,quiet
);
  // Reduction XOR of a packed input is X if any bit is X or Z.
  // Only simulation can observe these values on a digital interface.
  function automatic logic simulation_unknown(input logic parity);
    simulation_unknown = 1'b0;
    // synthesis translate_off
    simulation_unknown = $isunknown(parity);
    // synthesis translate_on
  endfunction
  localparam int OwnerBits=Clients<2 ? 1:$clog2(Clients);
  logic offer,owned,quarantine,sticky;
  logic [OwnerBits-1:0] owner;
  logic [63:0] address;
  logic [4:0] length,beat;
  logic bad,request_fire,response_fire;
  integer selected;
  always_comb begin
    selected=-1;
    for(integer c=Clients-1;c>=0;c--)if(client_valid[c]===1'b1)selected=c;
    req_valid=(rst_n===1'b1) && offer;req_address=address;req_length=length;
    client_ready='0;client_rsp_valid='0;client_rsp_last='0;client_rsp_error='0;client_rsp_data='0;
    if(offer)client_ready[owner]=(req_ready===1'b1);
    if(owned && !quarantine)begin
      client_rsp_valid[owner]=(rsp_valid===1'b1);
      client_rsp_last[owner]=rsp_last;client_rsp_error[owner]=rsp_error;client_rsp_data[owner]=rsp_data;
    end
    rsp_ready=(rst_n===1'b1) && owned && !quarantine && (client_rsp_ready[owner]===1'b1);
    request_fire=req_valid && (req_ready===1'b1);
    response_fire=(rsp_valid===1'b1) && rsp_ready;
    unowned_response=(rst_n===1'b1) && (rsp_valid!==1'b0) && !owned;
    bad=(rst_n===1'b1) && (simulation_unknown(^rsp_valid) || unowned_response ||
      (offer && (simulation_unknown(^req_ready) || client_valid[owner]!==1'b1 ||
        client_address[owner]!==address || client_length[owner]!==length)) ||
      (owned && simulation_unknown(^client_rsp_ready[owner])) ||
      (response_fire && (rsp_error!==1'b0 || simulation_unknown(^{rsp_data,rsp_last}) || rsp_last!==(beat+1==length))));
    if(!offer && !owned)begin
      if(simulation_unknown(^client_valid))bad=1;
      if(selected>=0 && (simulation_unknown(^{client_address[selected],client_length[selected]}) ||
        client_length[selected]==0 || client_length[selected]>16))bad=1;
    end
    fault=sticky || quarantine || bad;
    quiet=(rst_n===1'b1) && !offer && !owned && !quarantine && rsp_valid===1'b0;
  end
  always_ff @(posedge clk or negedge rst_n)begin
    if(!rst_n)begin offer<=0;owned<=0;quarantine<=0;sticky<=0;owner<=0;address<=0;length<=0;beat<=0;end
    else begin
      if(bad)sticky<=1;
      if(simulation_unknown(^rsp_valid) || unowned_response || (offer && simulation_unknown(^req_ready)) ||
        (response_fire && rsp_last!==(beat+1==length)))quarantine<=1;
      if(!offer && !owned && !sticky && !quarantine && !bad && fresh_permitted===1'b1 && selected>=0)begin
        offer<=1;owner<=OwnerBits'(selected);address<=client_address[selected];length<=client_length[selected];beat<=0;
      end
      if(request_fire)begin offer<=0;owned<=1;beat<=0;end
      if(response_fire)begin if(rsp_last===1'b1 && beat+1==length)owned<=0;else beat<=beat+1'b1;end
    end
  end
endmodule

module tri_oracle_FF_owned_write_v1 #(
  parameter int unsigned Clients=2
)(
  input logic clk,rst_n,fresh_permitted,
  input logic [Clients-1:0] client_valid,
  output logic [Clients-1:0] client_ready,
  input logic [Clients-1:0][63:0] client_address,
  input logic [Clients-1:0][4:0] client_length,
  input logic [Clients-1:0] client_data_valid,client_last,
  output logic [Clients-1:0] client_data_ready,
  input logic [Clients-1:0][63:0] client_data,
  input logic [Clients-1:0][7:0] client_strobe,
  output logic [Clients-1:0] client_ACK_valid,client_ACK_error,
  input logic [Clients-1:0] client_ACK_ready,
  output logic req_valid,input logic req_ready,
  output logic [63:0] address,output logic [4:0] length,
  output logic data_valid,input logic data_ready,
  output logic [63:0] data,output logic [7:0] strobe,output logic last,
  input logic ACK_valid,ACK_error,output logic ACK_ready,
  output logic fault,unowned_response,quiet
);
  // Reduction XOR of a packed input is X if any bit is X or Z.
  // Only simulation can observe these values on a digital interface.
  function automatic logic simulation_unknown(input logic parity);
    simulation_unknown = 1'b0;
    // synthesis translate_off
    simulation_unknown = $isunknown(parity);
    // synthesis translate_on
  endfunction
  localparam int OwnerBits=Clients<2 ? 1:$clog2(Clients);
  logic offer,owned,all_data,quarantine,sticky;
  logic [OwnerBits-1:0] owner;
  logic [4:0] beat;
  logic bad,request_fire,data_fire,ACK_fire;
  integer selected;
  always_comb begin
    selected=-1;for(integer c=Clients-1;c>=0;c--)if(client_valid[c]===1'b1)selected=c;
    req_valid=(rst_n===1'b1) && offer;client_ready='0;client_data_ready='0;client_ACK_valid='0;client_ACK_error='0;
    if(offer)client_ready[owner]=(req_ready===1'b1);
    data_valid=(rst_n===1'b1) && owned && !all_data && (client_data_valid[owner]===1'b1);
    data=client_data[owner];strobe=client_strobe[owner];last=client_last[owner];
    if(owned && !all_data)client_data_ready[owner]=(data_ready===1'b1);
    if(owned && all_data && !quarantine)begin
      client_ACK_valid[owner]=(ACK_valid===1'b1);client_ACK_error[owner]=ACK_error;
    end
    ACK_ready=(rst_n===1'b1) && owned && all_data && !quarantine && client_ACK_ready[owner]===1'b1;
    request_fire=req_valid && req_ready===1'b1;data_fire=data_valid===1'b1 && data_ready===1'b1;
    ACK_fire=ACK_valid===1'b1 && ACK_ready;
    unowned_response=(rst_n===1'b1) && ACK_valid!==1'b0 && (!owned || !all_data);
    bad=(rst_n===1'b1) && (simulation_unknown(^ACK_valid) || unowned_response ||
      (offer && (simulation_unknown(^req_ready) || client_valid[owner]!==1'b1 || client_address[owner]!==address || client_length[owner]!==length)) ||
      (owned && !all_data && (simulation_unknown(^client_data_valid[owner]) ||
        (client_data_valid[owner]===1'b1 && (simulation_unknown(^{data_ready,data,strobe,last}) || strobe!=8'hff || last!==(beat+1==length))))) ||
      (owned && all_data && simulation_unknown(^client_ACK_ready[owner])) || (ACK_fire && ACK_error!==1'b0));
    if(!offer && !owned)begin
      if(simulation_unknown(^client_valid))bad=1;
      if(selected>=0 && (simulation_unknown(^{client_address[selected],client_length[selected]}) || client_length[selected]==0 || client_length[selected]>16))bad=1;
    end
    fault=sticky || quarantine || bad;
    quiet=(rst_n===1'b1) && !offer && !owned && !quarantine && ACK_valid===1'b0;
  end
  always_ff @(posedge clk or negedge rst_n)begin
    if(!rst_n)begin offer<=0;owned<=0;all_data<=0;quarantine<=0;sticky<=0;owner<=0;address<=0;length<=0;beat<=0;end
    else begin
      if(bad)sticky<=1;
      if(simulation_unknown(^ACK_valid) || unowned_response || (offer && simulation_unknown(^req_ready)) ||
        (owned && !all_data && client_data_valid[owner]===1'b1 && simulation_unknown(^data_ready)))quarantine<=1;
      if(!offer && !owned && !sticky && !quarantine && !bad && fresh_permitted===1'b1 && selected>=0)begin
        offer<=1;owner<=OwnerBits'(selected);address<=client_address[selected];length<=client_length[selected];beat<=0;
      end
      if(request_fire)begin offer<=0;owned<=1;all_data<=0;beat<=0;end
      if(data_fire)begin if(last===1'b1 && beat+1==length)all_data<=1;else beat<=beat+1'b1;end
      if(ACK_fire)begin owned<=0;all_data<=0;end
    end
  end
endmodule
