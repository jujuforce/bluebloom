/* Steady-state allocation audit for the clean-room encoder API.
 *
 * The clean API (aptx_clean.h) allocates when handles are constructed
 * (aptx_encoder_new, aptx_stream_new) and must be silent afterwards:
 * aptx_encoder_prepare/reset/encode_packet/flush/set_bitrate and the
 * aptx_stream_* packet loop run on the buffers embedded in the handles.
 * This test pins that property by counting malloc/calloc/realloc/free
 * calls through linker wrapping (-Wl,--wrap=..., applied by no_alloc.sh).
 * A non-NULL free counts too: a steady-state path may neither allocate
 * nor release.
 *
 * Run with: bash native/clean/tests/no_alloc.sh
 */
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "aptx_clean.h"

/* ---------------------------------------------------------------- counter */

extern void *__real_malloc(size_t size);
extern void *__real_calloc(size_t n, size_t size);
extern void *__real_realloc(void *ptr, size_t size);
extern void __real_free(void *ptr);

static long g_allocs;
static int fails;

void *__wrap_malloc(size_t size)
{
	g_allocs++;
	return __real_malloc(size);
}

void *__wrap_calloc(size_t n, size_t size)
{
	g_allocs++;
	return __real_calloc(n, size);
}

void *__wrap_realloc(void *ptr, size_t size)
{
	g_allocs++;
	return __real_realloc(ptr, size);
}

void __wrap_free(void *ptr)
{
	if (ptr)
		g_allocs++;
	__real_free(ptr);
}

#define CHECK(cond) do { \
	if (!(cond)) { \
		fprintf(stderr, "  %s:%d: %s\n", __FILE__, __LINE__, #cond); \
		fails++; \
	} \
} while (0)

#define CHECK_EQ(got, want) do { \
	long long g_ = (long long)(got), w_ = (long long)(want); \
	if (g_ != w_) { \
		fprintf(stderr, "  %s:%d: %s = %lld, want %lld\n", \
			__FILE__, __LINE__, #got, g_, w_); \
		fails++; \
	} \
} while (0)

static void alloc_reset(void)
{
	g_allocs = 0;
}

static void expect_zero(const char *what)
{
	if (g_allocs != 0) {
		fprintf(stderr, "  %s: %ld steady-state allocation(s)\n",
			what, g_allocs);
		fails++;
	} else {
		printf("  ok   %s\n", what);
	}
}

/* --------------------------------------------------------------- signals */

static uint32_t lcg(uint32_t s)
{
	return s * 1664525u + 1013904223u;
}

static void fill_noise(int32_t *pcm, size_t n)
{
	uint32_t s = 1;

	for (size_t i = 0; i < n; i++) {
		s = lcg(s);
		pcm[i] = (int32_t)s >> 8;
	}
}

/* ---------------------------------------------------------------- configs */

static const struct aptx_config HQ44 = { APTX_PROFILE_HQ, 44100, 2, APTX_LEVEL_R1 };
static const struct aptx_config HQ48 = { APTX_PROFILE_HQ, 48000, 2, APTX_LEVEL_R1 };
static const struct aptx_config HQ44R2 = { APTX_PROFILE_HQ, 44100, 2, APTX_LEVEL_R2 };
static const struct aptx_config HQ48R2 = { APTX_PROFILE_HQ, 48000, 2, APTX_LEVEL_R2 };
static const struct aptx_config HQ88 = { APTX_PROFILE_HQ, 88200, 2, APTX_LEVEL_R1 };
static const struct aptx_config HQ96R2 = { APTX_PROFILE_HQ, 96000, 2, APTX_LEVEL_R2 };
static const struct aptx_config LL44 = { APTX_PROFILE_LL, 44100, 2, APTX_LEVEL_R1 };
static const struct aptx_config LL48 = { APTX_PROFILE_LL, 48000, 2, APTX_LEVEL_R1 };
static const struct aptx_config LL44R2 = { APTX_PROFILE_LL, 44100, 2, APTX_LEVEL_R2 };
static const struct aptx_config LL48R2 = { APTX_PROFILE_LL, 48000, 2, APTX_LEVEL_R2 };

/* -------------------------------------------------------------- control */

/* The wrapper must be live, or every zero below is vacuous: construction
 * allocates, so a count of zero here means --wrap did not apply. */
static void construction_allocates(void)
{
	struct aptx_encoder *e;
	struct aptx_stream *s;
	int before = fails;

	alloc_reset();
	e = aptx_encoder_new(HQ48, 364000);
	CHECK(e != NULL);
	aptx_encoder_free(e);
	CHECK(g_allocs > 0);

	alloc_reset();
	s = aptx_stream_new(HQ48, aptx_packet_budget(895));
	CHECK(s != NULL);
	aptx_stream_free(s);
	CHECK(g_allocs > 0);

	if (fails == before)
		printf("  ok   construction allocates (wrapper is live)\n");
}

/* ---------------------------------------------------------------- tables */

