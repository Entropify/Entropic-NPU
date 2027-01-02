`default_nettype none
`timescale 1ns/1ps


//top level descriptor sequencer
// Reads the layer list the model_loader wrote (desc_ram[bank][layer]) and
// runs every layer in order, then argmax. States are per KIND (0 conv,
// 1 pool, 2 fc, 3 gap), never per layer.
//
// Per descriptor: kind, in_ch, out_ch, w_in, h_in, w_out, h_out, shift,
// beats, words (reserved ignored). There is no weight/bias base in the
// descriptor — weights and biases sit in layer order, so weight_base /
// bias_base are running sums of the earlier layers' beats / words.
//
// Feature-map banks ping-pong: read src_bank, write ~src_bank, flip at
// layer end. src_bank resets to 0 on start: img_loader wrote the input map
// into bank 0.
//
// CONTRACT
//   * start is a 1-clock pulse; infer_busy is high from start to done
//     (model_loader refuses a model frame with ERR 9 while it is high).
//   * bank / n_layers / n_classes come from model_loader and are stable
//     while infer_busy is high (a load cannot start while busy).
//   * done is a 1-clock pulse with class_index / max_val valid.
//   * err is argmax's sticky error flag: valid_out never fires while it is
//     high, so the FSM must watch err or it hangs.
//   * feat_w_en / feat_w_addr / feat_w_data go to the top-level write mux
//     (img_loader drives the same featmap write port while it is busy; the
//     two never overlap because an image frame is refused while busy).
//   * desc / weight / bias / featmap reads are registered: an address
//     presented this clock is valid on the data port one clock later.
//
// STAGE 2d: descriptor-walk FSM + run_pool + run_gap + run_fc. RUN_CONV is
// still a one-clock stub.


