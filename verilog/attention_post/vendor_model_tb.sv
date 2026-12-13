`timescale 1ns/1ps
`default_nettype none
module vendor_model_tb;
    logic clk = 0, d = 0, enable = 0, reset_n = 1;
    wire q, nq, lq, nlq, mux;
    DFCND1BWP12T40P140 flipflop (.D(d), .CP(clk), .CDN(reset_n), .Q(q), .QN(nq));
    LHCNDD1BWP12T40P140 latch (.D(d), .E(enable), .CDN(reset_n), .Q(lq), .QN(nlq));
    MUX2D1BWP12T40P140 selector (.I0(q), .I1(lq), .S(enable), .Z(mux));
    logic [8:0] address = 0;
    logic [127:0] data = 0, mask_n = 0;
    logic ce_n = 1, we_n = 1;
    wire [79:0] out8, out16;
    wire [63:0] out512;
    wire [127:0] out24, out32, out_dual;
    TS5N28HPCPSVTA8X80M2FW mem8 (.CLK(clk), .CEB(ce_n), .WEB(we_n), .A(address[2:0]),
                                   .D(data[79:0]), .BWEB(mask_n[79:0]), .Q(out8));
    TS5N28HPCPSVTA16X80M2FW mem16 (.CLK(clk), .CEB(ce_n), .WEB(we_n), .A(address[3:0]),
                                     .D(data[79:0]), .BWEB(mask_n[79:0]), .Q(out16));
    TS5N28HPCPSVTA24X128M2FW mem24 (.CLK(clk), .CEB(ce_n), .WEB(we_n), .A(address[4:0]),
                                      .D(data), .BWEB(mask_n), .Q(out24));
    TS5N28HPCPSVTA32X128M2FW mem32 (.CLK(clk), .CEB(ce_n), .WEB(we_n), .A(address[4:0]),
                                      .D(data), .BWEB(mask_n), .Q(out32));
    TS5N28HPCPSVTA512X64M4F mem512 (.CLK(clk), .CEB(ce_n), .WEB(we_n), .A(address),
                                     .D(data[63:0]), .Q(out512));
    TS6N28HPCPSVTA16X128M2F dual (.CLKW(clk), .WEB(ce_n || we_n), .AA(address[3:0]),
                                   .D(data), .CLKR(clk), .REB(ce_n || !we_n), .AB(address[3:0]), .Q(out_dual));

    localparam logic [127:0] DATA_A = 128'h16c5_b1e2_7d08_af64_39ba_c841_6e03_db95;
    localparam logic [127:0] DATA_B = ~DATA_A;
    localparam logic [127:0] KEEP = {16{8'ha6}};

    task automatic pulse;
        #5 clk = 1;
        #5 clk = 0;
        #2;
    endtask

    task automatic cell_outputs(input logic expected_q, expected_lq, expected_mux);
        if ({q,nq,lq,nlq,mux} !== {expected_q,~expected_q,expected_lq,~expected_lq,expected_mux})
            $fatal(1,"Foundry cell outputs q=%b/%b latch=%b/%b mux=%b",q,nq,lq,nlq,mux);
    endtask

    task automatic write_word(input logic [8:0] addr, input logic [127:0] value, keep_n);
        ce_n = 0; we_n = 0; address = addr; data = value; mask_n = keep_n;
        pulse();
    endtask

    task automatic read_check(input logic [8:0] addr, input logic [127:0] masked, unmasked);
        ce_n = 0; we_n = 1; address = addr; data = ~unmasked;
        pulse();
        if (out8 !== masked[79:0] || out16 !== masked[79:0] ||
            out24 !== masked || out32 !== masked || out512 !== unmasked[63:0] || out_dual !== unmasked)
            $fatal(1,"Foundry SRAM mismatch addr=%0d got=%h/%h/%h/%h/%h/%h",addr,
                   out8,out16,out24,out32,out512,out_dual);
    endtask

    initial begin
        #1 reset_n = 0;
        #2;
        cell_outputs(0,0,0);
        reset_n = 1; d = 1;
        #2;
        cell_outputs(0,0,0);
        enable = 1;
        #2;
        cell_outputs(0,1,1);
        pulse();
        cell_outputs(1,1,1);
        enable = 0;
        #1 d = 0;
        #2;
        cell_outputs(1,1,1);
        pulse();
        cell_outputs(0,1,0);
        reset_n = 0;
        #2;
        cell_outputs(0,0,0);
        write_word(2,DATA_A,'0);
        write_word(5,DATA_B,'0);
        read_check(2,DATA_A,DATA_A);
        read_check(5,DATA_B,DATA_B);
        write_word(2,DATA_B,KEEP);
        read_check(2,(DATA_A & KEEP) | (DATA_B & ~KEEP),DATA_B);
        read_check(5,DATA_B,DATA_B);
        $display("TRI_NATIVE_VERILATOR_MODELS_PASS");
        $finish;
    end
endmodule
`default_nettype wire
