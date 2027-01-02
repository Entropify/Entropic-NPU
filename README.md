# Entropic-NPU

CNN NPU with weights streamed in over UART at runtime, allowing one bitstream to run any model that fits the format.

## Status

**17 of 19 RTL files written with 17 have testbenches. `npu_top` is mid-write (walk + pool + gap + fc jobs done, conv next, no full top bench yet); `basys3_top` is still empty.**

---

## Compute (7/7)

- [x] `mac.sv` — 8×8 signed multiply-accumulate, sign-extended to 17 bits
- [x] `adder_tree.sv` — 9-input registered adder tree
- [x] `pe_array.sv` — 9 taps × 4 lanes = 36 MACs
- [x] `requant.sv` — bias → shift → round → clamp (**this is also the ReLU**)
- [x] `pool.sv` — 2×2 max pool, group tag `g_out`
- [x] `gap.sv` — 16-channel global average pool, `>>7`, saturate
- [x] `argmax.sv` — 3-state FSM, bias adder, 32 class slots (`g` is 3 bits, 26 classes tested)

## Memory (5/5)

- [x] `line_buffer.sv` — 3 rotating rows, 9 taps per clock, runtime width
- [x] `featmap_bram.sv` — ping-pong feature-map store, 2 × 8,192 words
- [x] `weight_bram.sv` — 2 banks × 128 beats × 288 bits
- [x] `desc_ram.sv` — 2 banks × 16 descriptors × 128 bits
- [x] `bias_ram.sv` — 2 banks × 64 words × 128 bits

## IO (5/5)

- [x] `uart_rx.sv` — 8N1, 115200 baud @ 100 MHz, glitch and framing rejection
- [x] `uart_tx.sv` — 8N1 transmitter, `busy` handshake
- [x] `crc32.sv` — reflected CRC-32, one byte per clock
- [x] `model_loader.sv` — frame parser + validation + atomic bank swap
- [x] `img_loader.sv` — IMG1 frame parser, writes the 64×64 map into featmap bank 0

## Top level (0 of 2 done, npu_top partially written)

- [ ] `npu_top.sv` — descriptor sequencer; walk + pool + gap + fc jobs done, conv still a stub
- [ ] `basys3_top.sv` — pins, PLL, 7-seg (empty file)

---

## Frames on the UART (format v1)

| frame | direction | layout | size |
|---|---|---|---:|
| model | host → chip | `AA 55` · 24-B header · 16-B descriptors · 36-B weight beats · 16-B bias words · `5A A5` | 1,708 B (digits) |
| image | host → chip | `"IMG1"` · w:u16 · h:u16 · pixels (w·h) · crc32:u32 | 4,108 B (64×64) |
| result | chip → host | `"RSLT"` · class · … | 20 B (planned, not built) |

- **model** — CRC-32 over the 1,680 payload bytes; `model_loader` writes the *idle* bank and flips `bank`
  only after every check passes. Replies `OK\n` or `ERRn\n` (codes 1..9).
- **image** — CRC-32 over the pixel bytes; `img_loader` writes `featmap_bram` bank 0, one word
  `{24'd0, pixel}` per byte at address = pixel index (4,096 words out of the bank's 8,192), then pulses `img_done`.
  No UART reply — the result frame is the answer.
- **both parsers share `uart_rx`** — `img_loader.busy` masks `model_loader.rx_valid` while an image
  frame is on the wire (a stray `AA 55` in the pixels would otherwise start a fake model frame).

Typical session: model frame → `OK`; image frame → `img_done` → `npu_top` runs → result.
Then repeat the image step for the next digit (no re-load).

### Contract changes since v1 of the plan

- `model_loader` exports `n_layers[7:0]` and `n_classes[7:0]` (latched when the header is accepted,
  reset 0, held across a rejected header) — the sequencer's loop bound and `argmax`'s mask.
- `model_loader` reply handshake gates on `!tx_busy && !tx_send`: `tx_busy` lags one clock behind an
  accepted send, so checking `!tx_busy` alone dropped every odd reply character.
- `img_loader` is a separate block with its own `crc32` instance inside; `err` = 1 dims / 2 CRC /
  3 busy; `busy = state != IDLE`.
- The image always lands in `featmap_bram` **bank 0**; `npu_top` resets its source bank to 0 on `start`.
- Input size ceiling raised from 50×50 to **64×64**: `model_loader` accepts `in_w`/`in_h` ≤ 64, `img_loader`
  `MAX_DIM` 64 with 13-bit pixel counters, `line_buffer` `WMAX` 64 with a 7-bit `W_run`, `pool` `W` 62,
  `featmap_bram` `DEPTH` 8,192 words (16 BRAM36, 8 per bank). Convenient consequence: 64×64 → conv1 62×62 →
  pool1 31×31 → conv2 29×29 → pool2 14×14.

---

## Verification

Every module is simulated with Verilator 5.032

| module | testbench | checks | status |
|---|---|---:|---|
| `mac` | `tb_mac` | 23 | pass |
| `adder_tree` | `tb_adder_tree` | 8 | pass |
| `pe_array` | `tb_pe_array` | 77 | pass |
| `requant` | `tb_requant` | 40 | pass |
| `pool` | `tb_pool` | 29 | pass |
| `argmax` | `tb_argmax` | 30 | pass |
| `gap` | `tb_gap` | 126 | pass |
| `line_buffer` | `tb_line_buffer` | 192,456 + 4,992 | pass |
| `featmap_bram` | `tb_featmap_bram` | 55,340 | pass |
| `weight_bram` | `tb_weight_bram` | 547 | pass |
| `uart_rx` | `tb_uart_rx` | 16 | pass |
| `uart_tx` | `tb_uart_tx` | 17 | pass |
| `crc32` | `tb_crc32` | 12 | pass |
| `desc_ram` | `tb_desc_ram` | 51 | pass |
| `bias_ram` | `tb_bias_ram` | 195 | pass |
| `model_loader` | `tb_model_loader` | 194 | pass |
| `img_loader` | `tb_img_loader` | 8,254 | pass |

All RTL modules are `-Wall` clean under `verilator --lint-only`.

---

## Not started

### RTL

- [ ] `npu_top` — walks the descriptor table, drives conv / pool / gap / fc jobs
- [ ] `basys3_top` — PLL, UART pins, 7-seg output, debounce

### Verification

- [ ] Full-network simulation: frame in over UART → digit out

### Synthesis

- [ ] Confirm RAM inference (`ram_style` attributes added, not yet checked)
- [ ] `synth_design` on each module, then the whole design
- [ ] Timing closure at 100 MHz
- [ ] Resource check: expect 16 BRAM36 for feature maps (2 × 8,192 words at 32 b), 8 for weights

### Host / training side

- [ ] `training/export_model.py` — PyTorch → INT8 → frame bytes
- [ ] `host/send_model.py` — frame the payload, stream over serial, check the reply
- [ ] `vectors/` — golden input images and expected class per model
- [ ] `golden/` — per-layer reference activations for bit-exact checking

### Documentation

- [ ] `docs/DECISIONS.md` — ADR-007 (ping-pong banks, packed addressing)
- [ ] `docs/DECISIONS.md` — ADR-008 (all three memories banked, one flip)
