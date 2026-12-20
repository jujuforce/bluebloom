/* Bit allocation from codec-core.md §8.2–§8.6. */
#include <string.h>

#include "clean_internal.h"

#define NCH ((uint32_t)CLEAN_CHANNELS)

void clean_bitrate_range(struct clean_params params, uint32_t *lo, uint32_t *hi)
{
	switch (params.variant) {
	case CLEAN_CFG3:
		*lo = 90000;
		*hi = 500000 * NCH;
		break;
	default:
		*lo = 100000 * NCH;
		*hi = 300000 * NCH;
		break;
	}
}

static uint32_t pool_rate(struct clean_params params, uint32_t target)
{
	uint32_t lo, hi;

	switch (params.variant) {
	case CLEAN_CFG0:
	case CLEAN_CFG1:
		lo = 100000 * NCH;
		hi = 350000 * NCH;
		break;
	case CLEAN_CFG3:
		lo = 90000;
		hi = 550000 * NCH;
		break;
	default:
		lo = 100000 * NCH;
		hi = 210000 * NCH;
		break;
	}
	if (target < lo)
		return lo;
	if (target > hi)
		return hi;
	return target;
}

uint32_t clean_pool(struct clean_params params, uint32_t target)
{
	uint64_t r = pool_rate(params, target);
	uint64_t fs = params.sample_rate;
	uint64_t s = clean_params_subbands(params);

	return (uint32_t)(r / fs * s + (r % fs) * s / fs);
}

struct caps {
	const uint8_t *_Static __unsafe_indexable v;
	size_t n;
};

__unsafe _No_bounds_checks static void caps_of(const uint8_t *_Static __counted_by(n) v, size_t n,
		struct caps *o)
{
	o->v = v;
	o->n = n;
}

__unsafe _No_bounds_checks static void pick(const uint32_t *__counted_by(n) upto,
		const struct caps *__counted_by(n) tab, size_t n,
		const uint8_t *_Static __counted_by(topn) top, size_t topn, uint32_t r,
		struct caps *o)
{
	for (size_t i = 0; i < n; i++)
		if (r <= upto[i]) {
			*o = tab[i];
			return;
		}
	caps_of(top, topn, o);
}

__unsafe _No_bounds_checks static void max_bits(struct clean_params params, uint32_t r, int tonal, struct caps *o)
{
	static const uint32_t u4[2] = {319999, 369999};
	static const struct caps t4[2] = {
		{CLEAN_MAX_BITS_4BAND_320, 8},
		{CLEAN_MAX_BITS_4BAND_370, 8},
	};
	static const uint32_t u8[5] = {249999, 319999, 369999, 419999, 519999};
	static const struct caps t8[5] = {
		{CLEAN_MAX_BITS_8BAND_250, 16},
		{CLEAN_MAX_BITS_8BAND_320, 16},
		{CLEAN_MAX_BITS_8BAND_370, 16},
		{CLEAN_MAX_BITS_8BAND_420, 16},
		{CLEAN_MAX_BITS_8BAND_520, 16},
	};
	static const uint32_t u96[4] = {419999, 499999, 599999, 649999};
	static const struct caps t96[4] = {
		{CLEAN_MAX_BITS_8BAND_96K_420, 16},
		{CLEAN_MAX_BITS_8BAND_96K_500, 16},
		{CLEAN_MAX_BITS_8BAND_96K_600, 16},
		{CLEAN_MAX_BITS_8BAND_96K_650, 16},
	};

	if (clean_params_subbands(params) == 4)
		return pick(u4, t4, 2, CLEAN_MAX_BITS_4BAND_MAX, 8, r, o);
	if (params.sample_rate > 48000) {
		if (tonal)
			return caps_of(CLEAN_MAX_BITS_8BAND_96K_MAX, 16, o);
		return pick(u96, t96, 4, CLEAN_MAX_BITS_8BAND_96K_MAX, 16, r, o);
	}
	/* Config 4 has no allocation escapes, so it must stay at 9 bits or less. §10.F's
	 * tonal table is the 420 one, and its chain only reaches 420k past what a source
	 * sets (target <= 5/4 x 320k); stop the chain there too. */
	if (params.variant == CLEAN_CFG4 && (tonal || r > 419999))
		return caps_of(CLEAN_MAX_BITS_8BAND_420, 16, o);
	if (tonal)
		return caps_of(CLEAN_MAX_BITS_8BAND_MAX, 16, o);
	pick(u8, t8, 5, CLEAN_MAX_BITS_8BAND_MAX, 16, r, o);
}