static void tables_helpers_are_pure(void)
{
	static const uint32_t rates[] = { 44100, 48000, 88200, 96000 };
	static const uint32_t bad[] = { 8000, 32000, 192000 };
	static const enum aptx_profile profiles[] = { APTX_PROFILE_HQ, APTX_PROFILE_LL };
	static const enum aptx_level levels[] = { APTX_LEVEL_R1, APTX_LEVEL_R2 };
	struct aptx_link link = { 0, 0, 0, 0 };
	size_t budget = aptx_packet_budget(895);
	struct aptx_row row;
	uint32_t v;
	size_t need;

	alloc_reset();
	for (size_t p = 0; p < 2; p++)
		for (size_t l = 0; l < 2; l++)
			for (size_t r = 0; r < 4; r++) {
				struct aptx_config cfg = { profiles[p], rates[r], 2, levels[l] };

				/* unsupported combinations (LL at 88.2/96 kHz)
				 * return APTX_ERR_UNSUPPORTED; the rest fill row */
				(void)aptx_table_row_for(cfg, budget, &row);
				(void)aptx_table_row_at_level(cfg, budget, 4, &row);
				(void)aptx_min_bitrate(cfg, &v);
				(void)aptx_delay_frames(cfg, &v);
				(void)aptx_min_packet_bytes(cfg, 14, &need);
			}
	(void)aptx_capped_bitrate(budget, 14);
	(void)aptx_table_index(APTX_PROFILE_HQ, APTX_LEVEL_R1, link);
	(void)aptx_table_index(APTX_PROFILE_LL, APTX_LEVEL_R2, link);
	(void)aptx_table_row(APTX_PROFILE_HQ, 0, 3, &row);
	(void)aptx_table_row(APTX_PROFILE_LL, 6, 7, &row);
	/* rejection paths allocate nothing either */
	for (size_t i = 0; i < 3; i++) {
		struct aptx_config cfg = { APTX_PROFILE_HQ, bad[i], 2, APTX_LEVEL_R1 };

		CHECK_EQ(aptx_table_row_for(cfg, budget, &row), APTX_ERR_UNSUPPORTED);
		CHECK_EQ(aptx_min_bitrate(cfg, &v), APTX_ERR_UNSUPPORTED);
		CHECK_EQ(aptx_delay_frames(cfg, &v), APTX_ERR_UNSUPPORTED);
		CHECK_EQ(aptx_min_packet_bytes(cfg, 14, &need), APTX_ERR_UNSUPPORTED);
	}
	expect_zero("table helpers");
}

/* ----------------------------------------------------------------- frame */

static void frame_swap_is_pure(void)
{
	static uint8_t a[300], b[300];
	uint32_t s = 1;

	for (size_t i = 0; i < sizeof(a); i++) {
		s = lcg(s);
		a[i] = (uint8_t)s;
	}
	alloc_reset();
	aptx_frame_swap16(a, b, 256);
	aptx_frame_swap16(a, b, 257);
	aptx_frame_swap16(a, b, 0);
	expect_zero("frame_swap16");
}

/* ---------------------------------------------------- unsupported configs */

static void unsupported_rejection_is_pure(void)
{
	static const uint32_t bad[] = { 8000, 32000, 176400, 192000 };
	struct aptx_config cfg;
	struct aptx_encoder *e;

	alloc_reset();
	for (size_t i = 0; i < 4; i++) {
		cfg = HQ48;
		cfg.sample_rate = bad[i];
		e = aptx_encoder_new(cfg, 364000);
		CHECK(e == NULL);
	}
	cfg = HQ48;
	cfg.channels = 1;
	CHECK(aptx_encoder_new(cfg, 364000) == NULL);
	CHECK(aptx_encoder_new(HQ48, 0) == NULL);
	cfg = LL48;
	cfg.sample_rate = 96000;
	CHECK(aptx_encoder_new(cfg, 265000) == NULL);
	expect_zero("unsupported-config rejection");
}

/* --------------------------------------------------------------- encoder */

static void encoder_steady_state(const char *what, struct aptx_config cfg,
		size_t packet_len)
{
	uint8_t window[APTX_CLEAN_MAX_PACKET + APTX_CLEAN_WINDOW_SLACK];
	size_t window_len = packet_len + APTX_CLEAN_WINDOW_SLACK;
	static int32_t pcm[9600];
	struct aptx_encoder *e;
	size_t consumed = 0, written = 0;

	fill_noise(pcm, sizeof(pcm) / sizeof(pcm[0]));

	e = aptx_encoder_new(cfg, 364000);
	CHECK(e != NULL);

	alloc_reset();
	/* prepare inits the packetiser inside the already-owned struct */
	CHECK_EQ(aptx_encoder_prepare(e, packet_len), APTX_OK);
	for (size_t i = 0; i < 64; i++) {
		CHECK_EQ(aptx_encoder_encode_packet(e, pcm, 960, window, window_len,
				&consumed, &written), APTX_OK);
		if (written == 0)
			CHECK_EQ(aptx_encoder_flush(e, window, window_len, &written),
				APTX_OK);
	}
	/* bitrate moves stay silent */
	aptx_encoder_set_bitrate(e, 300000);
	aptx_encoder_set_bitrate(e, 420000);
	/* a reset to the same window re-inits in place */
	CHECK_EQ(aptx_encoder_reset(e, cfg, 364000, packet_len), APTX_OK);
	CHECK_EQ(aptx_encoder_encode_packet(e, pcm, 960, window, window_len,
			&consumed, &written), APTX_OK);
	CHECK_EQ(aptx_encoder_flush(e, window, window_len, &written), APTX_OK);
	expect_zero(what);

	aptx_encoder_free(e);
}

