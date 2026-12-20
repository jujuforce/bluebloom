/* Bitstream variants and the per-block encoder engine (codec-core.md §1, §7). */
#include <string.h>

#include "clean_internal.h"

struct clean_descriptor {
	size_t subbands;
	uint8_t frame_type;
	int low_power;
	int short_proto;
	int escapes;
	size_t taps[2][CLEAN_MAX_SUBBANDS];
};

static const struct clean_descriptor CFG0_DESC = {
	4, 1, 0, 0, 0, {{24, 12, 12, 6}, {24, 12, 12, 6}},
};
static const struct clean_descriptor CFG1_DESC = {
	4, 2, 1, 0, 0, {{24, 12, 12, 6}, {24, 12, 12, 6}},
};
static const struct clean_descriptor CFG3_DESC = {
	8, 3, 0, 0, 1, {{8, 8, 4, 4, 4, 4, 2, 2}, {8, 4, 4, 2, 0, 0, 0, 0}},
};
static const struct clean_descriptor CFG4_DESC = {
	8, 4, 0, 1, 0, {{8, 8, 4, 4, 4, 4, 2, 2}, {8, 4, 4, 2, 0, 0, 0, 0}},
};

static const struct clean_descriptor *_Static desc_of(struct clean_params p)
{
	switch (p.variant) {
	case CLEAN_CFG0:
		return &CFG0_DESC;
	case CLEAN_CFG1:
		return &CFG1_DESC;
	case CLEAN_CFG3:
		return &CFG3_DESC;
	case CLEAN_CFG4:
		return &CFG4_DESC;
	}
	return &CFG0_DESC;
}

struct clean_params clean_params_make(enum clean_variant variant, uint32_t sample_rate)
{
	struct clean_params p = {variant, sample_rate};

	return p;
}

size_t clean_params_subbands(struct clean_params p)
{
	return desc_of(p)->subbands;
}

size_t clean_params_width(struct clean_params p)
{
	return clean_params_subbands(p) * CLEAN_CHANNELS;
}

int clean_params_low_power(struct clean_params p)
{
	return desc_of(p)->low_power;
}

int clean_params_escapes(struct clean_params p)
{
	return desc_of(p)->escapes;
}

int clean_params_digital_black(struct clean_params p)
{
	return p.variant == CLEAN_CFG3;
}

uint8_t clean_params_frame_type(struct clean_params p)
{
	return desc_of(p)->frame_type;
}

uint32_t clean_params_alloc_header(struct clean_params p)
{
	uint32_t stereo = 8;

	if (clean_params_subbands(p) == 4) {
		uint32_t rate = p.sample_rate == 48000 ? 2 : 0;

		return rate + (uint32_t)clean_params_low_power(p) + stereo;
	}
	switch (p.sample_rate) {
	case 44100:
		return 0 + stereo;
	case 88200:
		return 4 + stereo;
	case 96000:
		return 6 + stereo;
	default:
		return 2 + stereo;
	}
}

const size_t *_Static clean_params_taps(struct clean_params p)
{
	return desc_of(p)->taps[p.sample_rate > 48000 ? 1 : 0];
}

__unsafe static void engine_zero(struct clean_engine *e)
{
	memset(e, 0, sizeof(*e));
}

void clean_engine_init(struct clean_engine *e, struct clean_params params)
{
	size_t s = clean_params_subbands(params);
	const size_t *taps;

	__unsafe { taps = clean_params_taps(params); }
	int low_power = clean_params_low_power(params);

	engine_zero(e);
	e->params = params;
	for (size_t ch = 0; ch < CLEAN_CHANNELS; ch++) {
		struct clean_channel *c = &e->channels[ch];

		clean_analysis_init(&c->analysis, (int)s, low_power,
				desc_of(params)->short_proto);
		for (size_t k = 0; k < CLEAN_MAX_SUBBANDS; k++)
			clean_band_reset(&c->bands[k]);
		for (size_t k = 0; k < s; k++) {
			size_t n;

			__unsafe { n = taps[k]; }
			int off = n == 0 || (low_power && ch > 0);

			c->predictors_on[k] = !off;
			if (!off)
				clean_predictor_init(&c->predictors[k], n);
		}
		c->seed = 0;
	}
}

struct clean_params clean_engine_params(const struct clean_engine *e)
{
	return e->params;
}

void clean_engine_analyse(struct clean_engine *e, const int32_t *__counted_by(CLEAN_MAX_WIDTH) pcm,
		int32_t *__counted_by(CLEAN_MAX_WIDTH) x)
{
	size_t s = clean_params_subbands(e->params);
	int32_t buf[CLEAN_MAX_SUBBANDS];

	for (size_t ch = 0; ch < CLEAN_CHANNELS; ch++) {
		for (size_t k = 0; k < s; k++)
			buf[k] = pcm[k * CLEAN_CHANNELS + ch];
		clean_analysis_block(&e->channels[ch].analysis, buf, x + ch * s);
	}
}

void clean_engine_code(struct clean_engine *e, const int32_t *__counted_by(CLEAN_MAX_WIDTH) x,
		const uint8_t *__counted_by(CLEAN_MAX_WIDTH) bits,
		int32_t *__counted_by(CLEAN_MAX_WIDTH) q,
		int32_t *__counted_by(CLEAN_MAX_WIDTH) recon)
{
	size_t s = clean_params_subbands(e->params);
	int normal = !clean_params_low_power(e->params);
	struct clean_mode mode;

	memset(recon, 0, CLEAN_MAX_WIDTH * sizeof(recon[0]));
	if (normal) {
		mode.kind = CLEAN_MODE_NORMAL;
		mode.carry = 0;
		mode.top = 0;
	} else {
		mode.kind = CLEAN_MODE_LOW_POWER;
		mode.carry = 0;
		mode.top = 0;
	}
	for (size_t ch = 0; ch < CLEAN_CHANNELS; ch++) {
		struct clean_channel *c = &e->channels[ch];

		for (size_t k = 0; k < s; k++) {
			size_t i = ch * s + k;
			int32_t pr = c->predictors_on[k] ? c->predictors[k].pr : 0;

			if (mode.kind == CLEAN_MODE_LOW_POWER)
				mode.top = k == s - 1;
			clean_band_quantise(&c->bands[k], x[i], pr, bits[i], &mode, &q[i],
					&recon[i]);
		}
		if (normal)
			clean_dither(&c->seed, q[ch * s], q[ch * s + 1], c->bands, s);
		for (size_t k = 0; k < s; k++)
			if (c->predictors_on[k])
				clean_predictor_run(&c->predictors[k], recon[ch * s + k]);
	}
}
