/* Analysis filterbank: 4-band Tree4 QMF and 8-band Cosine8 (codec-core.md §4). */
#include <string.h>

#include "clean_internal.h"

static void qmf2_init(struct clean_qmf2 *f, const int32_t *_Static __counted_by(n) coef,
		size_t n)
{
	*f = (struct clean_qmf2){0};
	f->coef = coef, f->n = n;
}

static void qmf2_run(struct clean_qmf2 *f, int32_t x, int32_t y, int32_t *sum, int32_t *diff)
{
	size_t n = f->n;
	int64_t p = 0, q = 0;

	memmove(f->a + 1, f->a, (n - 1) * sizeof(f->a[0]));
	memmove(f->b + 1, f->b, (n - 1) * sizeof(f->b[0]));
	f->a[0] = x;
	f->b[0] = y;
	for (size_t k = 0; k < n; k++) {
		p += (int64_t)f->coef[k] * f->a[k];
		q += (int64_t)f->coef[k] * f->b[n - 1 - k];
	}
	p = clean_r23(p);
	q = clean_r23(q);
	*sum = clean_sat24(p + q);
	*diff = clean_sat24(q - p);
}

void clean_tree4_init(struct clean_tree4 *f, int taps12)
{
	const int32_t *outer = taps12 ? CLEAN_OUTER_12 : CLEAN_OUTER_16;
	const int32_t *inner = taps12 ? CLEAN_INNER_12 : CLEAN_INNER_16;
	size_t on = taps12 ? 12 : 16;
	size_t in = taps12 ? 12 : 16;

	qmf2_init(&f->outer, outer, on);
	qmf2_init(&f->low, inner, in);
	qmf2_init(&f->high, inner, in);
}

void clean_tree4_block(struct clean_tree4 *f, const int32_t *__counted_by(4) s,
		int32_t *__counted_by(4) out)
{
	int32_t sum0, diff0, sum1, diff1, b0, b1, b2, b3;

	qmf2_run(&f->outer, s[0], s[1], &sum0, &diff0);
	qmf2_run(&f->outer, s[2], s[3], &sum1, &diff1);
	qmf2_run(&f->low, sum0, sum1, &b0, &b1);
	qmf2_run(&f->high, diff0, diff1, &b3, &b2);
	out[0] = (int32_t)((uint32_t)b0 << 8);
	out[1] = (int32_t)((uint32_t)b1 << 8);
	out[2] = (int32_t)((uint32_t)b2 << 8);
	out[3] = (int32_t)((uint32_t)b3 << 8);
}

static int32_t dct_mul(int32_t v, int32_t k)
{
	return clean_r64((__int128)(2 * (int64_t)v) * k);
}

void clean_cosine8_init(struct clean_cosine8 *f, int short_proto)
{
	size_t taps = short_proto ? 128 : 256;

	*f = (struct clean_cosine8){0};
	f->proto = short_proto ? CLEAN_PROTO_128 : CLEAN_PROTO_256, f->taps = taps;
}

