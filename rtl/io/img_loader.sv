`default_nettype none
`timescale 1ns/1ps


// img_loader — turns the UART byte stream into a feature-map input image
//
// Frame layout, in the order the bytes arrive:
//
//   "IMG1" | w:u16 | h:u16 | pixels (w*h bytes, row-major) | crc32:u32
//
// All multi-byte fields are little-endian. The wire is shared with
// model_loader: model frames start with AA 55, image frames start with
// "IMG1". busy is high from the first magic byte to the end of the frame so
// the top level can gate model_loader's rx_valid with ~busy.
//
// Every pixel becomes one 32-bit word in featmap_bram bank 0:
//
//   w_addr = {bank = 0, pixel index}     (index = y*w + x = arrival order)
//   w_data = {24'd0, pixel}              (channel 0 only; channels 1..3 zero)
//
// CONTRACT
//   * One byte per rx_valid pulse; rx_valid is a 1-clock pulse from uart_rx.
//   * crc_init is high during the LAST header byte, one clock before the
//     first pixel, so it never collides with the first crc_valid.
//   * crc_valid follows rx_valid while pixels are being received.
//   * crc32 covers the pixel bytes only (not the magic, w, h).
//   * img_done is a one-clock pulse after the CRC matches.
//   * busy is high from the first magic byte until the frame ends (success
//     or abort); low in IDLE.
//   * err holds the first failure code (1 dims, 2 crc, 3 busy) until the
//     next frame starts.
//   * infer_busy is sampled at the last magic byte: a frame that arrives
//     while the NPU is inferring is dropped with err 3.

module img_loader #(
    parameter int MAX_DIM = 64
) (
    input wire logic clk,
    input wire logic rst,

    input wire logic rx_valid,
    input wire logic [7:0] rx_data,

    output logic w_en,
    output logic [13:0] w_addr,
    output logic [31:0] w_data,

    output logic img_done,
    output logic busy,
    input wire logic infer_busy,
    output logic [3:0] err
);

    typedef enum logic [3:0] {
        IDLE,
        MAGIC_M,
        MAGIC_G,
        MAGIC_1,
        W_LOW,
        W_HIGH,
        H_LOW,
        H_HIGH,
        PIXELS,
        CRC_0,
        CRC_1,
        CRC_2,
        CRC_3
    } state_t;

    state_t state;

    logic [7:0] w_low;
    logic [7:0] w_high;
    logic [7:0] h_low;

    logic [12:0] pixel_index;
    logic [12:0] pixel_total;

    logic [23:0] crc_received;

    // the dimensions as they stand in the clock the last header byte arrives
    wire [15:0] w_now = {w_high, w_low};
    wire [15:0] h_now = {rx_data, h_low};

    wire dims_ok_now = (w_now != 16'd0) && (w_now <= 16'(MAX_DIM)) &&
                       (h_now != 16'd0) && (h_now <= 16'(MAX_DIM));

    wire [12:0] pixels_now = 13'(w_now[6:0] * h_now[6:0]);

    // its own crc block — only this loader uses it
    logic crc_init;
    logic crc_valid;
    logic [7:0] crc_data;
    logic [31:0] crc_in;

    assign crc_data = rx_data;
    assign crc_init = (state == H_HIGH) && rx_valid && dims_ok_now;
    assign crc_valid = (state == PIXELS) && rx_valid;

    crc32 crc_unit (
        .clk   (clk),
        .rst   (rst),
        .init  (crc_init),
        .valid (crc_valid),
        .data  (crc_data),
        .crc   (crc_in)
    );

    assign busy = (state != IDLE);

    always_ff @(posedge clk, posedge rst) begin

        if (rst) begin

            state <= IDLE;
            w_low <= 8'd0;
            w_high <= 8'd0;
            h_low <= 8'd0;
            pixel_index <= 13'd0;
            pixel_total <= 13'd0;
            crc_received <= 24'd0;
            w_en <= 1'b0;
            w_addr <= 14'd0;
            w_data <= 32'd0;
            img_done <= 1'b0;
            err <= 4'd0;

        end else begin

            w_en <= 1'b0;
            img_done <= 1'b0;

            if (rx_valid) begin

                case (state)

                    IDLE: begin

                        if (rx_data == 8'h49) state <= MAGIC_M;   // 'I'

                    end

                    MAGIC_M: begin

                        if (rx_data == 8'h4D) state <= MAGIC_G;   // 'M'
                        else if (rx_data != 8'h49) state <= IDLE; // 'I' restarts

                    end

                    MAGIC_G: begin

                        if (rx_data == 8'h47) state <= MAGIC_1;   // 'G'
                        else if (rx_data == 8'h49) state <= MAGIC_M;
                        else state <= IDLE;

                    end

                    MAGIC_1: begin

                        if (rx_data == 8'h31) begin               // '1'

                            if (infer_busy) begin
                                err <= 4'd3;
                                state <= IDLE;
                            end else begin
                                err <= 4'd0;
                                state <= W_LOW;
                            end

                        end else if (rx_data == 8'h49) begin
                            state <= MAGIC_M;
                        end else begin
                            state <= IDLE;
                        end

                    end

                    W_LOW: begin

                        w_low <= rx_data;
                        state <= W_HIGH;

                    end

                    W_HIGH: begin

                        w_high <= rx_data;
                        state <= H_LOW;

                    end

                    H_LOW: begin

                        h_low <= rx_data;
                        state <= H_HIGH;

                    end

                    H_HIGH: begin

                        if (dims_ok_now) begin
                            pixel_index <= 13'd0;
                            pixel_total <= pixels_now;
                            state <= PIXELS;
                        end else begin
                            err <= 4'd1;
                            state <= IDLE;
                        end

                    end

                    PIXELS: begin

                        w_en <= 1'b1;
                        w_addr <= {1'b0, pixel_index};
                        w_data <= {24'd0, rx_data};

                        if (pixel_index + 13'd1 == pixel_total) begin
                            state <= CRC_0;
                        end else begin
                            pixel_index <= pixel_index + 13'd1;
                        end

                    end

                    CRC_0: begin

                        crc_received[7:0] <= rx_data;
                        state <= CRC_1;

                    end

                    CRC_1: begin

                        crc_received[15:8] <= rx_data;
                        state <= CRC_2;

                    end

                    CRC_2: begin

                        crc_received[23:16] <= rx_data;
                        state <= CRC_3;

                    end

                    CRC_3: begin

                        if ({rx_data, crc_received[23:0]} == crc_in) begin
                            err <= 4'd0;
                            img_done <= 1'b1;
                        end else begin
                            err <= 4'd2;
                        end

                        state <= IDLE;

                    end

                    default: state <= IDLE;

                endcase

            end

        end

    end

endmodule

`default_nettype wire
