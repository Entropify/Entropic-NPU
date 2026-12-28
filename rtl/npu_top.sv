`default_nettype none
`timescale 1ns/1ps


// npu_top — the descriptor sequencer
//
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

    

endmodule

`default_nettype wire
