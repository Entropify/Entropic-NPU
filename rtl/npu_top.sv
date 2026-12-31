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
// STAGE 2b: descriptor-walk FSM + run_pool (read src bank, pool, write ~src
// bank). RUN_CONV / RUN_FC / RUN_GAP are still one-clock stubs; the weight /
// bias address outputs stay at their reset values.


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
    // pool: one instance, shared by every pool layer
    // ------------------------------------------------------------------

    logic p_valid;
    logic [1:0] p_g;
    logic [5:0] p_x;
    logic [5:0] p_y;

    logic p_out_valid;
    logic [1:0] p_g_out;
    logic [7:0] p_out0;
    logic [7:0] p_out1;
    logic [7:0] p_out2;
    logic [7:0] p_out3;

    pool #(.W(62)) u_pool (
        .clk(clk),
        .rst(rst),
        .valid_in(p_valid),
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

    // rd_idx is the map word address; rx/ry/rg are the column, row and group that word belongs to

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

        end else begin

            done <= 1'b0;
            feat_w_en <= 1'b0;

            case (state)

                IDLE: begin

                    if (start) begin

                        layer_idx <= 4'd0;
                        weight_base <= 8'd0;
                        bias_base <= 7'd0;
                        src_bank <= 1'b0;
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
                            state <= RUN_POOL;

                        end

                        8'd2: state <= RUN_FC;
                        8'd3: state <= RUN_GAP;
                        default: state <= DONE;

                    endcase

                end

                RUN_CONV: state <= NEXT;

                RUN_POOL: begin

                    // dx/dy trail p_x/p_y by one clock so they hold the
                    // coordinate of the beat whose result is on p_out_* now

                    dx <= p_x[5:1];
                    dy <= p_y[5:1];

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

                    if (p_out_valid) begin

                        feat_w_en <= 1'b1;
                        feat_w_addr <= {~src_bank, pool_waddr};
                        feat_w_data <= {p_out3, p_out2, p_out1, p_out0};

                    end

                end

                RUN_FC: state <= NEXT;

                RUN_GAP: state <= NEXT;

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