static int32_t scale_factor(uint32_t a)
{
	uint64_t j = (((uint64_t)a << 24) + (UINT64_C(1) << 31)) >> 32;
	uint64_t lim = 2;
	int32_t c = 0;

	if (j > (UINT64_C(1) << 31) - 1)
		j = (UINT64_C(1) << 31) - 1;
	while (j > lim) {
		lim *= 2;
		c += 1;
	}
	return c;
}

static size_t rate_idx(uint32_t fs)
{
	static const uint32_t rates[4] = {16000, 32000, 44100, 48000};
	size_t n = 0;

	while (n < 4 && fs > rates[n])
		n++;
	return n;
}

__unsafe _No_bounds_checks static int32_t slice_level(int32_t p, const int32_t *__counted_by(w) need,
		const uint8_t *__unsafe_indexable maxb, size_t w, int32_t m)
{
	int32_t l = m + 1;
	int32_t acc = 0, prev = 0, cnt;

	if (m <= -12)
		return p == 0 ? l - 1 : l;
	for (;;) {
		cnt = 0;
		for (size_t i = 0; i < w; i++) {
			if (need[i] == l)
				cnt += 2;
			else if (need[i] > l && (int32_t)maxb[i] + l - 1 > need[i])
				cnt += 1;
		}
		acc += prev;
		if (cnt + acc >= p || l <= -10)
			break;
		prev = cnt;
		l -= 1;
	}
	acc += cnt;
	return acc == p ? l - 2 : l - 1;
}

__unsafe _No_bounds_checks static int scale_factors(struct clean_params params,
		const int32_t *__counted_by(x_len) x, size_t x_len,
		int32_t *__counted_by(w) sf, size_t w)
{
	size_t s = clean_params_subbands(params);
	uint32_t peak[CLEAN_MAX_WIDTH];

	memset(peak, 0, sizeof(peak));
	for (size_t i = 0; i + w <= x_len; i += w) {
		for (size_t k = 0; k < w; k++) {
			int32_t v = x[i + k];
			uint32_t a = v == INT32_MIN ? (uint32_t)INT32_MIN :
				(uint32_t)(v < 0 ? -v : v);

			if (a > peak[k])
				peak[k] = a;
		}
	}
	for (size_t i = 0; i < w; i++)
		sf[i] = scale_factor(peak[i]);
	if (s != 8)
		return 0;
	for (size_t ch = 0; ch < CLEAN_CHANNELS; ch++) {
		const int32_t *ch_sf = sf + ch * s;
		int32_t hi = ch_sf[0], lo = ch_sf[0];
		size_t low = 0;

		for (size_t k = 1; k < s; k++) {
			if (ch_sf[k] > hi)
				hi = ch_sf[k];
			if (ch_sf[k] < lo)
				lo = ch_sf[k];
		}
		for (size_t k = 0; k < s; k++)
			if (ch_sf[k] < hi - 10)
				low++;
		if (hi - lo > 10 && low >= 6)
			return 1;
	}
	return 0;
}

__unsafe _No_bounds_checks static void bit_need(struct clean_params params,
		const int32_t *__counted_by(w) sf, int tonal,
		int32_t *__counted_by(w) need, size_t w)
{
	size_t off_base = w * rate_idx(params.sample_rate);
	const int8_t *offsets;

	switch (clean_params_subbands(params)) {
	case 4:
		offsets = CLEAN_OFFSET_4BAND_DUAL_MONO;
		break;
	default:
		offsets = tonal ? CLEAN_OFFSET_8BAND_DUAL_MONO_TONE : CLEAN_OFFSET_8BAND_DUAL_MONO;
		break;
	}
	for (size_t i = 0; i < w; i++) {
		int32_t f = sf[i];
		int32_t d = f - (int32_t)offsets[off_base + i];

		if (f == 0)
			need[i] = -5;
		else if (d >= 1)
			need[i] = (d + 1) >> 1;
		else
			need[i] = d;
	}
}

