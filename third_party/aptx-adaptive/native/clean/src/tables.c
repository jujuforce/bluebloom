/* Mode and level tables (spec a2dp-integration.md §4). */
#include "clean_internal.h"

#define DEFAULT_QUALITY 3
#define MAX_QUALITY 7

struct clean_rate_row {
	uint32_t kbps, period_ms, samples;
};

struct clean_packet {
	size_t bytes;
	uint8_t cfg;
};

static const struct clean_rate_row HQ[9][7] = {
	{{281, 18, 864}, {318, 16, 768}, {364, 14, 672}, {427, 12, 576}, {427, 12, 576},
	 {427, 12, 576}, {427, 12, 576}},
	{{104, 50, 2400}, {204, 25, 1200}, {270, 19, 912}, {340, 15, 720}, {427, 12, 576},
	 {427, 12, 576}, {427, 12, 576}},
	{{110, 50, 2400}, {235, 25, 1200}, {290, 20, 960}, {350, 16, 768}, {430, 13, 624},
	 {430, 13, 624}, {430, 13, 624}},
	{{104, 50, 2400}, {204, 25, 1200}, {270, 19, 912}, {340, 15, 720}, {427, 12, 576},
	 {427, 12, 576}, {427, 12, 576}},
	{{110, 50, 2400}, {235, 25, 1200}, {290, 20, 960}, {350, 16, 768}, {430, 13, 624},
	 {430, 13, 624}, {430, 13, 624}},
	{{128, 40, 3840}, {255, 20, 1920}, {340, 15, 1440}, {420, 12, 1152}, {646, 8, 768},
	 {646, 8, 768}, {646, 8, 768}},
	{{142, 40, 3840}, {284, 20, 1920}, {460, 16, 1536}, {570, 13, 1248}, {820, 9, 864},
	 {820, 9, 864}, {820, 9, 864}},
	{{255, 20, 1920}, {255, 20, 1920}, {340, 15, 1440}, {390, 10, 960}, {510, 10, 960},
	 {510, 10, 960}, {510, 10, 960}},
	{{284, 20, 1920}, {284, 20, 1920}, {460, 16, 1536}, {570, 13, 1248}, {650, 10, 960},
	 {650, 10, 960}, {650, 10, 960}},
};

static const struct clean_packet HQ_PACKET[9][2] = {
	{{656, 1}, {656, 1}},
	{{656, 1}, {656, 1}},
	{{760, 5}, {760, 5}},
	{{656, 1}, {656, 1}},
	{{760, 5}, {760, 5}},
	{{656, 1}, {656, 1}},
	{{760, 5}, {960, 6}},
	{{656, 1}, {656, 1}},
	{{760, 5}, {960, 6}},
};

static const struct clean_rate_row LL[9][7] = {
	{{265, 10, 480}, {265, 10, 480}, {265, 10, 480}, {265, 10, 480}, {265, 10, 480},
	 {265, 10, 480}, {265, 10, 480}},
	{{220, 12, 576}, {220, 12, 576}, {270, 10, 480}, {270, 10, 480}, {270, 10, 480},
	 {270, 10, 480}, {270, 10, 480}},
	{{290, 15, 720}, {290, 15, 720}, {320, 12, 576}, {320, 10, 480}, {320, 10, 480},
	 {320, 10, 480}, {320, 10, 480}},
	{{214, 13, 624}, {214, 13, 624}, {214, 13, 624}, {214, 13, 624}, {214, 13, 624},
	 {214, 13, 624}, {214, 13, 624}},
	{{290, 15, 720}, {290, 15, 720}, {320, 13, 624}, {320, 13, 624}, {320, 13, 624},
	 {320, 13, 624}, {320, 13, 624}},
	{{300, 8, 384}, {300, 8, 384}, {300, 8, 384}, {300, 8, 384}, {300, 8, 384},
	 {300, 8, 384}, {300, 8, 384}},
	{{300, 8, 384}, {300, 8, 384}, {300, 8, 384}, {300, 8, 384}, {300, 8, 384},
	 {300, 8, 384}, {300, 8, 384}},
	{{214, 13, 624}, {214, 13, 624}, {214, 13, 624}, {214, 13, 624}, {214, 13, 624},
	 {214, 13, 624}, {214, 13, 624}},
	{{290, 15, 720}, {290, 15, 720}, {320, 13, 624}, {320, 13, 624}, {320, 13, 624},
	 {320, 13, 624}, {320, 13, 624}},
};

