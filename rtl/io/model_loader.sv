`default_nettype none
`timescale 1ns/1ps


module model_loader (
    input wire logic clk,
    input wire logic rst,

    // from uart rx
    input wire logic rx_valid,
    input wire logic [7:0] rx_data,

    // to uart tx
    output logic tx_send,
    output logic [7:0] tx_data,
    input wire logic tx_busy,

    // to crc32
    output logic crc_init,
    output logic crc_valid,
    output logic [7:0] crc_data,
    input wire logic [31:0] crc_in,

    // to weight bram
    output logic w_en,
    output logic [7:0] w_addr,
    output logic [287:0] w_data,

    // to desc ram
    output logic d_en,
    output logic [3:0] d_addr,
    output logic [127:0] d_data,

    // to bias ram
    output logic b_en,
    output logic [5:0] b_addr,
    output logic [127:0] b_data,

    // to npu top
    output logic bank,
    input wire logic infer_busy,
    output logic [3:0] err
);

    // state machine, byte counters and assembly registers ici

endmodule

`default_nettype wire