static void encoder_cases(void)
{
	printf("== encoder steady state\n");
	encoder_steady_state("encoder hq r1 44100", HQ44, 656);
	encoder_steady_state("encoder hq r1 48000", HQ48, 656);
	encoder_steady_state("encoder hq r2 44100", HQ44R2, 656);
	encoder_steady_state("encoder hq r2 48000", HQ48R2, 656);
	encoder_steady_state("encoder hq r1 88200", HQ88, 656);
	encoder_steady_state("encoder hq r2 96000", HQ96R2, 656);
	encoder_steady_state("encoder ll r1 44100", LL44, 348);
	encoder_steady_state("encoder ll r1 48000", LL48, 348);
	encoder_steady_state("encoder ll r2 44100", LL44R2, 348);
	encoder_steady_state("encoder ll r2 48000", LL48R2, 348);
}

/* ---------------------------------------------------------------- stream */

static void stream_steady_state(const char *what, struct aptx_config cfg)
{
	size_t budget = aptx_packet_budget(895);
	uint8_t out[APTX_CLEAN_MAX_PACKET];
	static int32_t pcm[9600];
	struct aptx_stream *s;
	size_t written = 0;

	fill_noise(pcm, sizeof(pcm) / sizeof(pcm[0]));

	s = aptx_stream_new(cfg, budget);
	CHECK(s != NULL);

	alloc_reset();
	/* steady state: repeated pushes on the default row */
	for (size_t i = 0; i < 128; i++)
		CHECK_EQ(aptx_stream_push(s, pcm, 960, out, sizeof(out), &written),
			APTX_OK);
	CHECK_EQ(aptx_stream_push(s, NULL, 0, out, sizeof(out), &written), APTX_OK);

	/* a queued level lands at the next packet boundary */
	CHECK(aptx_stream_request_level(s, 4));
	for (size_t i = 0; i < 64 && aptx_stream_level(s) != 4; i++)
		CHECK_EQ(aptx_stream_push(s, pcm, 960, out, sizeof(out), &written),
			APTX_OK);
	CHECK_EQ(aptx_stream_level(s), 4);

	/* immediate application between packets */
	written = 0;
	for (size_t i = 0; i < 128 && written == 0; i++)
		CHECK_EQ(aptx_stream_push(s, pcm, 960, out, sizeof(out), &written),
			APTX_OK);
	CHECK(aptx_stream_request_level(s, 5));
	CHECK_EQ(aptx_stream_apply_level_now(s), 1);
	CHECK_EQ(aptx_stream_level(s), 5);

	/* reset to the live row, move the budget, keep pushing */
	CHECK_EQ(aptx_stream_reset(s, cfg, aptx_stream_row(s)), APTX_OK);
	aptx_stream_set_budget(s, 600);
	aptx_stream_hold_level(s, 1);
	aptx_stream_hold_level(s, 0);
	aptx_stream_set_map_level_1(s, 0);
	for (size_t i = 0; i < 32; i++)
		CHECK_EQ(aptx_stream_push(s, pcm, 960, out, sizeof(out), &written),
			APTX_OK);
	expect_zero(what);

	aptx_stream_free(s);
}

static void stream_cases(void)
{
	printf("== stream steady state\n");
	stream_steady_state("stream hq r1 44100", HQ44);
	stream_steady_state("stream hq r1 48000", HQ48);
	stream_steady_state("stream hq r2 44100", HQ44R2);
	stream_steady_state("stream hq r2 48000", HQ48R2);
	stream_steady_state("stream hq r1 88200", HQ88);
	stream_steady_state("stream hq r2 96000", HQ96R2);
	stream_steady_state("stream ll r1 44100", LL44);
	stream_steady_state("stream ll r1 48000", LL48);
	stream_steady_state("stream ll r2 44100", LL44R2);
	stream_steady_state("stream ll r2 48000", LL48R2);
}

int main(void)
{
	printf("== clean no_alloc\n");
	construction_allocates();
	tables_helpers_are_pure();
	frame_swap_is_pure();
	unsupported_rejection_is_pure();
	encoder_cases();
	stream_cases();
	if (fails) {
		fprintf(stderr, "no_alloc: %d failure(s)\n", fails);
		return 1;
	}
	printf("no_alloc: ok\n");
	return 0;
}