static const struct clean_packet LL_PACKET[9][2] = {
	{{348, 0}, {348, 0}},
	{{348, 0}, {348, 0}},
	{{560, 4}, {560, 4}},
	{{348, 0}, {348, 0}},
	{{560, 4}, {560, 4}},
	{{348, 0}, {348, 0}},
	{{348, 7}, {348, 7}},
	{{348, 0}, {348, 0}},
	{{560, 4}, {560, 4}},
};

uint32_t aptx_packet_budget(size_t mtu)
{
	size_t b = mtu > 8 ? mtu - 8 : 0;

	if (b < 128)
		b = 128;
	if (b > 2008)
		b = 2008;
	if (b > CLEAN_MAX_PACKET)
		b = CLEAN_MAX_PACKET;
	return (uint32_t)b;
}

uint32_t aptx_capped_bitrate(size_t budget, uint32_t period_ms)
{
	float per_s = ((float)budget * 8000.0f) / (float)period_ms;
	float v = per_s - 25000.0f;

	if (v <= 0.0f)
		return 0;
	return (uint32_t)v;
}

size_t clean_table_index(enum aptx_profile profile, enum aptx_level level, struct clean_link link)
{
	size_t qhs = link.qhs != 0 ? 1 : 0;
	size_t twm = link.twm != 0 ? 1 : 0;
	size_t top = (profile == APTX_PROFILE_HQ ? link.rate_96k : link.enhanced_ll) != 0 ? 1 : 0;

	if (level == APTX_LEVEL_R1)
		return 2 * qhs;
	return 1 + qhs + 2 * twm + 4 * top;
}

int clean_table_row(enum aptx_profile profile, size_t index, uint8_t quality,
		struct aptx_row *row)
{
	const struct clean_rate_row *rate;
	const struct clean_packet *packet;

	if (quality < 1 || quality > MAX_QUALITY || index >= 9)
		return 0;
	if (profile == APTX_PROFILE_HQ) {
		rate = &HQ[index][quality - 1];
		packet = &HQ_PACKET[index][quality >= 3 ? 1 : 0];
	} else {
		rate = &LL[index][quality - 1];
		packet = &LL_PACKET[index][quality >= 3 ? 1 : 0];
	}
	row->bitrate = rate->kbps * 1000;
	row->period_ms = rate->period_ms;
	row->samples_per_channel = rate->samples;
	row->packet_bytes = packet->bytes;
	row->cfg = packet->cfg;
	return 1;
}

size_t clean_row_interleaved(const struct aptx_row *row, uint32_t rate, uint32_t channels)
{
	return (size_t)((uint64_t)row->period_ms * rate * channels / 1000);
}

struct aptx_row clean_row_fit(struct aptx_row row, enum aptx_profile profile, size_t budget)
{
	size_t size = row.packet_bytes & ~(size_t)3;

	if (size <= budget || profile == APTX_PROFILE_LL) {
		row.packet_bytes = size;
		return row;
	}
	row.packet_bytes = budget & ~(size_t)3;
	row.bitrate = aptx_capped_bitrate(budget, row.period_ms);
	return row;
}

