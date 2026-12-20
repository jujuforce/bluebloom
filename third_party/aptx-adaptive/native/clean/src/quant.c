/* Non-uniform adaptive quantiser from codec-core.md §5. */
#include "clean_internal.h"

#define STEP_RESET 8
#define LD_RESET 244

void clean_band_reset(struct clean_band *b)
{
	b->step = STEP_RESET;
	b->ld = LD_RESET;
	b->dith = 0;
	b->r = 0;
}

static int32_t wrap_mul(int32_t a, int32_t b)
{
	return (int32_t)((uint32_t)a * (uint32_t)b);
}

static int32_t wrap_abs(int32_t v)
{
	return v == INT32_MIN ? INT32_MIN : (v < 0 ? -v : v);
}

__unsafe _No_bounds_checks void clean_band_quantise(struct clean_band *band, int32_t x, int32_t p, uint8_t bits,
		struct clean_mode *mode, int32_t *out_q, int32_t *out_recon)
{
	const struct clean_quant_table *tab;
	int64_t step;
	int32_t d, a, code, lo, hi, dl, dh, mask;
	int64_t big_a;
	uint32_t bt, e;
	unsigned idx, h;
	int32_t v, q, c, rho, new_r, r;
	int j;

	if (bits == 0) {
		band->step = STEP_RESET;
		band->ld = LD_RESET;
		band->r = 0;
		*out_q = 0;
		*out_recon = 0;
		return;
	}
	bt = bits < 9 ? bits : 9;
	e = bits > 9 ? bits - 9u : 0u;
	tab = &CLEAN_QUANT[bt - 2];
	const int32_t *_Static t = tab->threshold;
	const int32_t *_Static dt = tab->dither;
	const int16_t *_Static incr_tab = tab->incr;
	step = band->step;

	d = clean_sub(x, wrap_mul(p, 256));
	a = wrap_abs(d);
	big_a = (int64_t)((uint64_t)(int64_t)a << 11);

	idx = 0;
	h = 1u << (bt - 2);
	while (h > 0) {
		if (big_a - (int64_t)t[idx + h] * step >= 0)
			idx += h;
		h >>= 1;
	}
	lo = t[idx];
	hi = t[idx + 1];
	dl = dt[idx];
	dh = dt[idx + 1];
	code = (int32_t)idx;

	mask = (int32_t)((1u << (e & 31)) - 1u);
	if (e > 0) {
		int32_t r = 0, lp = lo, hp = hi;

		for (uint32_t i = 0; i < e; i++) {
			int32_t m;

			lp = lo;
			hp = hi;
			m = lo + ((hi - lo) >> 1);
			if (big_a - (int64_t)m * step < 0) {
				code = wrap_mul(code, 2);
				r = wrap_mul(r, 2);
				hi = m;
			} else {
				code = wrap_mul(2, code) + 1;
				r = wrap_mul(2, r) + 1;
				lo = m;
			}
		}
		lo = lp;
		hi = hp;
		{
			int32_t prod = (int32_t)((uint32_t)mask * (uint32_t)(-1 - r) *
					(uint32_t)(dh - dl));
			dh = dh - (prod >> e);
		}
	}

	if (mode->kind == CLEAN_MODE_NORMAL) {
		int64_t dith = band->dith;
		int64_t g = clean_sat24((int64_t)dl - (int64_t)dh);
		int64_t ee = clean_r23(dith * dith);
		int64_t off = clean_r23(((INT64_C(1) << 21) - ee) * g);
		int64_t thr = clean_sat24(off + (int64_t)hi + (int64_t)lo);
		int64_t spread = dith * ((int64_t)hi - (int64_t)lo);

		v = clean_r23((int64_t)((uint64_t)thr << 23) + (d >= 0 ? spread : -spread));
	} else {
		v = clean_sat24((int64_t)mode->carry + (int64_t)hi + (int64_t)lo);
	}

	if (((int64_t)((uint64_t)(int64_t)a << 12)) - (int64_t)v * step < 0)
		code -= 1;
	q = d < 0 ? ~code : code;

	c = q >> (e & 31);
	j = c >= 0 ? c + 1 : -c;
	rho = t[j];
	if (e > 0) {
		int32_t sigma = q < 0 ? -1 : 0;
		int32_t m9 = mask & (sigma ^ q);
		int32_t m6 = mask & ~m9;

		{
			int32_t prod = (int32_t)((uint32_t)(t[j] - t[j - 1]) * (uint32_t)m6);
			rho = rho - (prod >> e);
		}
	}
	if (c < 0)
		rho = -rho;
	if (mode->kind == CLEAN_MODE_NORMAL && bits <= 9)
		rho = clean_r23((int64_t)dt[j] * band->dith + (int64_t)((uint64_t)(int64_t)rho << 23));
	new_r = clean_sat24((int32_t)(((int64_t)band->step * rho) >> 19));

	{
		int64_t incr = incr_tab[j];
		int32_t ld_max = 6399 - 256 * (int32_t)bits;
		int32_t ld = clean_r23(INT64_C(8350720) * band->ld + (int64_t)((uint64_t)(int64_t)incr << 23));
		int shift;

		if (ld < 0)
			ld = 0;
		if (ld > ld_max)
			ld = ld_max;
		band->ld = ld;
		shift = 24 - (int)bits - (ld >> 8);
		if (shift < 0)
			shift = 0;
		band->step = CLEAN_LOG_TABLE[(ld >> 3) & 31] >> shift;
	}

	if (mode->kind == CLEAN_MODE_LOW_POWER) {
		mode->carry = band->ld;
		r = mode->top ? band->r : new_r;
	} else {
		r = new_r;
	}
	band->r = r;
	*out_q = q;
	*out_recon = r;
}

/* Updates a channel's dither seed from its band-0 and band-1 codes and sets each band's
 * dither for the next block (§5.5). */
void clean_dither(int32_t *seed, int32_t q0, int32_t q1,
		struct clean_band *__counted_by(nbands) bands, size_t nbands)
{
	int32_t s = (int32_t)((uint32_t)((((4 * q0) & 0xC) | (q1 & 3)) * 256) +
			(uint32_t)wrap_mul(*seed, 16));
	int64_t p = (int64_t)(s >> 8) * INT64_C(0x9E3776);
	uint64_t pl = (uint64_t)(uint32_t)p;
	uint64_t v = ((pl >> 22) & 3) |
		(((((uint64_t)p >> 24) + pl) & 0x3FFFFF) << 2);
	unsigned shift = nbands == 8 ? 2 : 5;

	*seed = s;
	for (size_t k = 0; k < nbands; k++)
		bands[k].dith = clean_sext24((int32_t)((v << (shift * k)) & 0xFFFFFF));
}
