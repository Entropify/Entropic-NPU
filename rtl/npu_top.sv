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
// STAGE 2a: descriptor-walk FSM with run-state stubs. The four RUN_* states
// only advance to NEXT; they do not touch the datapath yet, so the weight /
// bias / feature-map address and write outputs stay at their reset values.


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

    // desc_ram has a registered read, so the address presented during DESC
    // is on desc_data during DECODE

    assign desc_addr = {bank, layer_idx};

    wire [7:0] layer_next = {4'd0, layer_idx} + 8'd1;
    wire last_layer = (layer_next == n_layers);

    assign infer_busy = (state != IDLE);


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
            feat_raddr <= 14'd0;
            feat_w_en <= 1'b0;
            feat_w_addr <= 14'd0;
            feat_w_data <= 32'd0;

        end else begin

            done <= 1'b0;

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
                        8'd1: state <= RUN_POOL;
                        8'd2: state <= RUN_FC;
                        8'd3: state <= RUN_GAP;
                        default: state <= DONE;

                    endcase

                end

                RUN_CONV: state <= NEXT;

                RUN_POOL: state <= NEXT;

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
