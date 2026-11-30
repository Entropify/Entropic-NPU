`default_nettype none
`timescale 1ns/1ps

module desc_ram (
    input wire logic clk,

    input wire logic w_en,
    input wire logic [4:0] w_addr,
    input wire logic [127:0] w_data,

    input wire logic [4:0] r_addr,
    output logic [127:0] r_data
);

    (* ram_style = "distributed" *)
    logic [127:0] bank_a [0:15];

    (* ram_style = "distributed" *)
    logic [127:0] bank_b [0:15];

    always_ff @(posedge clk) begin

        if (w_en && !w_addr[4]) bank_a[w_addr[3:0]] <= w_data;

        if (w_en && w_addr[4]) bank_b[w_addr[3:0]] <= w_data;

        r_data <= r_addr[4] ? bank_b[r_addr[3:0]] : bank_a[r_addr[3:0]];

    end

endmodule

`default_nettype wire
