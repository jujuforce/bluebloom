/* Clean-room aptX Adaptive encoder (R1/R2, configs 0/1/3/4).
 *
 * C port of the former Rust aptx-adaptive crate.  Mirrors the Rust public API:
 * Config, Encoder, Stream, Row and the table helpers.
 */
#ifndef APTX_CLEAN_H
#define APTX_CLEAN_H

#include <stddef.h>
#include <stdint.h>
#include "safec.h"

#ifdef __cplusplus
extern "C" {
#endif

#define APTX_CLEAN_MAX_PACKET 1032
#define APTX_CLEAN_WINDOW_SLACK 64
#define APTX_CLEAN_MAX_WIDTH 16
#define APTX_CLEAN_MAX_SUBBANDS 8
#define APTX_CLEAN_CHANNELS 2

enum aptx_profile { APTX_PROFILE_HQ = 0, APTX_PROFILE_LL = 1 };
enum aptx_level { APTX_LEVEL_R1 = 0, APTX_LEVEL_R2 = 1 };

struct aptx_config {
	enum aptx_profile profile;
	uint32_t sample_rate;
	uint8_t channels;
	enum aptx_level level;
};

struct aptx_row {
	uint32_t bitrate;
	uint32_t period_ms;
	uint32_t samples_per_channel;
	size_t packet_bytes;
	uint8_t cfg;
};

struct aptx_link { int qhs, twm, rate_96k, enhanced_ll; };

enum {
	APTX_OK = 0,
	APTX_ERR_UNSUPPORTED = -1,
	APTX_ERR_WINDOW = -2,
	APTX_ERR_OUTPUT_SMALL = -3,
	APTX_ERR_PACKET_SMALL = -4,
};

/* tables.rs helpers */
uint32_t aptx_packet_budget(size_t mtu);
uint32_t aptx_capped_bitrate(size_t budget, uint32_t period_ms);
size_t aptx_table_index(enum aptx_profile profile, enum aptx_level level, struct aptx_link link);
int aptx_table_row(enum aptx_profile profile, size_t index, uint8_t quality, struct aptx_row *row);
int aptx_table_row_for(struct aptx_config cfg, size_t budget, struct aptx_row *row);
int aptx_table_row_at_level(struct aptx_config cfg, size_t budget, uint8_t level, struct aptx_row *row);
int aptx_min_bitrate(struct aptx_config cfg, uint32_t *out);
/* returns 1 and sets *frames when the delay is known, 0 when it is not measured */
int aptx_delay_frames(struct aptx_config cfg, uint32_t *frames);
int aptx_min_packet_bytes(struct aptx_config cfg, uint32_t period_ms, size_t *out);

/* encoder */
struct aptx_encoder;
struct aptx_encoder *_Owned _Nullable aptx_encoder_new(struct aptx_config cfg, uint32_t bitrate);
/* config 1 (low-power) is test-only in Rust; kept for the cfg1 stage vector */
struct aptx_encoder *_Owned _Nullable aptx_encoder_new_low_power(struct aptx_config cfg, uint32_t bitrate);
void aptx_encoder_free(struct aptx_encoder *_Owned _Nullable e);
int aptx_encoder_prepare(struct aptx_encoder *e, size_t packet_len);
int aptx_encoder_reset(struct aptx_encoder *e, struct aptx_config cfg, uint32_t bitrate,
		size_t packet_len);
/* pcm is interleaved stereo; window must hold packet_len + APTX_CLEAN_WINDOW_SLACK. */
int aptx_encoder_encode_packet(struct aptx_encoder *e,
		const int32_t *__counted_by(pcm_len) pcm, size_t pcm_len,
		uint8_t *__counted_by(window_len) window, size_t window_len,
		size_t *consumed, size_t *written);
int aptx_encoder_flush(struct aptx_encoder *e,
		uint8_t *__counted_by(window_len) window, size_t window_len,
		size_t *written);
void aptx_encoder_set_bitrate(struct aptx_encoder *e, uint32_t bps);

/* stream: packet pacing, ABR level ladder, HQ<->LL switching */
struct aptx_stream;
struct aptx_stream *_Owned _Nullable aptx_stream_new(struct aptx_config cfg, size_t budget);
void aptx_stream_free(struct aptx_stream *_Owned _Nullable s);
int aptx_stream_reset(struct aptx_stream *s, struct aptx_config cfg, struct aptx_row row);
void aptx_stream_set_budget(struct aptx_stream *s, size_t budget);
size_t aptx_stream_budget(const struct aptx_stream *s);
uint8_t aptx_stream_level(const struct aptx_stream *s);
int aptx_stream_pending_level(const struct aptx_stream *s);
int aptx_stream_level_row(const struct aptx_stream *s, uint8_t level, struct aptx_row *row);
int aptx_stream_request_level(struct aptx_stream *s, uint8_t level);
void aptx_stream_hold_level(struct aptx_stream *s, int hold);
void aptx_stream_set_map_level_1(struct aptx_stream *s, int on);
struct aptx_row aptx_stream_row(const struct aptx_stream *s);
struct aptx_config aptx_stream_config(const struct aptx_stream *s);
size_t aptx_stream_samples_per_packet(const struct aptx_stream *s);
int32_t aptx_stream_deficit(const struct aptx_stream *s);
/* out must hold at least row.packet_bytes; *written is 0 when no packet is due. */
int aptx_stream_push(struct aptx_stream *s, const int32_t *pcm, size_t pcm_len,
		uint8_t *out, size_t out_len, size_t *written);
int aptx_stream_apply_level_now(struct aptx_stream *s);

/* frame.rs */
void aptx_frame_swap16(const uint8_t *__counted_by(len) src,
		uint8_t *__counted_by(len) dst, size_t len);

#ifdef __cplusplus
}
#endif

#endif
