/* Per-packet loop (spec a2dp-integration.md §5) around the encoder core. */
#include <stdlib.h>
#include <string.h>

#include "clean_internal.h"

#define DEFICIT_LIMIT 96
#define PCM_CAPACITY (4 * 2 * 3840)

struct aptx_stream {
	struct aptx_encoder *_Owned _Nullable core;
	struct aptx_config config;
	struct aptx_row row;
	size_t samples_per_packet;
	int32_t *_Owned _Nullable __counted_by_or_null(pcm_cap) pcm;
	size_t pcm_len;
	size_t pcm_cap;
	uint8_t *_Owned _Nullable __counted_by(CLEAN_MAX_PACKET + CLEAN_WINDOW_SLACK) window;
	size_t consumed;
	int64_t deficit;
	size_t budget;
	uint8_t level;
	int has_pending;
	uint8_t pending;
	int hold;
	uint32_t bitrate;
	struct aptx_row before_row;
	size_t before_samples;
	uint8_t before_level;
	uint32_t before_bitrate;
	int map_level_1;
};

struct aptx_stream *_Owned _Nullable aptx_stream_new(struct aptx_config cfg, size_t budget)
{
	struct aptx_stream *_Owned _Nullable s;
	struct aptx_row row;

	if (aptx_table_row_for(cfg, budget, &row) != APTX_OK)
		return NULL;
	s = calloc(1, sizeof(*s));
	if (!s)
		return NULL;
	{
		struct aptx_encoder *core = aptx_encoder_new(cfg, row.bitrate);

		if (!core) {
			free(s);
			return NULL;
		}
		s->core = core;
	}
	{
		int32_t *pcm = malloc(PCM_CAPACITY * sizeof(*pcm));
		uint8_t *win = malloc(CLEAN_MAX_PACKET + CLEAN_WINDOW_SLACK);

		if (!pcm || !win) {
			free(pcm);
			free(win);
			aptx_encoder_free(_Take(s->core));
			free(s);
			return NULL;
		}
		s->pcm_cap = PCM_CAPACITY;
		s->pcm = pcm;
		s->window = win;
	}
	(void)aptx_encoder_prepare(s->core, row.packet_bytes);
	s->config = cfg;
	s->row = row;
	s->samples_per_packet = clean_row_interleaved(&row, cfg.sample_rate, cfg.channels);
	s->budget = row.packet_bytes > budget ? row.packet_bytes : budget;
	s->level = 3;
	s->bitrate = row.bitrate;
	s->before_row = row;
	s->before_samples = s->samples_per_packet;
	s->before_level = 3;
	s->before_bitrate = row.bitrate;
	s->map_level_1 = 1;
	return s;
}

void aptx_stream_free(struct aptx_stream *_Owned _Nullable s)
{
	if (!s)
		return;
	aptx_encoder_free(_Take(s->core));
	free(_Take(s->pcm));
	free(_Take(s->window));
	free(s);
}

static int level_row(const struct aptx_stream *s, uint8_t level, struct aptx_row *row)
{
	if (aptx_table_row_at_level(s->config, s->budget, level, row) != APTX_OK)
		return 0;
	return row->packet_bytes == s->row.packet_bytes;
}

int aptx_stream_level_row(const struct aptx_stream *s, uint8_t level, struct aptx_row *row)
{
	return level_row(s, level, row);
}

int aptx_stream_reset(struct aptx_stream *s, struct aptx_config cfg, struct aptx_row row)
{
	int r;

	if (!s->core)
		return APTX_ERR_UNSUPPORTED;
	r = aptx_encoder_reset(s->core, cfg, row.bitrate, row.packet_bytes);

	if (r != APTX_OK)
		return r;
	s->config = cfg;
	s->row = row;
	s->samples_per_packet = clean_row_interleaved(&row, cfg.sample_rate, cfg.channels);
	/* Queued PCM is preserved across reset so HQ<->LL switches do not drop samples. */
	s->consumed = 0;
	s->deficit = 0;
	if (s->budget < row.packet_bytes)
		s->budget = row.packet_bytes;
	s->level = 3;
	s->has_pending = 0;
	s->bitrate = row.bitrate;
	s->before_row = row;
	s->before_samples = s->samples_per_packet;
	s->before_level = 3;
	s->before_bitrate = row.bitrate;
	return APTX_OK;
}

void aptx_stream_set_budget(struct aptx_stream *s, size_t budget)
{
	s->budget = budget > s->row.packet_bytes ? budget : s->row.packet_bytes;
}

size_t aptx_stream_budget(const struct aptx_stream *s)
{
	return s->budget;
}

uint8_t aptx_stream_level(const struct aptx_stream *s)
{
	return s->level;
}

int aptx_stream_pending_level(const struct aptx_stream *s)
{
	return s->has_pending ? (int)s->pending : -1;
}

struct aptx_row aptx_stream_row(const struct aptx_stream *s)
{
	return s->row;
}

struct aptx_config aptx_stream_config(const struct aptx_stream *s)
{
	return s->config;
}

size_t aptx_stream_samples_per_packet(const struct aptx_stream *s)
{
	return s->samples_per_packet;
}

int32_t aptx_stream_deficit(const struct aptx_stream *s)
{
	return (int32_t)s->deficit;
}

void aptx_stream_hold_level(struct aptx_stream *s, int hold)
{
	s->hold = hold;
}

void aptx_stream_set_map_level_1(struct aptx_stream *s, int on)
{
	s->map_level_1 = on;
}