void clean_cosine8_block(struct clean_cosine8 *f, const int32_t *__counted_by(8) s,
		int32_t *__counted_by(8) out)
{
	size_t taps = f->taps;
	int32_t u[16];
	int32_t o[8];
	int32_t x0, x1, x2, x3, x4, x5, x6, x7;
	int32_t s04, s26, s15, s37, a, b, c, d, ad, bc, s0, s1, y0, y1, g, h, y2, y4;
	int32_t e, ff, ef, y3, i, y5, l, y6, j, t, y7;
	int32_t y[8];
	const int32_t *k;
	const int32_t *dct = CLEAN_DCT;

	memmove(f->hist + 8, f->hist, (taps - 8) * sizeof(f->hist[0]));
	for (size_t m = 0; m < 8; m++)
		f->hist[m] = s[7 - m];

	for (size_t idx = 0; idx < 16; idx++) {
		int64_t acc = 0;

		for (size_t m = idx; m < taps; m += 16)
			acc = (int64_t)((uint64_t)acc -
					(uint64_t)((int64_t)f->proto[m] * f->hist[m]));
		u[idx] = clean_r64((__int128)(int64_t)((uint64_t)acc * 64u));
	}

	for (size_t g = 0; g < 4; g++) {
		const struct clean_frontend *fr = &CLEAN_FRONTEND[g];
		int32_t pos = clean_add(u[fr->add[0]], u[fr->add[1]]);
		int32_t neg = clean_sub(u[fr->sub[0]], u[fr->sub[1]]);
		int32_t sum = clean_add(pos, neg);
		int32_t diff = clean_sub(pos, neg);

		o[fr->diff_out] = clean_r64((__int128)clean_sat64(
				2 * (__int128)diff * (__int128)fr->diff_const));
		o[fr->sum_out] = clean_r64((__int128)clean_sat64(
				2 * (__int128)sum * (__int128)fr->sum_const));
	}

	k = dct;
	x0 = o[0];
	x1 = o[1];
	x2 = o[2];
	x3 = o[3];
	x4 = o[4];
	x5 = o[5];
	x6 = o[6];
	x7 = o[7];
	s04 = clean_add(x0, x4);
	s26 = clean_add(x2, x6);
	s15 = clean_add(x1, x5);
	s37 = clean_add(x3, x7);
	a = dct_mul(clean_sub(x0, x4), k[0]);
	b = dct_mul(clean_sub(x1, x5), k[1]);
	c = dct_mul(clean_sub(x3, x7), k[2]);
	d = dct_mul(clean_sub(x2, x6), k[3]);
	ad = clean_add(a, d);
	bc = clean_add(b, c);
	s0 = clean_add(s04, s26);
	s1 = clean_add(s15, s37);
	y0 = clean_add(s0, s1);
	y1 = clean_add(ad, bc);
	g = dct_mul(clean_sub(s04, s26), k[4]);
	h = dct_mul(clean_sub(s15, s37), k[5]);
	y2 = clean_add(g, h);
	y4 = dct_mul(clean_sub(s0, s1), k[6]);
	e = dct_mul(clean_sub(a, d), k[4]);
	ff = dct_mul(clean_sub(b, c), k[5]);
	ef = clean_add(e, ff);
	y3 = clean_add(ef, clean_sub(ef, y1));
	i = dct_mul(clean_sub(ad, bc), k[6]);
	y5 = clean_add(i, clean_sub(i, y3));
	l = dct_mul(clean_sub(g, h), k[6]);
	y6 = clean_add(l, clean_sub(l, y2));
	j = dct_mul(clean_sub(e, ff), k[6]);
	t = clean_add(j, clean_sub(j, ef));
	y7 = clean_add(t, clean_sub(t, y5));

	y[0] = y0;
	y[1] = y1;
	y[2] = y2;
	y[3] = y3;
	y[4] = y4;
	y[5] = y5;
	y[6] = y6;
	y[7] = y7;
	y[0] = clean_r64((__int128)(int64_t)((uint64_t)(int64_t)y[0] << 31));
	for (size_t n = 1; n < 8; n++)
		y[n] = clean_sub(y[n], y[n - 1]);
	memcpy(out, y, sizeof(y));
}

void clean_analysis_init(struct clean_analysis *a, int subbands, int low_power,
		int short_proto)
{
	if (subbands == 4) {
		a->kind = CLEAN_ANALYSIS_TREE4;
		clean_tree4_init(&a->tree4, low_power);
	} else {
		a->kind = CLEAN_ANALYSIS_COSINE8;
		clean_cosine8_init(&a->cosine8, short_proto);
	}
}

void clean_analysis_block(struct clean_analysis *a, const int32_t *__counted_by(8) s,
		int32_t *__counted_by(8) out)
{
	if (a->kind == CLEAN_ANALYSIS_TREE4)
		clean_tree4_block(&a->tree4, s, out);
	else
		clean_cosine8_block(&a->cosine8, s, out);
}
