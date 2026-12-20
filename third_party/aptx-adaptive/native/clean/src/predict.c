/* Sign-sign LMS pole-zero predictor (spec codec-core.md §6). */
#include <string.h>

#include "clean_internal.h"

void clean_predictor_init(struct clean_predictor *p, size_t taps)
{
	memset(p, 0, sizeof(*p));
	p->s0 = 1;
	p->s1 = 1;
	p->taps = taps;
}

static int32_t wrap_mul(int32_t a, int32_t b)
{
	return (int32_t)((uint32_t)a * (uint32_t)b);
}

static int32_t clamp32(int32_t v, int32_t lo, int32_t hi)
{
	if (v < lo)
		return lo;
	if (v > hi)
		return hi;
	return v;
}

int32_t clean_predictor_run(struct clean_predictor *p, int32_t x)
{
	int64_t t = (int64_t)p->z + (int64_t)x;
	int32_t cur, p1, p2, w, k, a2, a1, y, pole, e, rnd;
	int64_t acc;
	size_t n = p->taps;

	if (t < 0) {
		cur = -1;
		p1 = -p->s0;
		p2 = -p->s1;
	} else if (t > 0) {
		cur = 1;
		p1 = p->s0;
		p2 = p->s1;
	} else {
		cur = 1;
		p1 = 0;
		p2 = 0;
	}
	p->s1 = p->s0;
	p->s0 = cur;

	w = clean_cr32(wrap_mul(255, p->a1) + wrap_mul(12582912, p1), 8);
	k = clamp32(clean_cr32(wrap_mul(-p1, p->a1), 1), -(1 << 20), 1 << 20);
	a2 = clean_cr32((int32_t)((uint32_t)(16 * (int32_t)((uint32_t)k +
			(uint32_t)wrap_mul(p2, 1 << 19))) & ~0xFFu) +
			(uint32_t)wrap_mul(254, p->a2), 8);
	a2 = clamp32(a2, -3145728, 3145728);
	a1 = clamp32(w, a2 - 3932160, 3932160 - a2);
	p->a1 = a1;
	p->a2 = a2;

	y = clean_sat24((int64_t)p->pr + (int64_t)x);
	pole = (int32_t)(((int64_t)p->y1 * a2 + (int64_t)a1 * y) >> 21);
	p->y1 = y;

	e = x == 0 ? 0 : (x > 0 ? (1 << 23) : -(1 << 23));
	for (size_t i = 0; i < n; i++) {
		int32_t term = p->hist[i] < 0 ? -e : e;

		p->b[i] = clean_sext24((int32_t)((uint32_t)p->b[i] +
				(uint32_t)clean_cr32((int32_t)((uint32_t)term -
				(uint32_t)p->b[i]), 8)));
	}

	acc = (int64_t)p->b[0] * x;
	for (size_t i = 1; i < n; i++)
		acc = (int64_t)((uint64_t)acc + (uint64_t)((int64_t)p->b[i] * p->hist[i - 1]));
	p->z = clean_sat24((int32_t)(acc >> 22));

	rnd = ((int64_t)pole + 1) >> 1;
	p->pr = clean_sat24((int64_t)p->z + (int64_t)clean_sat24(rnd));
	memmove(p->hist + 1, p->hist, (n - 1) * sizeof(p->hist[0]));
	p->hist[0] = x;
	return p->pr;
}