__unsafe _No_bounds_checks static void distribute(size_t s, int32_t pool,
		const int32_t *__counted_by(s * CLEAN_CHANNELS) need,
		const int32_t *__counted_by(s * CLEAN_CHANNELS) maxb,
		int32_t sl, int32_t *__counted_by(s * CLEAN_CHANNELS) out)
{
	size_t w = s * CLEAN_CHANNELS;
	int32_t tot = 0;

	memset(out, 0, w * sizeof(out[0]));
	out[0] = 2;
	out[s] = 2;
	for (size_t i = 0; i < w; i++) {
		if (need[i] >= sl + 2)
			out[i] = need[i] - sl < maxb[i] ? need[i] - sl : maxb[i];
		tot += out[i];
	}

	if (tot < pool) {
		for (size_t k = 0; k < s; k++) {
			size_t idx[2] = {k, s + k};

			for (int j = 0; j < 2; j++) {
				size_t i = idx[j];

				if (out[i] > 1 && maxb[i] > out[i]) {
					out[i] += 1;
					tot += 1;
				} else if (need[i] == sl + 1 && pool > tot + 1 && maxb[i] > 0) {
					out[i] = 2;
					tot += 2;
				}
				if (tot >= pool)
					goto filled;
			}
		}
	}
filled:
	if (tot < pool) {
		for (size_t n = 0; n < 32; n++) {
			size_t i = n % w;

			if (out[i] > 1 && maxb[i] > out[i]) {
				out[i] += 1;
				tot += 1;
			} else if (out[i] == 0 && maxb[i] > 0) {
				out[i] = 2;
				tot += 2;
			}
			if (tot >= pool)
				break;
		}
	}

	if (tot > pool) {
		for (size_t i = w; i-- > 0;) {
			if (out[i] > 2) {
				out[i] -= 1;
				tot -= 1;
			}
			if (tot <= pool)
				break;
		}
	}
}

/* The alternate flag (§10.E): config 3 stereo at a nominal bitrate under 180 kbps. */
static int alternate(struct clean_params params, uint32_t nominal)
{
	return params.variant == CLEAN_CFG3 && nominal <= 179999;
}

/* §8.6 step 5. */
__unsafe _No_bounds_checks static void digital_black(const int32_t *__counted_by(2 * s) sf,
		const int32_t *__counted_by(2 * s) maxb, size_t s, int alternate_flag,
		int32_t *__counted_by(2 * s) o)
{
	int32_t s0 = 0, s1 = 0, total;
	int32_t extra;
	int pass;

	for (size_t i = 0; i < s; i++)
		if (sf[i] != 0)
			s0 += o[i];
	for (size_t i = s; i < 2 * s; i++)
		if (sf[i] != 0)
			s1 += o[i];
	for (size_t i = 0; i < 2 * s; i++)
		if (sf[i] == 0)
			o[i] = 0;
	if (s0 + s1 == 0)
		return;
	total = s0 + s1;
	if (!alternate_flag) {
		if (s1 == 0) {
			o[s] = 2;
			total += 2;
		}
		if (s0 == 0) {
			o[0] = 2;
			total += 2;
		}
	}
	if (total < 1 || total > 6)
		return;
	extra = 7 - total;
	for (pass = 0; pass < 2; pass++) {
		for (size_t i = 0; i < 2 * s; i++) {
			int32_t add;

			if (extra <= 0)
				return;
			if (pass == 0 && o[i] <= 0)
				continue;
			add = maxb[i] - o[i];
			if (add > extra)
				add = extra;
			if (add < 0)
				add = 0;
			o[i] += add;
			extra -= add;
			if (o[i] == 1) {
				o[i] = 2;
				extra -= 1;
			}
		}
	}
}

/* Allocates one frame: `x` is its subband values, `width()` per block, before
 * quantisation.  Writes `width()` allocations to `out` and returns the pool it used. */
__unsafe _No_bounds_checks uint32_t clean_allocate(struct clean_params params, uint32_t target, uint32_t nominal,
		const int32_t *__counted_by(x_len) x, size_t x_len,
		uint8_t *__counted_by(CLEAN_MAX_WIDTH) out)
{
	size_t s = clean_params_subbands(params);
	size_t w = clean_params_width(params);
	uint32_t rate = pool_rate(params, target);
	uint32_t bits = clean_pool(params, target);
	int alt = alternate(params, nominal);
	int32_t sf[CLEAN_MAX_WIDTH];
	int32_t need[CLEAN_MAX_WIDTH];
	int32_t maxb[CLEAN_MAX_WIDTH];
	int32_t alloc[CLEAN_MAX_WIDTH];
	struct caps caps;
	int tonal;
	int32_t top = 0, sl;

	memset(sf, 0, sizeof(sf));
	tonal = scale_factors(params, x, x_len, sf, w);
	if (alt)
		for (size_t i = s; i < w; i++)
			sf[i] = 0;
	memset(need, 0, sizeof(need));
	bit_need(params, sf, tonal, need, w);
	for (size_t i = 0; i < w; i++)
		if (need[i] > top)
			top = need[i];
	if (top < 0)
		top = 0;
	max_bits(params, rate, tonal, &caps);
	sl = slice_level((int32_t)bits, need, caps.v, w, top);
	for (size_t i = 0; i < w; i++)
		__unsafe { maxb[i] = (int32_t)caps.v[i]; }
	distribute(s, (int32_t)bits, need, maxb, sl, alloc);
	if (clean_params_digital_black(params))
		digital_black(sf, maxb, s, alt, alloc);
	for (size_t i = 0; i < w; i++)
		out[i] = (uint8_t)alloc[i];
	return bits;
}
