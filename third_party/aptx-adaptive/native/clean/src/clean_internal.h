/* Internal interfaces of the clean-room encoder.
 *
 * Mirrors the module tree of the former Rust aptx-adaptive module tree: arith, bits, quant, predict,
 * analysis, tables, alloc, pack, packetiser, codec (Params/Variant/Descriptor/Engine),
 * frame, stream and lib.
 */
#ifndef CLEAN_INTERNAL_H
#define CLEAN_INTERNAL_H

#include <stddef.h>
#include <stdint.h>
#include "safec.h"

#include "aptx_clean.h"
#include "clean_tables.h"

#define CLEAN_CHANNELS 2
#define CLEAN_MAX_SUBBANDS 8
#define CLEAN_MAX_WIDTH (CLEAN_MAX_SUBBANDS * CLEAN_CHANNELS)

#define CLEAN_HEADER_BYTES 3
#define CLEAN_MAX_PACKET 1032
#define CLEAN_MAX_FRAME_BYTES (32 * 16 * 56 / 8 + 64)
#define CLEAN_MAX_FRAME_BLOCKS 64
#define CLEAN_WINDOW_SLACK 64
#define CLEAN_MIN_WINDOW 12

/* ---------------------------------------------------------------- arith.c */
int32_t clean_sat24(int64_t v);
int32_t clean_sat32(int64_t v);
int64_t clean_sat64(__int128 v);
int32_t clean_add(int32_t a, int32_t b);
int32_t clean_sub(int32_t a, int32_t b);
int64_t clean_cr(int64_t v, unsigned n);
int32_t clean_cr32(int32_t v, unsigned n);
int32_t clean_r23(int64_t v);
int32_t clean_r64(__int128 v);
int32_t clean_sext24(int32_t v);

/* ---------------------------------------------------------------- bits.c */
/* The writer keeps only the cursor; the caller-owned output buffer is passed to
 * every call, so no borrow is stored in the struct. */
struct clean_bitwriter {
	size_t cap;
	size_t len;	/* whole bytes written */
	uint32_t used;	/* bits used in the last byte */
};

void clean_bw_init(struct clean_bitwriter *w, size_t cap);
void clean_bw_put(struct clean_bitwriter *w, uint8_t *__counted_by(cap) buf,
		size_t cap, uint32_t value, unsigned n);
void clean_bw_code(struct clean_bitwriter *w, uint8_t *__counted_by(cap) buf,
		size_t cap, const struct clean_code *c);
void clean_bw_clear(struct clean_bitwriter *w);
void clean_bw_exp_golomb(struct clean_bitwriter *w, uint8_t *__counted_by(cap) buf,
		size_t cap, uint32_t n);
void clean_bw_bytes(struct clean_bitwriter *w, uint8_t *__counted_by(cap) buf,
		size_t cap, const uint8_t *__counted_by(n) b, size_t n);
size_t clean_bw_bit_len(const struct clean_bitwriter *w);

/* --------------------------------------------------------------- quant.c */
struct clean_band {
	int32_t step;
	int32_t ld;
	int32_t dith;
	int32_t r;
};

enum clean_mode_kind { CLEAN_MODE_NORMAL, CLEAN_MODE_LOW_POWER };

struct clean_mode {
	enum clean_mode_kind kind;
	int32_t carry;
	int top;
};

void clean_band_reset(struct clean_band *b);
void clean_band_quantise(struct clean_band *b, int32_t x, int32_t p, uint8_t bits,
		struct clean_mode *mode, int32_t *q, int32_t *recon);
void clean_dither(int32_t *seed, int32_t q0, int32_t q1,
		struct clean_band *__counted_by(nbands) bands, size_t nbands);

/* ------------------------------------------------------------- predict.c */
#define CLEAN_MAX_TAPS 24

struct clean_predictor {
	int32_t s0, s1, a1, a2;
	size_t taps;
	int32_t b[CLEAN_MAX_TAPS];
	int32_t hist[CLEAN_MAX_TAPS];
	int32_t y1, z;
	int32_t pr;
};

void clean_predictor_init(struct clean_predictor *p, size_t taps);
int32_t clean_predictor_run(struct clean_predictor *p, int32_t x);

