`default_nettype none
`timescale 1ns/1ps


// turns the UART byte stream into a loaded model
//
// Frame layout, in the order the bytes arrive:
//
//   AA 55 | header 24 B | descriptors | weights | biases | 5A A5
//
// Each payload section is a run of identical-size units, and each unit is
// exactly one memory word:
//
//   descriptor   16 bytes = 128 bits -> desc_ram
//   weight beat  36 bytes = 288 bits -> weight_bram
//   bias word    16 bytes = 128 bits -> bias_ram
//
// Every write goes to the IDLE bank; the bank bit flips only after magic,
// version, counts, dims, CRC and the end marker all pass.
//
// CONTRACT
//   * One byte per rx_valid pulse; rx_valid is a 1-clock pulse from uart_rx.
//   * crc_init goes high during the LAST header byte, one clock before the
//     first payload byte, so it never collides with the first crc_valid.
//   * crc_valid follows rx_valid while a payload section is being received.
//   * w_addr[7] is the weight bank: 1 = load into the idle bank.
//   * err holds the first failure code (1..9) until the next frame starts.
//   * bank is the LIVE model: 0 or 1.
//   * n_layers / n_classes hold the counts of the last accepted header.
//     They are latched when the header is accepted and keep the previous
//     model's values if a later frame fails.

