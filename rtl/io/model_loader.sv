`default_nettype none
`timescale 1ns/1ps


// model_loader — turns the UART byte stream into a loaded model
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
    output logic [3:0] err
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
                default: reply_char = 8'h0A;   // newline
            endcase

        end

    endfunction


    

endmodule

`default_nettype wire