/* ------------------------------------------------------------ analysis.c */
/* `coef` names one of the const prototype arrays in clean_tables.c and `n` is
 * its element count, so the pair is a static slice. */
struct clean_qmf2 {
	const int32_t *_Static __counted_by(n) coef;
	size_t n;
	int32_t a[16];
	int32_t b[16];
};

struct clean_tree4 {
	struct clean_qmf2 outer, low, high;
};

/* `proto` is CLEAN_PROTO_256 or CLEAN_PROTO_128, `taps` its element count. */
struct clean_cosine8 {
	const int32_t *_Static __counted_by(taps) proto;
	size_t taps;
	int32_t hist[256];
};

enum clean_analysis_kind { CLEAN_ANALYSIS_TREE4, CLEAN_ANALYSIS_COSINE8 };

/* Only one member is active at a time, selected by `kind`.  Safe C rejects a
 * union that holds owned pointers, so both are kept as plain fields. */
struct clean_analysis {
	enum clean_analysis_kind kind;
	struct clean_tree4 tree4;
	struct clean_cosine8 cosine8;
};

void clean_tree4_init(struct clean_tree4 *f, int taps12);
void clean_tree4_block(struct clean_tree4 *f, const int32_t *__counted_by(4) s,
		int32_t *__counted_by(4) out);
void clean_cosine8_init(struct clean_cosine8 *f, int short_proto);
void clean_cosine8_block(struct clean_cosine8 *f, const int32_t *__counted_by(8) s,
		int32_t *__counted_by(8) out);
void clean_analysis_init(struct clean_analysis *a, int subbands, int low_power,
		int short_proto);
void clean_analysis_block(struct clean_analysis *a, const int32_t *__counted_by(8) s,
		int32_t *__counted_by(8) out);

/* -------------------------------------------------------------- codec.c */
enum clean_variant { CLEAN_CFG0, CLEAN_CFG1, CLEAN_CFG3, CLEAN_CFG4 };

struct clean_params {
	enum clean_variant variant;
	uint32_t sample_rate;
};

struct clean_params clean_params_make(enum clean_variant variant, uint32_t sample_rate);
size_t clean_params_subbands(struct clean_params p);
size_t clean_params_width(struct clean_params p);
int clean_params_low_power(struct clean_params p);
int clean_params_escapes(struct clean_params p);
int clean_params_digital_black(struct clean_params p);
uint8_t clean_params_frame_type(struct clean_params p);
uint32_t clean_params_alloc_header(struct clean_params p);
const size_t *_Static clean_params_taps(struct clean_params p);

struct clean_channel {
	struct clean_analysis analysis;
	struct clean_band bands[CLEAN_MAX_SUBBANDS];
	struct clean_predictor predictors[CLEAN_MAX_SUBBANDS];
	int predictors_on[CLEAN_MAX_SUBBANDS];
	int32_t seed;
};

struct clean_engine {
	struct clean_params params;
	struct clean_channel channels[CLEAN_CHANNELS];
};

void clean_engine_init(struct clean_engine *e, struct clean_params params);
struct clean_params clean_engine_params(const struct clean_engine *e);
/* `pcm` holds width() interleaved samples and `x` width() subband values; both
 * are at most CLEAN_MAX_WIDTH, which is what the callers' frame buffers hold. */
void clean_engine_analyse(struct clean_engine *e,
		const int32_t *__counted_by(CLEAN_MAX_WIDTH) pcm,
		int32_t *__counted_by(CLEAN_MAX_WIDTH) x);
void clean_engine_code(struct clean_engine *e,
		const int32_t *__counted_by(CLEAN_MAX_WIDTH) x,
		const uint8_t *__counted_by(CLEAN_MAX_WIDTH) bits,
		int32_t *__counted_by(CLEAN_MAX_WIDTH) q,
		int32_t *__counted_by(CLEAN_MAX_WIDTH) recon);

/* -------------------------------------------------------------- alloc.c */
void clean_bitrate_range(struct clean_params params, uint32_t *lo, uint32_t *hi);
uint32_t clean_pool(struct clean_params params, uint32_t target);
/* `x` is `x_len` subband values and `out` receives width() allocations. */
uint32_t clean_allocate(struct clean_params params, uint32_t target, uint32_t nominal,
		const int32_t *__counted_by(x_len) x, size_t x_len,
		uint8_t *__counted_by(CLEAN_MAX_WIDTH) out);

