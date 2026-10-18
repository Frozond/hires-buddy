// libFuzzer target: the aptX HD shim (Sources/CAptX/aptx_shim.c) and FFmpeg's encoder under it
// (third_party/ffmpeg-aptx). Arbitrary frame counts, output capacities and sample values, several blocks per
// encoder so the codec state carries over. Built by scripts/fuzz.sh.
//
// Input: byte 0 bit 0 picks 44.1/48 kHz (bit 1: try a rejected rate too). Then blocks of
//   [frames: int16 LE][out_cap: uint16 LE][samples...]
// frames may be negative, zero or not a multiple of 4 (the shim must refuse those); when positive the harness
// hands over exactly frames*2 samples (the fuzzer's bytes, repeated), and an output buffer of exactly out_cap bytes,
// so any write past either is an ASan report.
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "aptx_shim.h"

static int16_t rd16(const uint8_t *p) { return (int16_t)(p[0] | p[1] << 8); }

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    if (size < 1) return 0;
    if (data[0] & 2) {
        aptx_ctx *bad = aptx_hd_encoder_create(data[0] & 4 ? 96000 : 0);
        if (bad) abort();                              // only 44.1/48 kHz are accepted
    }
    aptx_ctx *ctx = aptx_hd_encoder_create(data[0] & 1 ? 48000 : 44100);
    if (!ctx) abort();
    size_t i = 1;
    for (int blocks = 0; blocks < 8 && i + 4 <= size; blocks++) {
        int frames = rd16(data + i);
        int out_cap = (uint16_t)rd16(data + i + 2);
        i += 4;
        size_t avail = size - i;
        int nin = frames > 0 ? frames * 2 : 1;
        int32_t *in = malloc((size_t)nin * sizeof *in);
        size_t words = avail / 4;
        for (int k = 0; k < nin; k++) {
            int32_t v = 0;
            if (words) memcpy(&v, data + i + ((size_t)k % words) * 4, 4);
            in[k] = v;
        }
        i += avail < (size_t)nin * 4 ? avail : (size_t)nin * 4;
        uint8_t *out = malloc(out_cap ? (size_t)out_cap : 1);
        int r = aptx_hd_encode_block(ctx, in, frames, out, out_cap);
        int ok = frames > 0 && frames % 4 == 0 && frames / 4 * 6 <= out_cap;
        if (ok ? r != frames / 4 * 6 : r != -1) abort();   // the documented contract
        aptx_hd_encode_block(ctx, NULL, frames, out, out_cap);
        aptx_hd_encode_block(NULL, in, frames, out, out_cap);
        free(out);
        free(in);
    }
    aptx_hd_encoder_destroy(ctx);
    aptx_hd_encoder_destroy(NULL);
    return 0;
}