module npu_top (

    input wire logic clk,
    input wire logic rst,

    // from model_loader (the live model)
    input wire logic bank,
    input wire logic [7:0] n_layers,
    input wire logic [7:0] n_classes,

    // control and status
    input wire logic start,
    output logic infer_busy,
    output logic done,
    output logic [4:0] class_index,
    output logic [31:0] max_val,
    output logic err,

    // desc_ram read
    output logic [4:0] desc_addr,
    input wire logic [127:0] desc_data,

    // weight_bram read
    output logic [7:0] weight_addr,
    input wire logic [287:0] weight_data,

    // bias_ram read
    output logic [6:0] bias_addr,
    input wire logic [127:0] bias_data,

    // featmap_bram read
    output logic [13:0] feat_raddr,
    input wire logic [31:0] feat_rdata,

    // featmap_bram write (goes to the top-level write mux)
    output logic feat_w_en,
    output logic [13:0] feat_w_addr,
    output logic [31:0] feat_w_data

);


    typedef enum logic [3:0] {
        IDLE,
        DESC,
        DECODE,
        RUN_CONV,
        RUN_POOL,
        RUN_FC,
        RUN_GAP,
        NEXT,
        DONE
    } state_t;


    state_t state;

    logic [3:0] layer_idx;
    logic [7:0] weight_base;
    logic [6:0] bias_base;
    logic src_bank;

    // the descriptor fields stage 2a needs: kind, beats, words
    // (descriptor byte 0 = kind, bytes 8-9 = beats, bytes 10-11 = words)

    wire [7:0] desc_kind = desc_data[7:0];
    wire [7:0] desc_beats = desc_data[71:64];   // low byte: total beats <= 128
    wire [6:0] desc_words = desc_data[86:80];   // low 7 bits: total bias words <= 64

    // stage 2b: the pool job reads the map with these descriptor fields
    wire [7:0] desc_in_ch = desc_data[15:8];
    wire [7:0] desc_w_in = desc_data[31:24];
    wire [7:0] desc_h_in = desc_data[39:32];
    wire [7:0] desc_w_out = desc_data[47:40];

    // desc_ram has a registered read, so the address presented during DESC
    // is on desc_data during DECODE

    assign desc_addr = {bank, layer_idx};

    wire [7:0] layer_next = {4'd0, layer_idx} + 8'd1;
    wire last_layer = (layer_next == n_layers);

    assign infer_busy = (state != IDLE);


    // ------------------------------------------------------------------
    // BLOCK (pool) — the arithmetic block.
    // A block only has pins: it eats the beat on valid_in (x, y, g and 4
    // data bytes) and spits a result out on valid_out (g_out and 4 bytes),
    // one clock after its input. It has no address pins and no memory
    // ports: it cannot fetch its own words and cannot store its results.
    // The FEEDER below feeds it; the CATCHER below stores what it spits.
    // One instance is shared by every pool layer.
    // ------------------------------------------------------------------

    logic p_valid;
    logic p_first;
    logic p_last;
    logic [1:0] p_g;
    logic [5:0] p_x;
    logic [5:0] p_y;

    // each stream block only listens to the beat stream while its own job
    // owns the state (keeps the other block quiet)
    wire pool_in_valid = p_valid && (state == RUN_POOL);
    wire gap_in_valid = p_valid && (state == RUN_GAP);

    logic p_out_valid;
    logic [1:0] p_g_out;
    logic [7:0] p_out0;
    logic [7:0] p_out1;
    logic [7:0] p_out2;
    logic [7:0] p_out3;

    pool #(.W(62)) u_pool (
        .clk(clk),
        .rst(rst),
        .valid_in(pool_in_valid),
        .g(p_g),
        .x(p_x),
        .y(p_y),
        .in0(feat_rdata[7:0]),
        .in1(feat_rdata[15:8]),
        .in2(feat_rdata[23:16]),
        .in3(feat_rdata[31:24]),
        .valid_out(p_out_valid),
        .g_out(p_g_out),
        .out0(p_out0),
        .out1(p_out1),
        .out2(p_out2),
        .out3(p_out3)
    );

    // ------------------------------------------------------------------
    // BLOCK (gap) — same deal as pool: a pin-only arithmetic block.
    // Eats beats on valid_in until its first/last pins mark the map, then
    // emits 4 beats (g_out 0..3) on its own. No address pins, no write
    // port. One instance is shared by every gap layer.
    // ------------------------------------------------------------------

    logic ga_valid_out;
    logic [1:0] ga_g_out;
    logic [7:0] ga_out0;
    logic [7:0] ga_out1;
    logic [7:0] ga_out2;
    logic [7:0] ga_out3;

    gap u_gap (
        .clk(clk),
        .rst(rst),
        .valid_in(gap_in_valid),
        .g(p_g),
        .first(p_first),
        .last(p_last),
        .in0(feat_rdata[7:0]),
        .in1(feat_rdata[15:8]),
        .in2(feat_rdata[23:16]),
        .in3(feat_rdata[31:24]),
        .valid_out(ga_valid_out),
        .g_out(ga_g_out),
        .out0(ga_out0),
        .out1(ga_out1),
        .out2(ga_out2),
        .out3(ga_out3)
    );

    // ------------------------------------------------------------------
    // BLOCK (fc) — two blocks in a row: pe_array (9-tap x 4-lane MAC array
    // -> 4 signed 32-bit dot products) then argmax (adds bias, collects
    // the groups, picks the winning class). Neither has address pins.
    // FEEDER (fc) below feeds pe_array 2 beats per output group
    // (pass 0 = features 0..8, pass 1 = features 9..15 padded with 2 zeros);
    // CATCHER (fc) takes argmax's single valid_out pulse.
    // ------------------------------------------------------------------

    logic [127:0] fc_feat;     // the 16 feature bytes, byte j = feature j
    logic [2:0] fc_phase;      // 0..4 gather words 0..3, 5 = stream beats
    logic [4:0] fc_req;        // next weight beat to request (0..beats-1)
    logic fc_p1_v, fc_p2_v;    // beat request pipeline (2 clocks to weight_data)
    logic [3:0] fc_p1_b, fc_p2_b;  // beat index in the pipe; [0]=pass, [3:1]=group
    logic [3:0] fc_dv;         // dot-valid pipeline: 4 clocks behind pe_last
    logic [11:0] fc_dg;        // group index, same 4-clock pipeline
    logic fc_bl1, fc_bl2;      // bias request pipeline (2 clocks to bias_data)
    logic [2:0] fc_bg1, fc_bg2; // group index for the bias request
    logic ar_clr;              // one-clock reset for argmax at inference start

    wire [7:0] fc_groups = 8'((n_classes + 8'd3) >> 2);   // 1..8
    wire [4:0] fc_beats = {fc_groups[3:0], 1'b0};         // groups x 2
    wire [2:0] fc_groups_m1 = 3'(fc_groups - 8'd1);

    // pass 0 = features 0..8 (act bytes 0..8); pass 1 = features 9..15 in
    // act bytes 0..6, bytes 7..8 zero padding
    wire [71:0] pe_act = fc_p2_b[0] ? {16'h0000, fc_feat[127:72]}
                                    : fc_feat[71:0];

    wire pe_valid = fc_p2_v && (state == RUN_FC);
    wire pe_first = pe_valid && !fc_p2_b[0];
    wire pe_last = pe_valid && fc_p2_b[0];

    logic [127:0] pe_dot;      // 4 lanes x 32-bit signed logits
    logic pe_done;
    logic [32*9*4-1:0] pe_acc_debug;

    pe_array u_pe (
        .clk(clk),
        .rst(rst),
        .valid(pe_valid),
        .first(pe_first),
        .last(pe_last),
        .freeze(1'b0),
        .act(pe_act),
        .weight(weight_data),
        .dot(pe_dot),
        .done(pe_done),
        .acc_debug(pe_acc_debug)
    );

    wire ar_valid_out;
    wire [4:0] ar_class_index;
    wire signed [31:0] ar_max_val;
    wire ar_err;

    argmax #(.max_classes(32)) u_argmax (
        .clk(clk),
        .rst(rst || ar_clr),
        .valid_in((state == RUN_FC) && fc_dv[3]),
        .g(fc_dg[11:9]),
        .last_in((state == RUN_FC) && fc_dv[3] && (fc_dg[11:9] == fc_groups_m1)),
        .n_classes(n_classes[5:0]),
        .logit0(pe_dot[31:0]),
        .logit1(pe_dot[63:32]),
        .logit2(pe_dot[95:64]),
        .logit3(pe_dot[127:96]),
        .bias0(bias_data[31:0]),
        .bias1(bias_data[63:32]),
        .bias2(bias_data[95:64]),
        .bias3(bias_data[127:96]),
        .valid_out(ar_valid_out),
        .class_index(ar_class_index),
        .max_val(ar_max_val),
        .err(ar_err)
    );

    // ==================================================================
    // FEEDER — decides which word of the map to ask the memory for next,
    // and carries that word's labels one clock so they meet the data.
    //
    //   rd_idx        -> the word address shown on feat_raddr THIS clock
    //   rx, ry, rg    -> which column / row / group that word is
    //   p_* registers -> those same labels one clock later, when the
    //                    registered read finally answers on feat_rdata
    //
    // The walk is one nested counter: rg is fastest (each pixel has
    // `groups` words), then rx (columns), then ry (rows). When ry has
    // wrapped past the last row, pool_issued stops the stream.
    //
    // The catcher's registers (feat_w_en / feat_w_addr / feat_w_data) are
    // the write half of this same push: a block's valid_out loads them
    // for one clock and that is the memory write.
    // ==================================================================

    logic [12:0] rd_idx;
    logic [5:0] rx;
    logic [5:0] ry;
    logic [1:0] rg;
    logic pool_issued;
    logic [1:0] pcnt;

    // dx/dy: the pooled column/row (x/2, y/2) of the beat whose pool result
    // is on p_out_* this clock (pool registers its outputs one clock after
    // its inputs)
    logic [4:0] dx;
    logic [4:0] dy;

    wire [2:0] pool_groups = 3'((desc_in_ch + 8'd3) >> 2);  // 1..4
    wire [1:0] groups_m1 = 2'(pool_groups - 3'd1);

    wire [7:0] rx_next = {2'b00, rx} + 8'd1;
    wire [7:0] ry_next = {2'b00, ry} + 8'd1;

    wire [7:0] out_row_stride = desc_w_out * 8'(pool_groups);
    wire [12:0] pool_waddr = 13'(dy) * 13'(out_row_stride)
                           + 13'(dx) * 13'(pool_groups)
                           + 13'(p_g_out);

    // featmap read address: the word rd_idx of the source bank

    assign feat_raddr = {src_bank, rd_idx};


    always_ff @(posedge clk, posedge rst) begin

        if (rst) begin

            state <= IDLE;
            layer_idx <= 4'd0;
            weight_base <= 8'd0;
            bias_base <= 7'd0;
            src_bank <= 1'b0;
            done <= 1'b0;
            class_index <= 5'd0;
            max_val <= 32'd0;
            err <= 1'b0;
            weight_addr <= 8'd0;
            bias_addr <= 7'd0;
            feat_w_en <= 1'b0;
            feat_w_addr <= 14'd0;
            feat_w_data <= 32'd0;
            p_valid <= 1'b0;
            p_first <= 1'b0;
            p_last <= 1'b0;
            p_g <= 2'd0;
            p_x <= 6'd0;
            p_y <= 6'd0;
            rd_idx <= 13'd0;
            rx <= 6'd0;
            ry <= 6'd0;
            rg <= 2'd0;
            pool_issued <= 1'b0;
            pcnt <= 2'd0;
            dx <= 5'd0;
            dy <= 5'd0;
            fc_feat <= 128'd0;
            fc_phase <= 3'd0;
            fc_req <= 5'd0;
            fc_p1_v <= 1'b0;
            fc_p2_v <= 1'b0;
            fc_p1_b <= 4'd0;
            fc_p2_b <= 4'd0;
            fc_dv <= 4'd0;
            fc_dg <= 12'd0;
            fc_bl1 <= 1'b0;
            fc_bl2 <= 1'b0;
            fc_bg1 <= 3'd0;
            fc_bg2 <= 3'd0;
            ar_clr <= 1'b0;

        end else begin

            done <= 1'b0;
            feat_w_en <= 1'b0;
            ar_clr <= 1'b0;

            case (state)

                IDLE: begin

                    if (start) begin

                        layer_idx <= 4'd0;
                        weight_base <= 8'd0;
                        bias_base <= 7'd0;
                        src_bank <= 1'b0;
                        err <= 1'b0;
                        ar_clr <= 1'b1;
                        state <= DESC;

                    end

                end

                DESC: begin

                    state <= DECODE;

                end

                DECODE: begin

                    case (desc_kind)

                        8'd0: state <= RUN_CONV;

                        8'd1: begin

                            rx <= 6'd0;
                            ry <= 6'd0;
                            rg <= 2'd0;
                            rd_idx <= 13'd0;
                            pool_issued <= 1'b0;
                            pcnt <= 2'd0;
                            p_valid <= 1'b0;
                            p_first <= 1'b0;
                            p_last <= 1'b0;
                            state <= RUN_POOL;

                        end

                        8'd2: begin

                            rd_idx <= 13'd0;
                            fc_feat <= 128'd0;
                            fc_phase <= 3'd0;
                            fc_req <= 5'd0;
                            fc_p1_v <= 1'b0;
                            fc_p2_v <= 1'b0;
                            fc_dv <= 4'd0;
                            fc_bl1 <= 1'b0;
                            fc_bl2 <= 1'b0;
                            state <= RUN_FC;

                        end

                        8'd3: begin

                            rx <= 6'd0;
                            ry <= 6'd0;
                            rg <= 2'd0;
                            rd_idx <= 13'd0;
                            pool_issued <= 1'b0;
                            p_valid <= 1'b0;
                            p_first <= 1'b0;
                            p_last <= 1'b0;
                            state <= RUN_GAP;

                        end

                        default: state <= DONE;

                    endcase

                end

                RUN_CONV: state <= NEXT;

                RUN_POOL: begin

                    // dx/dy trail p_x/p_y by one clock so they hold the
                    // coordinate of the beat whose result is on p_out_* now

                    dx <= p_x[5:1];
                    dy <= p_y[5:1];

                    // FEEDER (pool): present the next word's address (rd_idx
                    // on feat_raddr) and latch its labels into p_* for the
                    // clock the registered read answers; then step the
                    // rg -> rx -> ry counter chain; stop after the last word

                    if (!pool_issued) begin

                        p_valid <= 1'b1;
                        p_x <= rx;
                        p_y <= ry;
                        p_g <= rg;
                        rd_idx <= rd_idx + 13'd1;

                        if (rg == groups_m1) begin

                            rg <= 2'd0;

                            if (rx_next == desc_w_in) begin

                                rx <= 6'd0;

                                if (ry_next == desc_h_in) begin

                                    ry <= 6'd0;
                                    pool_issued <= 1'b1;

                                end else begin

                                    ry <= ry + 6'd1;

                                end

                            end else begin

                                rx <= rx + 6'd1;

                            end

                        end else begin

                            rg <= rg + 2'd1;

                        end

                    end else begin

                        p_valid <= 1'b0;
                        pcnt <= pcnt + 2'd1;

                        if (pcnt == 2'd2) begin

                            state <= NEXT;

                        end

                    end

                    // CATCHER (pool): pool's registered valid_out says a
                    // 2x2 max is ready; load the write port for one clock
                    // with the pooled word and its address in the other bank

                    if (p_out_valid) begin

                        feat_w_en <= 1'b1;
                        feat_w_addr <= {~src_bank, pool_waddr};
                        feat_w_data <= {p_out3, p_out2, p_out1, p_out0};

                    end

                end

                RUN_FC: begin

                    if (fc_phase < 3'd5) begin

                        // gather the 4 feature words (words 0..3, 16 bytes)
                        // from the source bank; shift so word 0 ends lowest

                        if (fc_phase != 3'd0) begin
                            fc_feat <= {feat_rdata, fc_feat[127:32]};
                        end
                        rd_idx <= rd_idx + 13'd1;
                        fc_phase <= fc_phase + 3'd1;

                    end else begin

                        // FEEDER (fc): request weight beat fc_req. weight_addr
                        // is a register and weight_bram's read is registered,
                        // so the beat reaches pe_array two clocks later (p1->p2)
                        // with first/last/act riding the same pipeline.

                        fc_p1_v <= 1'b0;

                        if (fc_req < fc_beats) begin
                            weight_addr <= weight_base + 8'(fc_req);
                            fc_p1_v <= 1'b1;
                            fc_p1_b <= fc_req[3:0];
                            fc_req <= fc_req + 5'd1;
                        end

                        fc_p2_v <= fc_p1_v;
                        fc_p2_b <= fc_p1_b;

                        // dot products arrive 4 clocks after a group's last
                        // beat (3 mac stages + 1 adder tree): track that and
                        // carry the group index along

                        fc_dv <= {fc_dv[2:0], pe_last};
                        fc_dg <= {fc_dg[8:0], fc_p2_b[3:1]};

                        // bias word for the group: bias_addr register plus the
                        // registered bias read = 2 clocks, so load it 2 clocks
                        // after the last beat, ready on the dot-valid clock

                        fc_bl1 <= pe_last;
                        fc_bl2 <= fc_bl1;
                        fc_bg1 <= fc_p2_b[3:1];
                        fc_bg2 <= fc_bg1;

                        if (fc_bl2) begin
                            bias_addr <= bias_base + 7'(fc_bg2);
                        end

                        // CATCHER (fc): argmax adds the biases, compares the
                        // n_classes logits and pulses valid_out once

                        if (ar_valid_out) begin
                            class_index <= ar_class_index;
                            max_val <= ar_max_val;
                            state <= NEXT;
                        end else if (ar_err) begin
                            err <= 1'b1;
                            state <= NEXT;
                        end

                    end

                end

                RUN_GAP: begin

                    // FEEDER (gap): same counter walk as pool, plus first/last
                    // flags latched with the beat (first = very first word of
                    // the map, last = the word that ends it)

                    if (!pool_issued) begin

                        p_valid <= 1'b1;
                        p_x <= rx;
                        p_y <= ry;
                        p_g <= rg;
                        p_first <= (rx == 6'd0) && (ry == 6'd0) && (rg == 2'd0);
                        p_last <= (rx_next == desc_w_in) && (ry_next == desc_h_in) && (rg == groups_m1);
                        rd_idx <= rd_idx + 13'd1;

                        if (rg == groups_m1) begin

                            rg <= 2'd0;

                            if (rx_next == desc_w_in) begin

                                rx <= 6'd0;

                                if (ry_next == desc_h_in) begin

                                    ry <= 6'd0;
                                    pool_issued <= 1'b1;

                                end else begin

                                    ry <= ry + 6'd1;

                                end

                            end else begin

                                rx <= rx + 6'd1;

                            end

                        end else begin

                            rg <= rg + 2'd1;

                        end

                    end else begin

                        p_valid <= 1'b0;

                    end

                    // CATCHER (gap): gap emits 4 beats, g_out 0..3, one per
                    // output group; each valid_out loads the write port for
                    // one clock (address = the group word in the other bank);
                    // the 4th one ends the layer

                    if (ga_valid_out) begin

                        feat_w_en <= 1'b1;
                        feat_w_addr <= {~src_bank, 13'(ga_g_out)};
                        feat_w_data <= {ga_out3, ga_out2, ga_out1, ga_out0};

                        if (ga_g_out == 2'd3) begin

                            state <= NEXT;

                        end

                    end

                end

                NEXT: begin

                    weight_base <= weight_base + desc_beats;
                    bias_base <= bias_base + desc_words;
                    src_bank <= ~src_bank;

                    if (last_layer) begin

                        state <= DONE;

                    end else begin

                        layer_idx <= layer_idx + 4'd1;
                        state <= DESC;

                    end

                end

                DONE: begin

                    done <= 1'b1;
                    state <= IDLE;

                end

                default: state <= IDLE;

            endcase

        end

    end


endmodule

`default_nettype wire