int aptx_stream_request_level(struct aptx_stream *s, uint8_t level)
{
	struct aptx_row row;

	if (level == 1 && s->map_level_1)
		level = 2;
	else if (level == 0 || level >= 8)
		return 0;
	if (!level_row(s, level, &row))
		return 0;
	s->pending = level;
	s->has_pending = 1;
	return 1;
}

static void set_bitrate(struct aptx_stream *s, uint32_t bps)
{
	s->bitrate = bps;
	if (s->core)
		aptx_encoder_set_bitrate(s->core, bps);
}

static void apply_level(struct aptx_stream *s)
{
	struct aptx_row row;
	uint8_t level;

	if (s->hold || !s->has_pending)
		return;
	level = s->pending;
	s->has_pending = 0;
	if (!level_row(s, level, &row))
		return;
	s->level = level;
	s->row = row;
	if (row.bitrate != s->bitrate) {
		set_bitrate(s, row.bitrate);
		s->samples_per_packet = clean_row_interleaved(&row, s->config.sample_rate,
				s->config.channels);
	}
}

static void after_packet(struct aptx_stream *s)
{
	uint32_t table, floor = 0, b;

	s->before_row = s->row;
	s->before_samples = s->samples_per_packet;
	s->before_level = s->level;
	s->before_bitrate = s->bitrate;
	apply_level(s);
	/* §7J: the 25 % drop clamps at the encoder's floor. */
	table = s->row.bitrate;
	(void)clean_min_bitrate(s->config, &floor);
	b = table;
	if (s->deficit > DEFICIT_LIMIT) {
		uint32_t f = floor < table ? floor : table;

		b = table - table / 4;
		if (b < f)
			b = f;
	}
	set_bitrate(s, b);
}

int aptx_stream_apply_level_now(struct aptx_stream *s)
{
	int row_changed;

	if (s->consumed != 0 || s->hold || !s->has_pending)
		return 0;
	row_changed = s->before_samples != s->samples_per_packet;
	s->row = s->before_row;
	s->samples_per_packet = s->before_samples;
	s->level = s->before_level;
	s->bitrate = s->before_bitrate;
	(void)row_changed;
	after_packet(s);
	return 1;
}

static int reserve_pcm(struct aptx_stream *s, size_t extra)
{
	size_t need;
	size_t newcap;

	if (!s->pcm)
		return APTX_ERR_OUTPUT_SMALL;
	if (extra > SIZE_MAX - s->pcm_len)
		return APTX_ERR_OUTPUT_SMALL;
	need = s->pcm_len + extra;
	if (need <= s->pcm_cap)
		return APTX_OK;
	newcap = s->pcm_cap ? s->pcm_cap : PCM_CAPACITY;

	while (newcap < need) {
		if (newcap > SIZE_MAX / 2 / sizeof(s->pcm[0]))
			return APTX_ERR_OUTPUT_SMALL;
		newcap *= 2;
	}
	if (newcap > SIZE_MAX / sizeof(s->pcm[0]))
		return APTX_ERR_OUTPUT_SMALL;
	{
		int32_t *p = malloc(newcap * sizeof(*p));

		if (!p)
			return APTX_ERR_OUTPUT_SMALL;
		if (s->pcm_len > 0)
			memcpy(p, s->pcm, s->pcm_len * sizeof(*p));
		free(_Take(s->pcm));
		s->pcm_cap = newcap, s->pcm = p;
	}
	return APTX_OK;
}

int aptx_stream_push(struct aptx_stream *s, const int32_t *pcm, size_t pcm_len,
		uint8_t *out, size_t out_len, size_t *written)
{
	size_t wlen = s->row.packet_bytes + CLEAN_WINDOW_SLACK;
	size_t consumed, w;
	int64_t due;
	int r;

	*written = 0;
	if (!s->core || !s->pcm || !s->window)
		return APTX_ERR_UNSUPPORTED;
	if (out_len < s->row.packet_bytes)
		return APTX_ERR_OUTPUT_SMALL;
	r = reserve_pcm(s, pcm_len);
	if (r != APTX_OK)
		return r;
	if (pcm_len > 0) {
		memcpy(s->pcm + s->pcm_len, pcm, pcm_len * sizeof(pcm[0]));
		s->pcm_len += pcm_len;
	}
	r = aptx_encoder_encode_packet(s->core, s->pcm, s->pcm_len, s->window, wlen,
			&consumed, &w);
	if (r != APTX_OK)
		return r;
	if (consumed > 0) {
		memmove(s->pcm, s->pcm + consumed,
				(s->pcm_len - consumed) * sizeof(s->pcm[0]));
		s->pcm_len -= consumed;
	}
	s->consumed += consumed;

	due = (int64_t)s->consumed >= (int64_t)s->samples_per_packet + s->deficit;
	if (w == 0 && !due)
		return APTX_OK;
	if (w == 0) {
		r = aptx_encoder_flush(s->core, s->window, wlen, &w);
		if (r != APTX_OK)
			return r;
	}
	if (w == 0)
		return APTX_OK;
	if (w > out_len)
		return APTX_ERR_OUTPUT_SMALL;
	s->deficit += (int64_t)s->samples_per_packet - (int64_t)s->consumed;
	s->consumed = 0;
	aptx_frame_swap16(s->window, out, w);

	/* §7K, codec-core §10.C: LL never carries a deficit. */
	if (s->config.profile == APTX_PROFILE_LL)
		s->deficit = 0;

	after_packet(s);
	*written = w;
	return APTX_OK;
}