module model_loader (
    input wire logic clk,
    input wire logic rst,

    // from uart_rx
    input wire logic rx_valid,
    input wire logic [7:0] rx_data,

    // to uart_tx
    output logic tx_send,
    output logic [7:0] tx_data,
    input wire logic tx_busy,

    // to crc32
    output logic crc_init,
    output logic crc_valid,
    output logic [7:0] crc_data,
    input wire logic [31:0] crc_in,

    // to weight_bram
    output logic w_en,
    output logic [7:0] w_addr,
    output logic [287:0] w_data,

    // to desc_ram
    output logic d_en,
    output logic [4:0] d_addr,   // [4] = bank
    output logic [127:0] d_data,

    // to bias_ram
    output logic b_en,
    output logic [6:0] b_addr,   // [6] = bank
    output logic [127:0] b_data,

    // to npu_top
    output logic bank,
    input wire logic infer_busy,
    output logic [3:0] err,
    output logic [7:0] n_layers,
    output logic [7:0] n_classes
);

    typedef enum logic [3:0] {
        MAGIC_A,
        MAGIC_B,
        HEADER,
        DESC,
        WEIGHT,
        BIAS,
        END_A,
        END_B,
        REPLY
    } state_t;

    state_t state;

    logic [4:0] header_byte_count;
    logic [191:0] header_bytes;

    logic [5:0] byte_in_unit; //per bit counter for all item size (16 for descriptor and bias chunk, 36 for weight chunk)

    logic [3:0] descriptor_index;
    logic [6:0] weight_beat_index;
    logic [5:0] bias_word_index;

    // the last byte of a unit rides on rx_data, so bit 287:280 is written but
    // never read back
    
    /* verilator lint_off UNUSEDSIGNAL */
    logic [287:0] assembly_word; // this is the current memeory slot used to build the incoming section
    /* verilator lint_on UNUSEDSIGNAL */

    logic [7:0] previous_output_width;
    logic [7:0] previous_output_height;
    logic [7:0] previous_output_channels;
    logic [15:0] weight_beats_so_far;
    logic [15:0] bias_words_so_far;

    logic [3:0] reply_index;


    // named views of the captured header

    wire [7:0] header_layers = header_bytes[8*5 +: 8];
    wire [7:0] header_classes = header_bytes[8*6 +: 8];

    wire [15:0] header_in_w = header_bytes[8*8 +: 16];
    wire [15:0] header_in_h = header_bytes[8*10 +: 16];
    wire [15:0] header_beats = header_bytes[8*12 +: 16];

    wire [15:0] header_words = header_bytes[8*14 +: 16];
    wire [31:0] header_payload = header_bytes[8*16 +: 32];
    wire [31:0] header_crc = header_bytes[8*20 +: 32];

    

    wire header_magic_ok = (header_bytes[31:0] == 32'h3155_504E); //check for magic (NPU1)

    wire header_version_ok = (header_bytes[8*4 +: 8] == 8'd1);

    wire header_flags_ok = (header_bytes[8*7 +: 8] & 8'hFE) == 8'd0; // checking for 0000_0001 with end mask

    wire header_ranges_ok = (header_layers >= 8'd1) && (header_layers <= 8'd16) &&
                            (header_classes >= 8'd1) && (header_classes <= 8'd32) &&
                            (header_in_w >= 16'd1) && (header_in_w <= 16'd50) &&
                            (header_in_h >= 16'd1) && (header_in_h <= 16'd50) &&
                            (header_beats <= 16'd128) && (header_words <= 16'd64) &&
                            header_flags_ok;

    wire [31:0] header_expected = 32'(header_layers) * 32'd16 +
                                  32'(header_beats) * 32'd36 +
                                  32'(header_words) * 32'd16;

    wire header_payload_ok = (header_payload == header_expected);
    wire header_ok = header_magic_ok && header_version_ok && header_ranges_ok && header_payload_ok;


    // descriptor field views: byte 15 rides on rx_data because assembly_word
    // does not have it yet in the clock it arrives

    wire [127:0] descriptor_word = {rx_data, assembly_word[119:0]};

    wire [7:0] desc_kind = descriptor_word[7:0];
    wire [7:0] desc_in_ch = descriptor_word[15:8];
    wire [7:0] desc_out_ch = descriptor_word[23:16];
    wire [7:0] desc_w_in = descriptor_word[31:24];
    wire [7:0] desc_h_in = descriptor_word[39:32];
    wire [7:0] desc_w_out = descriptor_word[47:40];
    wire [7:0] desc_h_out = descriptor_word[55:48];
    wire [7:0] desc_shift = descriptor_word[63:56];
    wire [15:0] desc_beats = descriptor_word[79:64];
    wire [15:0] desc_words = descriptor_word[95:80];
    wire [15:0] desc_reserved = descriptor_word[127:112];

    wire desc_kind_ok = (desc_kind <= 8'd3);

    wire desc_dims_ok = (desc_w_in != 8'd0) && (desc_h_in != 8'd0) &&
                        (desc_w_out != 8'd0) && (desc_h_out != 8'd0);
    wire desc_chain_ok = (desc_w_in == previous_output_width) &&
                         (desc_h_in == previous_output_height) &&
                         (desc_in_ch == previous_output_channels);

    wire desc_shape_ok = (desc_kind == 8'd0) ? ((desc_w_out == desc_w_in - 8'd2) &&
                                                (desc_h_out == desc_h_in - 8'd2)) :
                         (desc_kind == 8'd1) ? ((desc_w_out == (desc_w_in >> 1)) &&
                                                (desc_h_out == (desc_h_in >> 1))) :
                                               ((desc_w_out == 8'd1) && (desc_h_out == 8'd1));
    wire desc_shift_ok = (desc_shift <= 8'd63);

    wire desc_out_ch_ok = (desc_kind == 8'd2) ? ((desc_out_ch >= 8'd1) && (desc_out_ch <= 8'd32))
                                              : ((desc_out_ch >= 8'd1) && (desc_out_ch <= 8'd16));

    wire desc_ok = desc_kind_ok && desc_out_ch_ok && desc_dims_ok &&
                   desc_chain_ok && desc_shape_ok && desc_shift_ok &&
                   (desc_reserved == 16'd0);


    // crc and reply helpers

    assign crc_data = rx_data;
    assign crc_init = (state == HEADER) && (header_byte_count == 5'd23) && header_ok;
    assign crc_valid = rx_valid && ((state == DESC) || (state == WEIGHT) || (state == BIAS));

    wire [3:0] reply_length = (err == 4'd0) ? 4'd3 : 4'd5;

    function automatic logic [7:0] reply_char(input logic [3:0] code, input logic [3:0] index);

        if (code == 4'd0) begin

            case (index)
                4'd0: reply_char = 8'h4F;  // 'O'
                4'd1: reply_char = 8'h4B; // 'K'
                default: reply_char = 8'h0A;   // newline
            endcase

        end else begin

            case (index)
                4'd0: reply_char = 8'h45; // 'E'
                4'd1: reply_char = 8'h52;   // 'R'
                4'd2: reply_char = 8'h52;   // 'R'
                4'd3: reply_char = 8'h30 + {4'd0, code}; //h30 is ASCII 0, adding n value to ASCII 0 gives ASCII n, ts lowk smart icl >:)
                default: reply_char = 8'h0A; // newline \n
            endcase

        end

    endfunction


    // state machine

    always_ff @(posedge clk, posedge rst) begin

        if (rst) begin

            state <= MAGIC_A;
            header_byte_count <= 5'd0;
            header_bytes <= 192'd0;
            byte_in_unit <= 6'd0;
            descriptor_index <= 4'd0;
            weight_beat_index <= 7'd0;
            bias_word_index <= 6'd0;
            assembly_word <= 288'd0;
            previous_output_width <= 8'd0;
            previous_output_height <= 8'd0;
            previous_output_channels <= 8'd0;
            weight_beats_so_far <= 16'd0;
            bias_words_so_far <= 16'd0;
            reply_index <= 4'd0;
            bank <= 1'b0;
            err <= 4'd0;
            n_layers <= 8'd0;
            n_classes <= 8'd0;
            tx_send <= 1'b0;
            tx_data <= 8'd0;
            d_en <= 1'b0;
            d_addr <= 5'd0;
            d_data <= 128'd0;
            w_en <= 1'b0;
            w_addr <= 8'd0;
            w_data <= 288'd0;
            b_en <= 1'b0;
            b_addr <= 7'd0;
            b_data <= 128'd0;

        end else begin

            d_en <= 1'b0;
            w_en <= 1'b0;
            b_en <= 1'b0;
            tx_send <= 1'b0;

            if (state == REPLY) begin

                // !tx_send: tx_busy lags one clock behind an accepted send, so
                // the previous send must also block a new one this clock
                if (!tx_busy && !tx_send) begin

                    if (reply_index == reply_length) begin

                        state <= MAGIC_A;
                        reply_index <= 4'd0;

                    end else begin

                        tx_data <= reply_char(err, reply_index);
                        tx_send <= 1'b1;
                        reply_index <= reply_index + 4'd1;

                    end

                end

            end else if (rx_valid) begin

                case (state)

                    MAGIC_A: begin

                        if (rx_data == 8'hAA) state <= MAGIC_B;

                    end

                    MAGIC_B: begin

                        if (rx_data == 8'h55) begin

                            if (infer_busy) begin

                                err <= 4'd9;
                                state <= REPLY;

                            end else begin

                                header_byte_count <= 5'd0;
                                err <= 4'd0;
                                state <= HEADER;   //magic accepted :)

                            end

                        end else if (rx_data != 8'hAA) begin

                            state <= MAGIC_A;

                        end

                    end

                    HEADER: begin

                        header_bytes[8*header_byte_count +: 8] <= rx_data;
                        header_byte_count <= header_byte_count + 5'd1;

                        if (header_byte_count == 5'd23) begin

                            if (!header_magic_ok) begin

                                err <= 4'd1;
                                state <= REPLY;

                            end else if (!header_version_ok) begin

                                err <= 4'd2;
                                state <= REPLY;

                            end else if (!header_ranges_ok) begin

                                err <= 4'd5;
                                state <= REPLY;

                            end else if (!header_payload_ok) begin

                                err <= 4'd3;
                                state <= REPLY;

                            end else begin

                                byte_in_unit <= 6'd0;
                                descriptor_index <= 4'd0;
                                weight_beat_index <= 7'd0;
                                bias_word_index <= 6'd0;
                                weight_beats_so_far <= 16'd0;
                                bias_words_so_far <= 16'd0;
                                previous_output_width <= header_in_w[7:0];
                                previous_output_height <= header_in_h[7:0];
                                previous_output_channels <= 8'd1;   //first layer is always one channel (the 50x50 greyscale)
                                n_layers <= header_layers;
                                n_classes <= header_classes;
                                state <= DESC;

                            end

                        end

                    end

                    DESC: begin

                        assembly_word[8*byte_in_unit +: 8] <= rx_data;

                        if (byte_in_unit != 6'd15) begin

                            byte_in_unit <= byte_in_unit + 6'd1;

                        end else if (!desc_ok) begin

                            err <= 4'd5;
                            state <= REPLY;

                        end else begin

                            d_en <= 1'b1;
                            d_addr <= {~bank, descriptor_index};
                            d_data <= descriptor_word;

                            byte_in_unit <= 6'd0;
                            previous_output_width <= desc_w_out;
                            previous_output_height <= desc_h_out;
                            previous_output_channels <= desc_out_ch;
                            weight_beats_so_far <= weight_beats_so_far + desc_beats;
                            bias_words_so_far <= bias_words_so_far + desc_words;

                            if (5'd1 + {1'b0, descriptor_index} == header_layers[4:0]) begin

                                if ((weight_beats_so_far + desc_beats) != header_beats ||
                                    (bias_words_so_far + desc_words) != header_words) begin

                                    err <= 4'd6;
                                    state <= REPLY;

                                end else if (header_beats != 16'd0) begin

                                    state <= WEIGHT;

                                end else if (header_words != 16'd0) begin

                                    state <= BIAS;

                                end else begin

                                    state <= END_A;

                                end

                            end else begin

                                descriptor_index <= descriptor_index + 4'd1;

                            end

                        end

                    end

                    WEIGHT: begin

                        assembly_word[8*byte_in_unit +: 8] <= rx_data;

                        if (byte_in_unit != 6'd35) begin

                            byte_in_unit <= byte_in_unit + 6'd1;

                        end else begin

                            w_en <= 1'b1;
                            w_addr <= {~bank, weight_beat_index};
                            w_data <= {rx_data, assembly_word[279:0]};

                            byte_in_unit <= 6'd0;

                            if (8'd1 + {1'b0, weight_beat_index} == header_beats[7:0]) begin

                                if (header_words != 16'd0) state <= BIAS;
                                else state <= END_A;

                            end else begin

                                weight_beat_index <= weight_beat_index + 7'd1;

                            end

                        end

                    end

                    BIAS: begin

                        assembly_word[8*byte_in_unit +: 8] <= rx_data;

                        if (byte_in_unit != 6'd15) begin

                            byte_in_unit <= byte_in_unit + 6'd1;

                        end else begin

                            b_en <= 1'b1;
                            b_addr <= {~bank, bias_word_index};
                            b_data <= {rx_data, assembly_word[119:0]};

                            byte_in_unit <= 6'd0;

                            if (7'd1 + {1'b0, bias_word_index} == header_words[6:0]) begin

                                state <= END_A;

                            end else begin

                                bias_word_index <= bias_word_index + 6'd1;

                            end

                        end

                    end

                    END_A: begin

                        if (rx_data == 8'h5A) begin

                            state <= END_B;

                        end else begin

                            err <= 4'd7;
                            state <= REPLY;

                        end

                    end

                    END_B: begin

                        if (rx_data != 8'hA5) begin

                            err <= 4'd7;

                        end else if (crc_in != header_crc) begin

                            err <= 4'd4;

                        end else begin

                            err <= 4'd0;
                            bank <= ~bank;

                        end

                        state <= REPLY;

                    end

                    REPLY: begin

                        state <= MAGIC_A;

                    end

                    default: state <= MAGIC_A;

                endcase

            end

        end

    end

endmodule

`default_nettype wire