/* --------------------------------------------------------------- pack.c */
struct clean_packer {
	struct clean_params params;
	size_t packet_len;
	uint8_t carry[CLEAN_MAX_PACKET + CLEAN_MAX_FRAME_BYTES];
	size_t carry_len;
	uint8_t payload_buf[2 * CLEAN_MAX_PACKET + CLEAN_MAX_FRAME_BYTES];
	struct clean_bitwriter payload;
	uint8_t prev[CLEAN_MAX_WIDTH];
	int have_prev;
	int open;
};

void clean_packer_init(struct clean_packer *p, struct clean_params params, size_t packet_len);
void clean_packer_reset(struct clean_packer *p, struct clean_params params, size_t packet_len);
void clean_packer_begin(struct clean_packer *p);
int clean_packer_is_open(const struct clean_packer *p);
size_t clean_packer_bit_len(const struct clean_packer *p);
void clean_packer_push_frame(struct clean_packer *p, const uint8_t *__counted_by(CLEAN_MAX_WIDTH) bits,
		const int32_t *__counted_by(ncodes) codes, size_t ncodes);
size_t clean_packer_finish(struct clean_packer *p, uint8_t *__counted_by(CLEAN_MAX_PACKET) out);
size_t clean_packer_packet_len(const struct clean_packer *p);
size_t clean_packer_carry_len(const struct clean_packer *p);

/* --------------------------------------------------------- packetiser.c */
struct clean_rate {
	uint32_t nominal, target, a, ap, bq, bp;
};

struct clean_packetiser {
	struct clean_engine engine;
	struct clean_packer packer;
	int32_t frame[CLEAN_MAX_FRAME_BLOCKS * CLEAN_MAX_WIDTH];
	size_t frame_len;
	int32_t codes[CLEAN_MAX_FRAME_BLOCKS * CLEAN_MAX_WIDTH];
	size_t codes_len;
	int64_t pad_hist, pad1, pad2;
	int has_pending_pad;
	int64_t pending_pad;
	int64_t ov_hist, ov_prev;
	uint32_t p_est;
	struct clean_rate rate;
	size_t carry_in;
	size_t packet_blocks;
};

void clean_packetiser_init(struct clean_packetiser *p, struct clean_params params,
		size_t packet_len, uint32_t bitrate);
void clean_packetiser_reset(struct clean_packetiser *p, struct clean_params params,
		size_t packet_len, uint32_t bitrate);
size_t clean_packetiser_packet_len(const struct clean_packetiser *p);
void clean_packetiser_set_bitrate(struct clean_packetiser *p, uint32_t bitrate);
void clean_packetiser_encode(struct clean_packetiser *p, const int32_t *__counted_by(pcm_len) pcm,
		size_t pcm_len, uint8_t *__counted_by(CLEAN_MAX_PACKET) out,
		size_t *consumed, size_t *written);
size_t clean_packetiser_flush(struct clean_packetiser *p, uint8_t *__counted_by(CLEAN_MAX_PACKET) out);

/* -------------------------------------------------------------- tables.c */
struct clean_link {
	int qhs, twm, rate_96k, enhanced_ll;
};

size_t clean_table_index(enum aptx_profile profile, enum aptx_level level,
		struct clean_link link);
int clean_table_row(enum aptx_profile profile, size_t index, uint8_t quality,
		struct aptx_row *row);
struct aptx_row clean_row_fit(struct aptx_row row, enum aptx_profile profile, size_t budget);
size_t clean_row_interleaved(const struct aptx_row *row, uint32_t rate, uint32_t channels);
int clean_min_bitrate(struct aptx_config cfg, uint32_t *out);
int clean_delay_frames(struct aptx_config cfg, uint32_t *out);

/* lib.rs helpers */
int clean_params_from_config(struct aptx_config cfg, struct clean_params *out);

/* encoder internals shared with stream.c */
int clean_encoder_reset(struct aptx_encoder *e, struct aptx_config cfg, uint32_t bitrate,
		size_t packet_len);

#endif
