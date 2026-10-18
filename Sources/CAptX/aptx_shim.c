// HiResBuddy: drives FFmpeg's aptX HD encoder (aptxenc.c, compiled into this unit unchanged) without libavcodec.
// aptx_encode_init / aptx_encode_frame / aptx_close are FFmpeg's own; this file only supplies the context and
// turns interleaved input into the planar frame FFmpeg's encoder reads.
#include <stdlib.h>
#include <string.h>

#include "aptx_shim.h"
#include "aptxenc.c"

enum { kChunkFrames = 1024 };   // FFmpeg's default aptX frame_size

struct aptx_ctx {
    AVCodec codec;
    AVCodecInternal internal;
    AVCodecContext avctx;
    AptXEncContext priv;
    int sample_rate;
    int32_t planar[NB_CHANNELS][kChunkFrames];
};

aptx_ctx *aptx_hd_encoder_create(int sample_rate) {
    if (sample_rate != 44100 && sample_rate != 48000) return NULL;
    aptx_ctx *ctx = calloc(1, sizeof *ctx);
    if (!ctx) return NULL;
    ctx->sample_rate = sample_rate;
    ctx->codec.id = AV_CODEC_ID_APTX_HD;
    ctx->avctx.codec = &ctx->codec;
    ctx->avctx.priv_data = &ctx->priv;
    ctx->avctx.ch_layout.nb_channels = 2;
    ctx->avctx.internal = &ctx->internal;
    if (aptx_encode_init(&ctx->avctx) < 0) {
        free(ctx);
        return NULL;
    }
    return ctx;
}

void aptx_hd_encoder_destroy(aptx_ctx *ctx) {
    if (!ctx) return;
    aptx_close(&ctx->avctx);
    free(ctx);
}

int aptx_hd_encode_block(aptx_ctx *ctx, const int32_t *in, int frames, uint8_t *out, int out_cap) {
    if (!ctx || !in || !out || frames <= 0 || frames % 4) return -1;
    const int block = ctx->priv.common.block_size;   // 6 for aptX HD
    if ((int64_t)frames / 4 * block > out_cap) return -1;
    int written = 0;
    for (int done = 0; done < frames;) {
        int n = frames - done < kChunkFrames ? frames - done : kChunkFrames;
        for (int i = 0; i < n; i++) {
            ctx->planar[LEFT][i] = in[2 * (done + i)];
            ctx->planar[RIGHT][i] = in[2 * (done + i) + 1];
        }
        AVFrame frame = { .nb_samples = n };
        frame.data[LEFT] = (uint8_t *)ctx->planar[LEFT];
        frame.data[RIGHT] = (uint8_t *)ctx->planar[RIGHT];
        AVPacket pkt = { .data = out + written, .size = out_cap - written };
        int got = 0;
        if (aptx_encode_frame(&ctx->avctx, &pkt, &frame, &got) < 0 || !got) return -1;
        written += pkt.size;
        done += n;
    }
    return written;
}
