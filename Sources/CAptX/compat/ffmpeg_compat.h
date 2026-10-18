/*
 * HiResBuddy: third_party/ffmpeg-aptx holds aptx.c, aptx.h, aptxenc.c from FFmpeg master at
 * eceaa54a3880dad139edb4e3bfe9c548246558cb (2026-10-18), unmodified. Its output matched the FFmpeg 8.1 CLI
 * (-c:a aptx_hd) byte for byte on the test vector in Tests/AptXEncoderTests.
 *
 * This header is the minimal slice of libavutil/libavcodec that FFmpeg's aptx.c, aptx.h and aptxenc.c use, so those
 * files compile unchanged outside FFmpeg. The headers next to this one carry the names the FFmpeg sources
 * include and only include this file. Definitions follow libavutil/common.h, intreadwrite.h, mathops.h and
 * avcodec.h (generic C versions); the encoder plumbing (frame queue, packet buffer) is reduced to what
 * aptx_encode_frame() needs when driven by aptx_shim.c.
 */
#ifndef HIRESBUDDY_FFMPEG_COMPAT_H
#define HIRESBUDDY_FFMPEG_COMPAT_H

#include <errno.h>
#include <limits.h>
#include <stddef.h>
#include <stdint.h>

/* config_components.h: the FFCodec registrations at the end of aptxenc.c are not built. */
#define CONFIG_APTX_ENCODER 0
#define CONFIG_APTX_HD_ENCODER 0

/* libavutil/attributes.h */
#define av_always_inline inline __attribute__((always_inline))
#define av_cold __attribute__((cold))
#define av_const __attribute__((const))

/* libavutil/macros.h, common.h */
#define FFABS(a) ((a) >= 0 ? (a) : (-(a)))
#define FFMIN(a, b) ((a) > (b) ? (b) : (a))
#define FFDIFFSIGN(x, y) (((x) > (y)) - ((x) < (y)))
#define FF_ARRAY_ELEMS(a) (sizeof(a) / sizeof((a)[0]))
#define FF_SIGNBIT(x) ((x) >> (CHAR_BIT * sizeof(x) - 1))

static av_always_inline av_const int av_clip(int a, int amin, int amax) {
    if (a < amin) return amin;
    if (a > amax) return amax;
    return a;
}

/* Clip a signed integer into the -(2^p),(2^p-1) range. */
static av_always_inline av_const int av_clip_intp2(int a, int p) {
    if (((unsigned)a + (1U << p)) & ~((2U << p) - 1))
        return (a >> 31) ^ ((1 << p) - 1);
    return a;
}

/* libavcodec/mathops.h */
#define MUL64(a, b) ((int64_t)(a) * (int64_t)(b))
#define MULH(a, b) ((int)(((int64_t)(a) * (int64_t)(b)) >> 32))

/* libavutil/intreadwrite.h */
#define AV_WB16(p, v) do { uint16_t d_ = (uint16_t)(v); ((uint8_t *)(p))[0] = (uint8_t)(d_ >> 8); \
                           ((uint8_t *)(p))[1] = (uint8_t)d_; } while (0)
#define AV_WB24(p, v) do { uint32_t d_ = (uint32_t)(v); ((uint8_t *)(p))[0] = (uint8_t)(d_ >> 16); \
                           ((uint8_t *)(p))[1] = (uint8_t)(d_ >> 8); ((uint8_t *)(p))[2] = (uint8_t)d_; } while (0)
#define AV_RN32A(p) (*(const uint32_t *)(const void *)(p))

/* libavutil/error.h */
#define AVERROR(e) (-(e))
#define AVERROR_INVALIDDATA (-0x41444e49)

/* libavcodec/codec_id.h, codec.h, avcodec.h, internal.h — only the fields aptx touches. */
enum AVCodecID { AV_CODEC_ID_APTX = 0x15832, AV_CODEC_ID_APTX_HD };

typedef struct AVCodec { enum AVCodecID id; } AVCodec;
typedef struct AVChannelLayout { int nb_channels; } AVChannelLayout;
typedef struct AVCodecInternal { int pad_samples; } AVCodecInternal;

typedef struct AVCodecContext {
    const AVCodec *codec;
    void *priv_data;
    AVChannelLayout ch_layout;
    int frame_size;
    AVCodecInternal *internal;
} AVCodecContext;

typedef struct AVFrame {
    uint8_t *data[8];   /* planar: data[channel] */
    int nb_samples;
} AVFrame;

typedef struct AVPacket {
    uint8_t *data;
    int size;
} AVPacket;

/* libavcodec/audio_frame_queue.h: timestamps only, which a raw codeword stream does not carry. */
typedef struct AudioFrameQueue { int unused; } AudioFrameQueue;
static inline void ff_af_queue_init(AVCodecContext *avctx, AudioFrameQueue *afq) { (void)avctx; (void)afq; }
static inline void ff_af_queue_close(AudioFrameQueue *afq) { (void)afq; }
static inline int ff_af_queue_add(AudioFrameQueue *afq, const AVFrame *f) { (void)afq; (void)f; return 0; }
static inline int ff_af_queue_remove(AudioFrameQueue *afq, int nb_samples, AVPacket *pkt) {
    (void)afq; (void)nb_samples; (void)pkt;
    return 0;
}

/* libavcodec/encode.h: the caller points avpkt->data/size at its own buffer beforehand. */
static inline int ff_get_encode_buffer(AVCodecContext *avctx, AVPacket *avpkt, int64_t size, int flags) {
    (void)avctx; (void)flags;
    if (size < 0 || size > avpkt->size) return AVERROR(EINVAL);
    avpkt->size = (int)size;
    return 0;
}

#endif