int clean_params_from_config(struct aptx_config cfg, struct clean_params *out)
{
	int high_rate;

	switch (cfg.sample_rate) {
	case 44100:
	case 48000:
		high_rate = 0;
		break;
	case 88200:
	case 96000:
		high_rate = 1;
		break;
	default:
		return APTX_ERR_UNSUPPORTED;
	}
	if (cfg.profile == APTX_PROFILE_HQ) {
		out->variant = (high_rate || cfg.level == APTX_LEVEL_R2) ? CLEAN_CFG3 : CLEAN_CFG0;
	} else if (high_rate) {
		return APTX_ERR_UNSUPPORTED;
	} else if (cfg.level == APTX_LEVEL_R1) {
		out->variant = CLEAN_CFG0;
	} else {
		out->variant = CLEAN_CFG4;
	}
	out->sample_rate = cfg.sample_rate;
	return APTX_OK;
}

int clean_min_bitrate(struct aptx_config cfg, uint32_t *out)
{
	struct clean_params params;
	uint32_t lo, hi;
	int r = clean_params_from_config(cfg, &params);

	if (r != APTX_OK)
		return r;
	clean_bitrate_range(params, &lo, &hi);
	*out = lo;
	return APTX_OK;
}

int clean_delay_frames(struct aptx_config cfg, uint32_t *out)
{
	struct clean_params params;
	int r = clean_params_from_config(cfg, &params);

	if (r != APTX_OK)
		return r;
	switch (params.variant) {
	case CLEAN_CFG0:
		*out = 90;
		return 1;
	case CLEAN_CFG1:
		*out = 66;
		return 1;
	case CLEAN_CFG3:
		*out = 255;
		return 1;
	default:
		return 0;
	}
}

int aptx_table_row_for(struct aptx_config cfg, size_t budget, struct aptx_row *row)
{
	return aptx_table_row_at_level(cfg, budget, DEFAULT_QUALITY, row);
}

int aptx_table_row_at_level(struct aptx_config cfg, size_t budget, uint8_t level,
		struct aptx_row *row)
{
	struct clean_params params;
	struct clean_link link = {0, 0, 0, 0};
	size_t index;
	struct aptx_row r;
	uint32_t lo, hi;

	if (clean_params_from_config(cfg, &params) != APTX_OK)
		return APTX_ERR_UNSUPPORTED;
	link.rate_96k = cfg.sample_rate > 48000;
	index = clean_table_index(cfg.profile, cfg.level, link);
	if (!clean_table_row(cfg.profile, index, level, &r))
		return APTX_ERR_UNSUPPORTED;
	r = clean_row_fit(r, cfg.profile, budget);
	if (r.packet_bytes > budget)
		return APTX_ERR_PACKET_SMALL;
	clean_bitrate_range(params, &lo, &hi);
	if (r.bitrate < lo)
		return APTX_ERR_PACKET_SMALL;
	*row = r;
	return APTX_OK;
}

size_t aptx_table_index(enum aptx_profile profile, enum aptx_level level, struct aptx_link link)
{
	struct clean_link l = {link.qhs, link.twm, link.rate_96k, link.enhanced_ll};

	return clean_table_index(profile, level, l);
}

int aptx_table_row(enum aptx_profile profile, size_t index, uint8_t quality, struct aptx_row *row)
{
	return clean_table_row(profile, index, quality, row);
}

int aptx_min_bitrate(struct aptx_config cfg, uint32_t *out)
{
	return clean_min_bitrate(cfg, out);
}

int aptx_delay_frames(struct aptx_config cfg, uint32_t *frames)
{
	return clean_delay_frames(cfg, frames);
}

int aptx_min_packet_bytes(struct aptx_config cfg, uint32_t period_ms, size_t *out)
{
	uint32_t lo;
	uint64_t bytes;
	int r = clean_min_bitrate(cfg, &lo);

	if (r != APTX_OK)
		return r;
	bytes = ((uint64_t)lo + 25000) * period_ms;
	bytes = (bytes + 7999) / 8000;
	bytes = (bytes + 3) & ~(uint64_t)3;
	*out = (size_t)bytes;
	return APTX_OK;
}
