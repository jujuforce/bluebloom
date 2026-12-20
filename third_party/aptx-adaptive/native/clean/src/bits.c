/* MSB-first bit writing (spec codec-core.md §0). */
#include <string.h>

#include "clean_internal.h"

void clean_bw_init(struct clean_bitwriter *w, size_t cap)
{
	w->cap = cap;
	w->len = 0;
	w->used = 0;
}

void clean_bw_put(struct clean_bitwriter *w, uint8_t *__counted_by(cap) buf,
		size_t cap, uint32_t value, unsigned n)
{
	for (unsigned i = n; i-- > 0;) {
		uint8_t bit = (value >> i) & 1;

		if (w->used == 0) {
			if (w->len >= cap)
				return;	/* cannot happen with the fixed buffers */
			buf[w->len++] = 0;
		}
		buf[w->len - 1] |= (uint8_t)(bit << (7 - w->used));
		w->used = (w->used + 1) % 8;
	}
}

void clean_bw_code(struct clean_bitwriter *w, uint8_t *__counted_by(cap) buf,
		size_t cap, const struct clean_code *c)
{
	clean_bw_put(w, buf, cap, c->code, c->len);
}

void clean_bw_clear(struct clean_bitwriter *w)
{
	w->len = 0;
	w->used = 0;
}

void clean_bw_exp_golomb(struct clean_bitwriter *w, uint8_t *__counted_by(cap) buf,
		size_t cap, uint32_t n)
{
	uint32_t v = n + 1;
	unsigned len = 32 - (unsigned)__builtin_clz(v);

	clean_bw_put(w, buf, cap, 0, len - 1);
	clean_bw_put(w, buf, cap, v, len);
}

void clean_bw_bytes(struct clean_bitwriter *w, uint8_t *__counted_by(cap) buf,
		size_t cap, const uint8_t *__counted_by(n) b, size_t n)
{
	size_t take = n;

	if (w->used == 0) {
		if (w->len + take > cap)
			take = cap - w->len;
		memcpy(buf + w->len, b, take);
		w->len += take;
		return;
	}
	for (size_t i = 0; i < n; i++)
		clean_bw_put(w, buf, cap, b[i], 8);
}

size_t clean_bw_bit_len(const struct clean_bitwriter *w)
{
	return w->len * 8 - (w->used == 0 ? 0 : 8 - w->used);
}
