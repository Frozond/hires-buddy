// HiResBuddy's C API over FFmpeg's aptX HD encoder (third_party/ffmpeg-aptx, LGPL-2.1+).
#ifndef HIRESBUDDY_APTX_SHIM_H
#define HIRESBUDDY_APTX_SHIM_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct aptx_ctx aptx_ctx;

/// aptX HD encoder state for one stereo stream. sample_rate: 44100 or 48000 (the A2DP aptX HD rates); NULL for
/// any other rate or when out of memory. The codec itself does not depend on the rate.
aptx_ctx *aptx_hd_encoder_create(int sample_rate);
void aptx_hd_encoder_destroy(aptx_ctx *ctx);

/// Encodes `frames` stereo frames (a positive multiple of 4) of interleaved L/R samples; each sample is a 24-bit
/// value left-justified in an int32 (FFmpeg's S32: the low 8 bits are ignored). Every 4 frames produce one 6-byte
/// codeword (big-endian 24-bit L codeword, then R). Returns the bytes written (frames / 4 * 6), or -1 when
/// `frames` is not a positive multiple of 4, `out_cap` is too small, or an argument is NULL.
int aptx_hd_encode_block(aptx_ctx *ctx, const int32_t *lr_interleaved_s24_in_s32, int frames, uint8_t *out,
                         int out_cap);

#ifdef __cplusplus
}
#endif

#endif
