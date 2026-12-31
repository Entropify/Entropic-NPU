`default_nettype none

`timescale 1ns/1ps


/*

memory structure cus im dumb

                 col 0   col 1   col 2   ...   col 63
group 0 (ch 0-3)   1 word  1 word  1 word      1 word     <- 64 words
group 1 (ch 4-7)   1 word  1 word  1 word      1 word     <- 64 words
group 2 (ch 8-11)  1 word  1 word  1 word      1 word     <- 64 words
group 3 (ch12-15)  1 word  1 word  1 word      1 word     <- 64 words
                   └───── 4 words per column ─────┘
                                × 64 columns
                                 = 256 words


*/


module line_buffer #(
    parameter int WMAX = 64
)
(

    input wire logic clk,
    input wire logic rst,

    input wire logic sweep,

    input wire logic [6:0] W_run,  //map width this layer from descriptor
    input wire logic map_start,

    input wire logic valid_in,
    input wire logic [1:0] g, // which group of 4 channels this beat holds
    input wire logic [7:0] din0,
    input wire logic [7:0] din1,
    input wire logic [7:0] din2,
    input wire logic [7:0] din3,

    input wire logic advance, // move one column
    input wire logic [3:0] ch_sel,  // which input channel to expose

    output logic valid_out,// the 9 taps are meaningful
    output logic [3:0] ch_out, // ch_sel, delayed with the data
    output logic [71:0] tap

);

localparam int CW = $clog2(WMAX); //ceiling log to figure out how many bits to store the address of each column
localparam int WORDS = 4 * WMAX; //4 groups (g) * number of columns ina row
localparam int AW = CW + 2; // ts full ram adress = row address width + 2 (since 4 groups takes up 2 bits)


logic [CW-1:0] col;
logic [1:0] rows_seen; // saturates at 2, basiucally has it seen 2 rows yet?

logic [1:0] wr_slot; //current R
logic [1:0] mid_slot; // R - 1
logic [1:0] top_slot; // R -2

wire row_done = advance && (col == CW'(W_run -1)); // high when last column of this row
wire warm = (rows_seen == 2'd2);  // rows R-2 and R-1 exist

(* ram_style = "distributed" *)
logic [31:0] ram0 [0:WORDS-1];

(* ram_style = "distributed" *)
logic [31:0] ram1 [0:WORDS-1];

(* ram_style = "distributed" *)
logic [31:0] ram2 [0:WORDS-1];


always_ff @(posedge clk, posedge rst) begin

        if (rst || map_start) begin

            col <= '0;
            rows_seen <= 2'd0;
            wr_slot <= 2'd0;
            mid_slot <= 2'd2;
            top_slot <= 2'd1;

        end

        else if (advance) begin

            if (row_done) begin

                col <= {CW{1'b0}};

                if (rows_seen != 2'd2) begin
                    rows_seen <= rows_seen + 2'd1;
                end
                
                wr_slot <= top_slot;
                mid_slot <= wr_slot;
                top_slot <= mid_slot;

            end

            else begin

                col <= col + CW'(1);

            end

        end

end


// write
wire [AW-1:0] addr_w = {col, g};  // column + which group arrived
wire [31:0] wdata = {din3, din2, din1, din0};   // byte0 = channel 4g+0

wire we0 = valid_in && (wr_slot == 2'd0);
wire we1 = valid_in && (wr_slot == 2'd1); //write enables for each cghannel
wire we2 = valid_in && (wr_slot == 2'd2);

//read 

wire [AW-1:0] addr_r = {col, ch_sel[3:2]};  //column + which group to look at. REMEMEBR All three RAMs are read at the same address!!!!! WTFFF

logic [31:0] q0, q1, q2; //diff rows read


always_ff @(posedge clk) begin
        
    if (we0) ram0[addr_w] <= wdata;

end
    
assign q0 = ram0[addr_r];

always_ff @(posedge clk) begin

        if (we1) ram1[addr_w] <= wdata;

    
end

assign q1 = ram1[addr_r];


always_ff @(posedge clk) begin

    if (we2) ram2[addr_w] <= wdata;

end
    
assign q2 = ram2[addr_r];


// which ram is which row

wire [31:0] q_live = (wr_slot  == 2'd0) ? q0 : (wr_slot  == 2'd1) ? q1 : q2;

wire [31:0] q_mid = (mid_slot == 2'd0) ? q0 : (mid_slot == 2'd1) ? q1 : q2;

wire [31:0] q_top = (top_slot == 2'd0) ? q0 : (top_slot == 2'd1) ? q1 : q2;



 // pick one channel out of the four in the word
wire [7:0] b_live = q_live[8*ch_sel[1:0] +: 8];
wire [7:0] b_mid = q_mid[8*ch_sel[1:0] +: 8];
wire [7:0] b_top = q_top[8*ch_sel[1:0] +: 8];

// per-channel horizontal history, 2 deep, one set per row

logic [7:0] h1_live [0:15], h2_live [0:15];
logic [7:0] h1_mid [0:15], h2_mid [0:15];
logic [7:0] h1_top [0:15], h2_top [0:15];


always_ff @(posedge clk) begin

    if (sweep) begin

        h1_live[ch_sel] <= b_live;
        h2_live[ch_sel] <= h1_live[ch_sel];
        h1_mid[ch_sel] <= b_mid;
        h2_mid[ch_sel] <= h1_mid[ch_sel];
        h1_top[ch_sel] <= b_top;
        h2_top[ch_sel] <= h1_top[ch_sel];
    end

end

// the window: t = ky*3 + kx
// ky=0 -> top row (R-2), ky=1 -> mid (R-1), ky=2 -> live (R)
// kx=0 -> X-2, kx=1 -> X-1, kx=2 -> X

assign tap[0 +: 8] = h2_top [ch_sel];
assign tap[8*1 +: 8] = h1_top [ch_sel];
assign tap[8*2 +: 8] = b_top;

assign tap[8*3 +: 8] = h2_mid [ch_sel];
assign tap[8*4 +: 8] = h1_mid [ch_sel];
assign tap[8*5 +: 8] = b_mid;

assign tap[8*6 +: 8] = h2_live[ch_sel];
assign tap[8*7 +: 8] = h1_live[ch_sel];
assign tap[8*8 +: 8] = b_live;

assign valid_out = warm && (col >= CW'(2)) && sweep;
assign ch_out = ch_sel;


endmodule


`default_nettype wire
