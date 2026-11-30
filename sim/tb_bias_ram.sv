`timescale 1ns/1ps

// =============================================================================
// tb_bias_ram — 2 banks x 64 words x 128 bits
//
//   [1] bank 0: write 64 words, read them all back
//   [2] bank 1: write 64 words, read back; then re-read bank 0 untouched
//   [3] registered read: address at T, data at T+1
//   [4] the two banks do not alias
// =============================================================================

module tb_bias_ram;

    logic clk = 0;
    logic w_en = 0;
    logic [6:0] w_addr = 0;
    logic [127:0] w_data = 0;
    logic [6:0] r_addr = 0;
    logic [127:0] r_data;

    always #5 clk = ~clk;

    bias_ram dut (

        .clk(clk),
        .w_en(w_en),
        .w_addr(w_addr),
        .w_data(w_data),
        .r_addr(r_addr),
        .r_data(r_data)

    );

    int checks = 0;
    int fails = 0;

    function automatic logic [127:0] pat(input logic bank, input int i);

        logic [127:0] w;

        w = '0;

        for (int k = 0; k < 16; k++) begin

            w[8*k +: 8] = 8'(i*16 + k + (bank ? 128 : 32));

        end

        pat = w;

    endfunction

    task automatic tick();

        @(posedge clk);
        #1;

    endtask

    task automatic chk(input string what, input logic [127:0] got, input logic [127:0] exp);

        checks++;

        if (got !== exp) begin

            fails++;
            $display("  FAIL [%s] got %032x want %032x", what, got, exp);

        end

    endtask

    task automatic wr(input logic bank, input logic [5:0] i);

        w_en = 1'b1;
        w_addr = {bank, i};
        w_data = pat(bank, 32'(i));
        tick();
        w_en = 1'b0;

    endtask

    task automatic rd(input logic bank, input logic [5:0] i, output logic [127:0] d);

        r_addr = {bank, i};
        tick();
        d = r_data;

    endtask

    logic [127:0] d;

    initial begin

        $dumpfile("sim/tb_bias_ram.vcd");
        $dumpvars(0, tb_bias_ram);

        $display("=== tb_bias_ram ===");

        $display("[1] bank 0");
        for (int i = 0; i < 64; i++) wr(1'b0, 6'(i));

        for (int i = 0; i < 64; i++) begin

            rd(1'b0, 6'(i), d);
            chk($sformatf("bank0 word %0d", i), d, pat(1'b0, i));

        end

        $display("[2] bank 1, then bank 0 again");
        for (int i = 0; i < 64; i++) wr(1'b1, 6'(i));

        for (int i = 0; i < 64; i++) begin

            rd(1'b1, 6'(i), d);
            chk($sformatf("bank1 word %0d", i), d, pat(1'b1, i));

        end

        for (int i = 0; i < 64; i++) begin

            rd(1'b0, 6'(i), d);
            chk($sformatf("bank0 survived bank1 %0d", i), d, pat(1'b0, i));

        end

        $display("[3] registered read");
        rd(1'b0, 6'd0, d);
        r_addr = 7'b0_000101;

        checks++;

        if (r_data !== d) begin

            fails++;
            $display("  FAIL latency: changed in the same clock");

        end

        tick();

        checks++;

        if (r_data !== pat(1'b0, 32'd5)) begin

            fails++;
            $display("  FAIL latency: wrong data one clock later");

        end

        $display("[4] banks do not alias");
        begin

            logic [127:0] d0;
            logic [127:0] d1;

            rd(1'b0, 6'd7, d0);
            rd(1'b1, 6'd7, d1);

            checks++;

            if (d0 === d1) begin

                fails++;
                $display("  FAIL bank 0 and bank 1 word 7 are identical");

            end

        end

        $display("");
        $display("checks: %0d   failures: %0d", checks, fails);

        if (fails != 0) $fatal(1, "%0d failures", fails);

        $display("RESULT: ALL PASS");
        $finish;

    end

endmodule
