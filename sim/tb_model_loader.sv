`timescale 1ns/1ps

// =============================================================================
// tb_model_loader — the frame parser, validator and bank swap
//
// The loader is a byte-level protocol block. This bench plays:
//   * the HOST        : drives rx_valid / rx_data, one byte per clock
//   * the TRANSMITTER : models uart_tx's side of the handshake (tx_busy) and
//                       records every character it actually accepts
//   * the CHECKSUM    : the real crc32 instance, wired like the chip
//   * the MEMORIES    : watches the three write buses and records what is
//                       written (it does not build the memories themselves)
//
// The frame is the smallest legal model: one 3x3 conv, 1 channel in and out,
// 1x1 output, 1 weight beat, 1 bias word.
//   2 magic + 24 header + 16 descriptor + 36 weight + 16 bias + 2 end
//   = 96 bytes, payload = 16 + 36 + 16 = 68 bytes (the CRC covers those 68)
//
// What this bench is trying to break:
//   * the assembled word's byte order (the last byte rides on rx_data)
//   * the idle-bank rule: writes must go to ~bank, never a constant
//   * a failed frame that still flips the bank (CRC and end-marker paths)
//   * a truncated unit that writes anyway
//   * the CRC init one clock before the first payload byte
//   * the reply handshake: no tx_send may land while tx_busy is high
//   * the busy guard: infer_busy seen at the second magic byte
//   * resync: garbage before the frame, and AA AA 55 in the preamble
//
// Sections
//   [1] reset state
//   [2] good frame: 3 writes to idle bank, reply OK, bank 0 -> 1
//   [3] second good frame: 3 writes to the OTHER bank, 1 -> 0
//   [4] bad magic         -> ERR1
//   [5] bad version       -> ERR2
//   [6] payload length    -> ERR3
//   [7] CRC mismatch      -> ERR4, writes happened, bank NOT flipped
//   [8] header range      -> ERR5
//   [9] descriptor shape  -> ERR5, no write
//   [10] totals mismatch  -> ERR6
//   [11] end marker bad, both bytes -> ERR7
//   [12] infer_busy at AA 55 -> ERR9
//   [13] resync: garbage, then AA AA 55
//   [14] truncated unit writes nothing
//   [15] protocol monitors
// =============================================================================

module tb_model_loader;

    localparam int FRAME_BYTES    = 96;
    localparam int DESC_OFF       = 26;   // frame byte 26 = descriptor byte 0
    localparam int WEIGHT_OFF     = 42;
    localparam int BIAS_OFF       = 78;
    localparam int TX_BUSY_CLOCKS = 4;

    logic clk = 1'b0;
    logic rst = 1'b1;

    always #5 clk = ~clk;

    // ---- DUT signals -----------------------------------------------------

    logic       rx_valid = 1'b0;
    logic [7:0] rx_data = 8'd0;

    logic       tx_send;
    logic [7:0] tx_data;
    logic       tx_busy;

    logic        crc_init;
    logic        crc_valid;
    logic [7:0]  crc_data;
    logic [31:0] crc_in;

    logic         w_en;
    logic [7:0]   w_addr;
    logic [287:0] w_data;

    logic         d_en;
    logic [4:0]   d_addr;
    logic [127:0] d_data;

    logic         b_en;
    logic [6:0]   b_addr;
    logic [127:0] b_data;

    logic       bank;
    logic       infer_busy = 1'b0;
    logic [3:0] err;
    logic [7:0] n_layers;
    logic [7:0] n_classes;

    // ---- the two things the bench wires up itself ------------------------

    model_loader dut (
        .clk        (clk),
        .rst        (rst),
        .rx_valid   (rx_valid),
        .rx_data    (rx_data),
        .tx_send    (tx_send),
        .tx_data    (tx_data),
        .tx_busy    (tx_busy),
        .crc_init   (crc_init),
        .crc_valid  (crc_valid),
        .crc_data   (crc_data),
        .crc_in     (crc_in),
        .w_en       (w_en),
        .w_addr     (w_addr),
        .w_data     (w_data),
        .d_en       (d_en),
        .d_addr     (d_addr),
        .d_data     (d_data),
        .b_en       (b_en),
        .b_addr     (b_addr),
        .b_data     (b_data),
        .bank       (bank),
        .infer_busy (infer_busy),
        .err        (err),
        .n_layers   (n_layers),
        .n_classes  (n_classes)
    );

    crc32 crc_block (
        .clk   (clk),
        .rst   (rst),
        .init  (crc_init),
        .valid (crc_valid),
        .data  (crc_data),
        .crc   (crc_in)
    );

    // ---- the frame -------------------------------------------------------

    logic [7:0] frame [0:127];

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

    task automatic build_good_frame();

        logic [31:0] c;

        for (int i = 0; i < 128; i++) frame[i] = 8'h00;

        frame[0] = 8'hAA;
        frame[1] = 8'h55;

        // header bytes 0..23
        frame[2 + 0]  = 8'h4E;   // 'N'
        frame[2 + 1]  = 8'h50;   // 'P'
        frame[2 + 2]  = 8'h55;   // 'U'
        frame[2 + 3]  = 8'h31;   // '1'
        frame[2 + 4]  = 8'h01;   // version
        frame[2 + 5]  = 8'h01;   // n_layers
        frame[2 + 6]  = 8'h01;   // n_classes
        frame[2 + 7]  = 8'h00;   // flags
        frame[2 + 8]  = 8'h03;
        frame[2 + 9]  = 8'h00;   // in_w = 3
        frame[2 + 10] = 8'h03;
        frame[2 + 11] = 8'h00;   // in_h = 3
        frame[2 + 12] = 8'h01;
        frame[2 + 13] = 8'h00;   // total weight beats = 1
        frame[2 + 14] = 8'h01;
        frame[2 + 15] = 8'h00;   // total bias words = 1
        frame[2 + 16] = 8'h44;   // payload = 68 = 16 + 36 + 16
        frame[2 + 17] = 8'h00;
        frame[2 + 18] = 8'h00;
        frame[2 + 19] = 8'h00;

        // descriptor (frame 26..41)
        frame[DESC_OFF + 0]  = 8'd0;   // kind 0 = conv
        frame[DESC_OFF + 1]  = 8'd1;   // in_ch
        frame[DESC_OFF + 2]  = 8'd1;   // out_ch
        frame[DESC_OFF + 3]  = 8'd3;   // w_in
        frame[DESC_OFF + 4]  = 8'd3;   // h_in
        frame[DESC_OFF + 5]  = 8'd1;   // w_out
        frame[DESC_OFF + 6]  = 8'd1;   // h_out
        frame[DESC_OFF + 7]  = 8'd0;   // shift
        frame[DESC_OFF + 8]  = 8'd1;
        frame[DESC_OFF + 9]  = 8'd0;   // beats = 1
        frame[DESC_OFF + 10] = 8'd1;
        frame[DESC_OFF + 11] = 8'd0;   // words = 1
        // bytes 12..15 are unused / reserved, left zero

        // weight beat (frame 42..77)
        for (int i = 0; i < 36; i++) frame[WEIGHT_OFF + i] = 8'h10 + 8'(i);

        // bias word (frame 78..93)
        for (int i = 0; i < 16; i++) frame[BIAS_OFF + i] = 8'h40 + 8'(i);

        frame[94] = 8'h5A;
        frame[95] = 8'hA5;

        // header CRC = CRC-32 over the payload (frame 26..93)
        c = 32'hFFFF_FFFF;
        for (int i = DESC_OFF; i < 94; i++) c = tb_crc32(c, frame[i]);
        c = c ^ 32'hFFFF_FFFF;
        frame[2 + 20] = c[7:0];
        frame[2 + 21] = c[15:8];
        frame[2 + 22] = c[23:16];
        frame[2 + 23] = c[31:24];

    endtask

    // ---- the fake transmitter --------------------------------------------

    logic [7:0] reply_q [$];
    int         tx_left = 0;

    // accepts a character when idle and tx_send is high, then holds busy
    always @(posedge clk, posedge rst) begin

        if (rst) begin
            tx_busy <= 1'b0;
            tx_left <= 0;
        end else if (!tx_busy) begin
            if (tx_send) begin
                reply_q.push_back(tx_data);
                tx_busy <= 1'b1;
                tx_left <= TX_BUSY_CLOCKS;
            end
        end else begin
            if (tx_left == 0) tx_busy <= 1'b0;
            else tx_left <= tx_left - 1;
        end

    end

    // ---- write-bus monitors ----------------------------------------------

    logic [4:0]   d_addrs [$];
    logic [127:0] d_datas [$];
    logic [7:0]   w_addrs [$];
    logic [287:0] w_datas [$];
    logic [6:0]   b_addrs [$];
    logic [127:0] b_datas [$];

    always @(posedge clk) begin
        if (d_en) begin
            d_addrs.push_back(d_addr);
            d_datas.push_back(d_data);
        end
        if (w_en) begin
            w_addrs.push_back(w_addr);
            w_datas.push_back(w_data);
        end
        if (b_en) begin
            b_addrs.push_back(b_addr);
            b_datas.push_back(b_data);
        end
    end

    // ---- protocol monitors -----------------------------------------------

    int n_crc_init  = 0;
    int n_crc_valid = 0;
    int n_send_busy = 0;

    always @(posedge clk) begin
        if (crc_init) n_crc_init++;
        if (crc_valid) n_crc_valid++;
        if (tx_send && tx_busy) n_send_busy++;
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

    task automatic send_frame(input int n);
        for (int i = 0; i < n; i++) begin
            rx_valid = 1'b1;
            rx_data  = frame[i];
            tick();
        end
        rx_valid = 1'b0;
    endtask

    task automatic clear_captures();
        d_addrs.delete();
        d_datas.delete();
        w_addrs.delete();
        w_datas.delete();
        b_addrs.delete();
        b_datas.delete();
        reply_q.delete();
    endtask

    task automatic check_int(input int got, input int want, input string what);
        checks++;
        if (got != want) begin
            fails++;
            $display("  FAIL [%s] got %0d, wanted %0d", what, got, want);
        end
    endtask

    task automatic check_bank(input logic want, input string what);
        checks++;
        if (bank !== want) begin
            fails++;
            $display("  FAIL [%s] bank = %0d, wanted %0d", what, bank, want);
        end
    endtask

    task automatic check_err(input logic [3:0] want, input string what);
        checks++;
        if (err !== want) begin
            fails++;
            $display("  FAIL [%s] err = %0d, wanted %0d", what, err, want);
        end
    endtask

    task automatic check_writes
        (
        input int want_d,
        input int want_w,
        input int want_b,
        input string what
        );

        checks++;
        if (d_addrs.size() != want_d || w_addrs.size() != want_w ||
            b_addrs.size() != want_b) begin
            fails++;
            $display("  FAIL [%s] writes d=%0d w=%0d b=%0d, wanted %0d/%0d/%0d",
                     what, d_addrs.size(), w_addrs.size(), b_addrs.size(),
                     want_d, want_w, want_b);
        end
    endtask

    task automatic expect_reply(input string msg, input string what);

        int t = 0;

        while (reply_q.size() < msg.len() && t < 200) begin
            tick();
            t++;
        end
        repeat (12) tick();

        checks++;
        if (reply_q.size() != msg.len()) begin
            fails++;
            $display("  FAIL [%s] %0d reply chars, wanted %0d",
                     what, reply_q.size(), msg.len());
        end else begin
            for (int i = 0; i < msg.len(); i++) begin
                logic [7:0] got;
                logic [7:0] want;
                got  = reply_q.pop_front();
                want = 8'(msg.getc(i));
                checks++;
                if (got !== want) begin
                    fails++;
                    $display("  FAIL [%s] reply[%0d] = %02x, wanted %02x",
                             what, i, got, want);
                end
            end
        end
        reply_q.delete();

    endtask

    task automatic check_crc_reference();

        logic [31:0] c;

        // "123456789" -> 0xCBF43926 (the universal CRC-32 known-answer value)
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

        int ci0;
        int cv0;

        $dumpfile("sim/tb_model_loader.vcd");
        $dumpvars(0, tb_model_loader);

        $display("=== tb_model_loader ===");

        check_crc_reference();

        wait_clk(4);
        rst = 1'b0;
        wait_clk(2);

        // ------------------------------------------------------------------
        $display("[1] reset state");
        check_bank(1'b0, "reset bank");
        check_err(4'd0, "reset err");
        check_int(n_layers, 0, "reset n_layers");
        check_int(n_classes, 0, "reset n_classes");
        check_writes(0, 0, 0, "reset: no writes");
        checks++;
        if (reply_q.size() != 0) begin
            fails++;
            $display("  FAIL reset: %0d reply chars", reply_q.size());
        end

        // ------------------------------------------------------------------
        $display("[2] good frame: 3 writes to idle bank, reply OK, bank 0 -> 1");
        build_good_frame();
        clear_captures();
        ci0 = n_crc_init;
        cv0 = n_crc_valid;
        send_frame(FRAME_BYTES);
        expect_reply("OK\n", "good frame");
        check_bank(1'b1, "bank after good frame");
        check_err(4'd0, "err after good frame");
        check_int(n_layers, 1, "good frame n_layers");
        check_int(n_classes, 1, "good frame n_classes");
        check_writes(1, 1, 1, "good frame writes");
        check_int(n_crc_init - ci0, 1, "crc_init pulses (good frame)");
        check_int(n_crc_valid - cv0, 68, "crc_valid pulses (good frame)");

        if (d_addrs.size() == 1) begin
            checks++;
            if (d_addrs[0] !== 5'b10000) begin
                fails++;
                $display("  FAIL d_addr = %05b, wanted 10000 (idle bank 1)",
                         d_addrs[0]);
            end
        end

        if (w_addrs.size() == 1) begin
            checks++;
            if (w_addrs[0] !== 8'b1000_0000) begin
                fails++;
                $display("  FAIL w_addr = %08b, wanted 1000_0000", w_addrs[0]);
            end
        end

        if (b_addrs.size() == 1) begin
            checks++;
            if (b_addrs[0] !== 7'b100_0000) begin
                fails++;
                $display("  FAIL b_addr = %07b, wanted 100_0000", b_addrs[0]);
            end
        end

        if (d_datas.size() == 1) begin
            for (int i = 0; i < 16; i++) begin
                checks++;
                if (d_datas[0][8*i +: 8] !== frame[DESC_OFF + i]) begin
                    fails++;
                    $display("  FAIL d_data byte %0d = %02x, wanted %02x",
                             i, d_datas[0][8*i +: 8], frame[DESC_OFF + i]);
                end
            end
        end

        if (w_datas.size() == 1) begin
            for (int i = 0; i < 36; i++) begin
                checks++;
                if (w_datas[0][8*i +: 8] !== frame[WEIGHT_OFF + i]) begin
                    fails++;
                    $display("  FAIL w_data byte %0d = %02x, wanted %02x",
                             i, w_datas[0][8*i +: 8], frame[WEIGHT_OFF + i]);
                end
            end
        end

        if (b_datas.size() == 1) begin
            for (int i = 0; i < 16; i++) begin
                checks++;
                if (b_datas[0][8*i +: 8] !== frame[BIAS_OFF + i]) begin
                    fails++;
                    $display("  FAIL b_data byte %0d = %02x, wanted %02x",
                             i, b_datas[0][8*i +: 8], frame[BIAS_OFF + i]);
                end
            end
        end

        // ------------------------------------------------------------------
        $display("[3] second good frame: writes go to bank 0, bank 1 -> 0");
        build_good_frame();
        clear_captures();
        send_frame(FRAME_BYTES);
        expect_reply("OK\n", "second good frame");
        check_bank(1'b0, "bank after second good frame");
        check_writes(1, 1, 1, "second good frame writes");

        if (d_addrs.size() == 1 && w_addrs.size() == 1 && b_addrs.size() == 1) begin
            checks++;
            if (d_addrs[0] !== 5'b00000 || w_addrs[0] !== 8'h00 ||
                b_addrs[0] !== 7'h00) begin
                fails++;
                $display("  FAIL second-frame addrs d=%05b w=%08b b=%07b, wanted 0/0/0",
                         d_addrs[0], w_addrs[0], b_addrs[0]);
            end
        end

        // ------------------------------------------------------------------
        $display("[4] bad magic -> ERR1, nothing written");
        build_good_frame();
        frame[2] = 8'h4F;
        frame[2 + 6] = 8'd2;   // a rejected header must not latch n_classes = 2
        clear_captures();
        ci0 = n_crc_init;
        send_frame(26);
        expect_reply("ERR1\n", "bad magic");
        check_err(4'd1, "err bad magic");
        check_bank(1'b0, "bank unchanged (bad magic)");
        check_writes(0, 0, 0, "bad magic writes");
        check_int(n_crc_init - ci0, 0, "crc_init must not fire on bad header");
        check_int(n_layers, 1, "bad header keeps previous n_layers");
        check_int(n_classes, 1, "bad header keeps previous n_classes");

        // ------------------------------------------------------------------
        $display("[5] bad version -> ERR2");
        build_good_frame();
        frame[2 + 4] = 8'h02;
        clear_captures();
        send_frame(26);
        expect_reply("ERR2\n", "bad version");
        check_err(4'd2, "err bad version");
        check_writes(0, 0, 0, "bad version writes");

        // ------------------------------------------------------------------
        $display("[6] payload length mismatch -> ERR3");
        build_good_frame();
        frame[2 + 16] = 8'h43;
        clear_captures();
        send_frame(26);
        expect_reply("ERR3\n", "payload mismatch");
        check_err(4'd3, "err payload mismatch");

        // ------------------------------------------------------------------
        $display("[7] CRC mismatch -> ERR4, writes happened, bank did not flip");
        build_good_frame();
        frame[2 + 20] = frame[2 + 20] ^ 8'h01;
        clear_captures();
        send_frame(FRAME_BYTES);
        expect_reply("ERR4\n", "crc mismatch");
        check_err(4'd4, "err crc");
        check_bank(1'b0, "bank unchanged (crc)");
        check_writes(1, 1, 1, "crc-failed frame still wrote its data");

        // ------------------------------------------------------------------
        $display("[8] header out of range (in_w = 51) -> ERR5");
        build_good_frame();
        frame[2 + 8] = 8'd51;
        clear_captures();
        send_frame(26);
        expect_reply("ERR5\n", "in_w range");
        check_err(4'd5, "err range");
        check_writes(0, 0, 0, "range writes");

        // ------------------------------------------------------------------
        $display("[9] descriptor shape (w_out = 2 for a 3x3 conv) -> ERR5, no write");
        build_good_frame();
        frame[DESC_OFF + 5] = 8'd2;
        clear_captures();
        send_frame(42);
        expect_reply("ERR5\n", "desc shape");
        check_err(4'd5, "err desc shape");
        check_writes(0, 0, 0, "desc shape writes");

        // ------------------------------------------------------------------
        $display("[10] descriptor totals disagree with the header -> ERR6");
        build_good_frame();
        frame[2 + 12] = 8'd2;      // header claims 2 beats
        frame[2 + 16] = 8'd104;    // and payload = 16 + 72 + 16
        clear_captures();
        send_frame(42);
        expect_reply("ERR6\n", "totals");
        check_err(4'd6, "err totals");
        check_writes(1, 0, 0, "totals: descriptor written, nothing else");

        // ------------------------------------------------------------------
        $display("[11] end marker wrong -> ERR7");
        build_good_frame();
        frame[94] = 8'h5B;
        clear_captures();
        send_frame(FRAME_BYTES);
        expect_reply("ERR7\n", "end byte 0");
        check_err(4'd7, "err end byte 0");
        check_bank(1'b0, "bank unchanged (end byte 0)");

        build_good_frame();
        frame[95] = 8'hA4;
        clear_captures();
        send_frame(FRAME_BYTES);
        expect_reply("ERR7\n", "end byte 1");
        check_err(4'd7, "err end byte 1");
        check_bank(1'b0, "bank unchanged (end byte 1)");

        // ------------------------------------------------------------------
        $display("[12] infer_busy at the second magic byte -> ERR9");
        build_good_frame();
        clear_captures();
        infer_busy = 1'b1;
        send_raw(8'hAA);
        send_raw(8'h55);
        infer_busy = 1'b0;
        expect_reply("ERR9\n", "busy");
        check_err(4'd9, "err busy");
        check_writes(0, 0, 0, "busy writes");
        check_bank(1'b0, "bank unchanged (busy)");

        // ------------------------------------------------------------------
        $display("[13] resync: garbage bytes, then a frame");
        clear_captures();
        send_raw(8'h00);
        send_raw(8'h11);
        send_raw(8'h22);
        build_good_frame();
        send_frame(FRAME_BYTES);
        expect_reply("OK\n", "frame after garbage");
        check_bank(1'b1, "bank after garbage resync");

        $display("[13b] resync: doubled AA preamble (AA AA 55)");
        build_good_frame();
        clear_captures();
        send_raw(8'hAA);
        send_frame(FRAME_BYTES);
        expect_reply("OK\n", "frame after AA AA");
        check_bank(1'b0, "bank after doubled-AA frame");

        // ------------------------------------------------------------------
        $display("[14] truncated unit: 15 of 16 descriptor bytes writes nothing");
        build_good_frame();
        clear_captures();
        send_frame(41);
        wait_clk(8);
        check_writes(0, 0, 0, "truncated descriptor writes");

        rst = 1'b1;
        wait_clk(2);
        rst = 1'b0;
        wait_clk(2);
        check_bank(1'b0, "bank after reset");

        // ------------------------------------------------------------------
        $display("[15] protocol monitors");
        check_int(n_send_busy, 0, "tx_send must never land while tx_busy is high");

        // ------------------------------------------------------------------
        $display("");
        $display("checks: %0d   failures: %0d", checks, fails);

        if (checks < 100) $fatal(1, "only %0d checks ran", checks);
        if (fails != 0)   $fatal(1, "%0d failures", fails);

        $display("RESULT: ALL PASS");
        $finish;
    end

endmodule
