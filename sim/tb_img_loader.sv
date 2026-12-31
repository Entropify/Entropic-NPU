`timescale 1ns/1ps

// =============================================================================
// tb_img_loader — the IMG1 frame parser and map writer
//
// The bench plays the HOST: it drives rx_valid / rx_data, one byte per clock,
// with a frame built the way MODEL-FORMAT §10 defines it:
//
//   "IMG1" | w:u16 | h:u16 | pixels (w*h bytes) | crc32:u32
//
// It watches the featmap write bus (w_en / w_addr / w_data) and the outputs:
// img_done (a one-clock pulse) and busy.
//
// What this bench is trying to break:
//   * little-endian order of w, h and the 32-bit CRC
//   * the CRC covering the pixel bytes only
//   * the write address = arrival order, bank bit 0
//   * dims of 0 and 65 refused with err 1 (and no write)
//   * a bad CRC must NOT pulse img_done (err 2)
//   * infer_busy at the last magic byte -> err 3
//   * resync: garbage, and a doubled 'I' (IIMG1)
//   * a truncated frame does not pulse img_done and leaves busy high
//
// Sections
//   [1] reset state
//   [2] good 4x3 frame: 12 writes, addresses 0..11, zero-extended data
//   [3] good 64x64 frame: 4,096 writes, addresses 0..4,095
//   [4] CRC mismatch -> err 2, no img_done, writes happened
//   [5] w = 0  -> err 1, no writes
//   [6] w = 65 -> err 1, no writes
//   [6b] w = 64 (the ceiling) accepted
//   [7] infer_busy at the last magic byte -> err 3
//   [8] resync: garbage before the frame; doubled 'I' (IIMG1)
//   [9] truncated frame: no img_done, busy stays high until reset
// =============================================================================

module tb_img_loader;

    localparam int FRAME_MAX = 4200;

    logic clk = 1'b0;
    logic rst = 1'b1;

    always #5 clk = ~clk;

    logic rx_valid = 1'b0;
    logic [7:0] rx_data = 8'd0;

    logic w_en;
    logic [13:0] w_addr;
    logic [31:0] w_data;

    logic img_done;
    logic busy;
    logic infer_busy = 1'b0;
    logic [3:0] err;

    img_loader dut (
        .clk        (clk),
        .rst        (rst),
        .rx_valid   (rx_valid),
        .rx_data    (rx_data),
        .w_en       (w_en),
        .w_addr     (w_addr),
        .w_data     (w_data),
        .img_done   (img_done),
        .busy       (busy),
        .infer_busy (infer_busy),
        .err        (err)
    );

    // ---- the frame -------------------------------------------------------

    logic [7:0] frame [0:FRAME_MAX-1];
    int frame_len = 0;

    function automatic logic [31:0] tb_crc32
        (
        input logic [31:0] c,
        input logic [7:0]  b
        );

        logic [31:0] t;
        t = c ^ 32'(b);
        for (int i = 0; i < 8; i++) begin
            t = (t >> 1) ^ (t[0] ? 32'hEDB8_8320 : 32'h0);
        end
        return t;

    endfunction

    task automatic build_frame(input int w, input int h);

        int n;
        logic [31:0] c;

        n = w * h;

        frame[0] = 8'h49;   // 'I'
        frame[1] = 8'h4D;   // 'M'
        frame[2] = 8'h47;   // 'G'
        frame[3] = 8'h31;   // '1'

        frame[4] = 8'(w & 255);
        frame[5] = 8'((w >> 8) & 255);
        frame[6] = 8'(h & 255);
        frame[7] = 8'((h >> 8) & 255);

        for (int i = 0; i < n; i++) frame[8 + i] = 8'((i * 13 + 7) & 255);

        c = 32'hFFFF_FFFF;
        for (int i = 0; i < n; i++) c = tb_crc32(c, frame[8 + i]);
        c = c ^ 32'hFFFF_FFFF;

        frame[8 + n + 0] = c[7:0];
        frame[8 + n + 1] = c[15:8];
        frame[8 + n + 2] = c[23:16];
        frame[8 + n + 3] = c[31:24];

        frame_len = 8 + n + 4;

    endtask

    // ---- monitors ---------------------------------------------------------

    logic [13:0] addrs [$];
    logic [31:0] wdatas [$];
    int n_writes = 0;
    int n_done = 0;

    always @(posedge clk) begin

        if (w_en) begin
            addrs.push_back(w_addr);
            wdatas.push_back(w_data);
            n_writes++;
        end

        if (img_done) n_done++;

    end

    // ---- checking ---------------------------------------------------------

    int checks = 0;
    int fails  = 0;

    task automatic tick();
        @(posedge clk);
        #1;
    endtask

    task automatic wait_clk(input int n);
        repeat (n) tick();
    endtask

    task automatic send_raw(input logic [7:0] b);
        rx_valid = 1'b1;
        rx_data  = b;
        tick();
    endtask

    task automatic send_frame(input int from, input int to);
        for (int i = from; i < to; i++) send_raw(frame[i]);
        rx_valid = 1'b0;
    endtask

    task automatic clear_captures();
        addrs.delete();
        wdatas.delete();
        n_writes = 0;
        n_done = 0;
    endtask

    task automatic check_int(input int got, input int want, input string what);
        checks++;
        if (got != want) begin
            fails++;
            $display("  FAIL [%s] got %0d, wanted %0d", what, got, want);
        end
    endtask

    task automatic check_err(input logic [3:0] want, input string what);
        checks++;
        if (err !== want) begin
            fails++;
            $display("  FAIL [%s] err = %0d, wanted %0d", what, err, want);
        end
    endtask

    task automatic check_busy(input logic want, input string what);
        checks++;
        if (busy !== want) begin
            fails++;
            $display("  FAIL [%s] busy = %0d, wanted %0d", what, busy, want);
        end
    endtask

    task automatic check_crc_reference();

        logic [31:0] c;

        c = 32'hFFFF_FFFF;
        for (int i = 0; i < 9; i++) c = tb_crc32(c, 8'h31 + 8'(i));
        c = c ^ 32'hFFFF_FFFF;

        checks++;
        if (c !== 32'hCBF4_3926) begin
            fails++;
            $display("  FAIL crc reference = %08x, wanted cbf43926", c);
        end

    endtask

    // -----------------------------------------------------------------------

    initial begin

        $dumpfile("sim/tb_img_loader.vcd");
        $dumpvars(0, tb_img_loader);

        $display("=== tb_img_loader ===");

        check_crc_reference();

        wait_clk(4);
        rst = 1'b0;
        wait_clk(2);

        // ------------------------------------------------------------------
        $display("[1] reset state");
        check_err(4'd0, "reset err");
        check_int(n_writes, 0, "reset: no writes");
        check_int(n_done, 0, "reset: no img_done");
        check_busy(1'b0, "reset busy");

        // ------------------------------------------------------------------
        $display("[2] good 4x3 frame: 12 writes, addr 0..11");
        build_frame(4, 3);
        clear_captures();
        send_raw(frame[0]);              // 'I' -> busy rises after this clock
        check_busy(1'b1, "busy high during magic");
        send_frame(1, frame_len);
        wait_clk(3);
        check_int(n_writes, 12, "4x3 writes");
        check_int(n_done, 1, "4x3 img_done pulse");
        check_err(4'd0, "4x3 err");
        check_busy(1'b0, "4x3 busy after frame");

        if (addrs.size() == 12) begin
            for (int i = 0; i < 12; i++) begin
                checks++;
                if (addrs[i] !== 14'(i)) begin
                    fails++;
                    $display("  FAIL addr[%0d] = %0d, wanted %0d", i, addrs[i], i);
                end
                checks++;
                if (wdatas[i] !== {24'd0, frame[8 + i]}) begin
                    fails++;
                    $display("  FAIL wdata[%0d] = %08x, wanted %08x",
                             i, wdatas[i], {24'd0, frame[8 + i]});
                end
            end
        end

        // ------------------------------------------------------------------
        $display("[3] good 64x64 frame: 4096 writes, addr 0..4095");
        build_frame(64, 64);
        clear_captures();
        send_frame(0, frame_len);
        wait_clk(3);
        check_int(n_writes, 4096, "64x64 writes");
        check_int(n_done, 1, "64x64 img_done pulse");
        check_err(4'd0, "64x64 err");

        if (addrs.size() == 4096) begin
            for (int i = 0; i < 4096; i++) begin
                checks++;
                if (addrs[i] !== 14'(i)) begin
                    fails++;
                    $display("  FAIL addr[%0d] = %0d, wanted %0d", i, addrs[i], i);
                end
            end
            for (int i = 0; i < 4096; i++) begin
                checks++;
                if (wdatas[i] !== {24'd0, frame[8 + i]}) begin
                    fails++;
                    $display("  FAIL wdata[%0d] = %08x, wanted %08x",
                             i, wdatas[i], {24'd0, frame[8 + i]});
                end
            end
        end

        // ------------------------------------------------------------------
        $display("[4] CRC mismatch -> err 2, no img_done, writes happened");
        build_frame(4, 3);
        frame[frame_len - 1] = frame[frame_len - 1] ^ 8'h01;
        clear_captures();
        send_frame(0, frame_len);
        wait_clk(3);
        check_err(4'd2, "bad CRC err");
        check_int(n_done, 0, "bad CRC: no img_done");
        check_int(n_writes, 12, "bad CRC: writes still happened");
        check_busy(1'b0, "bad CRC busy after");

        // ------------------------------------------------------------------
        $display("[5] w = 0 -> err 1, no writes");
        clear_captures();
        send_raw(8'h49);
        send_raw(8'h4D);
        send_raw(8'h47);
        send_raw(8'h31);
        send_raw(8'h00);
        send_raw(8'h00);                 // w = 0
        send_raw(8'h03);
        send_raw(8'h00);                 // h = 3
        rx_valid = 1'b0;
        wait_clk(2);
        check_err(4'd1, "w=0 err");
        check_int(n_writes, 0, "w=0 no writes");
        check_int(n_done, 0, "w=0 no img_done");

        // ------------------------------------------------------------------
        $display("[6] w = 65 -> err 1, no writes");
        clear_captures();
        send_raw(8'h49);
        send_raw(8'h4D);
        send_raw(8'h47);
        send_raw(8'h31);
        send_raw(8'h41);
        send_raw(8'h00);                 // w = 65
        send_raw(8'h03);
        send_raw(8'h00);                 // h = 3
        rx_valid = 1'b0;
        wait_clk(2);
        check_err(4'd1, "w=65 err");
        check_int(n_writes, 0, "w=65 no writes");
        check_int(n_done, 0, "w=65 no img_done");

        // ------------------------------------------------------------------
        $display("[6b] w = 64 (the ceiling) is accepted: 64x3 -> 192 writes");
        build_frame(64, 3);
        clear_captures();
        send_frame(0, frame_len);
        wait_clk(3);
        check_int(n_writes, 192, "64x3 writes");
        check_int(n_done, 1, "64x3 img_done pulse");
        check_err(4'd0, "64x3 err");

        // ------------------------------------------------------------------
        $display("[7] infer_busy at the last magic byte -> err 3");
        clear_captures();
        infer_busy = 1'b1;
        send_raw(8'h49);
        send_raw(8'h4D);
        send_raw(8'h47);
        send_raw(8'h31);
        infer_busy = 1'b0;
        rx_valid = 1'b0;
        wait_clk(2);
        check_err(4'd3, "busy err");
        check_int(n_writes, 0, "busy no writes");
        check_int(n_done, 0, "busy no img_done");

        // ------------------------------------------------------------------
        $display("[8] resync: garbage before a frame");
        clear_captures();
        send_raw(8'h00);
        send_raw(8'h11);
        send_raw(8'h22);
        build_frame(4, 3);
        send_frame(0, frame_len);
        wait_clk(3);
        check_int(n_done, 1, "garbage: img_done");
        check_int(n_writes, 12, "garbage: writes");
        check_err(4'd0, "garbage: err cleared by frame");

        $display("[8b] resync: doubled 'I' (IIMG1)");
        clear_captures();
        build_frame(4, 3);
        send_raw(8'h49);
        send_frame(0, frame_len);
        wait_clk(3);
        check_int(n_done, 1, "IIMG1: img_done");
        check_int(n_writes, 12, "IIMG1: writes");

        // ------------------------------------------------------------------
        $display("[9] truncated frame: no img_done, busy stays high");
        clear_captures();
        build_frame(4, 3);
        send_frame(0, 13);               // magic + header + 5 of 12 pixels
        wait_clk(10);
        check_int(n_done, 0, "truncated: no img_done");
        check_busy(1'b1, "truncated: busy stuck high");

        rst = 1'b1;
        wait_clk(2);
        rst = 1'b0;
        wait_clk(2);
        check_busy(1'b0, "reset after truncation: busy low");
        check_err(4'd0, "reset after truncation: err 0");

        // ------------------------------------------------------------------
        $display("");
        $display("checks: %0d   failures: %0d", checks, fails);

        if (checks < 8250) $fatal(1, "only %0d checks ran", checks);
        if (fails != 0)    $fatal(1, "%0d failures", fails);

        $display("RESULT: ALL PASS");
        $finish;
    end

endmodule
