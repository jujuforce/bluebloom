/* Frame packing: allocations, codewords and the pad trailer (codec-core.md §7). */
#include <string.h>

#include "clean_internal.h"

static uint32_t reduced(uint8_t b)
{
	return b > 1 ? (uint32_t)(b - 1) : (uint32_t)b;
}

/* The index is bounded by msb_mask and pair_shift by construction; the table
 * pointer is _Static, so the lookup is unchecked. */
__unsafe static void put_codeword(struct clean_bitwriter *w,
		uint8_t *__counted_by(cap) buf, size_t cap,
		const struct clean_codeword_entry *e, uint32_t idx)
{
	clean_bw_code(w, buf, cap,
			__unsafe_forge_single(const struct clean_code *, &e->table[idx]));
}


static void zero_escape(struct clean_bitwriter *w, uint8_t *__counted_by(cap) buf, size_t cap,
		const uint8_t *__counted_by(nbits) bits, size_t nbits, size_t blocks)
{
	for (size_t i = 0; i < nbits; i++)
		if (bits[i] != 0)
			return;
	clean_bw_put(w, buf, cap, (uint32_t)(blocks - 1), 8);
}

static void write_absolute(struct clean_bitwriter *w, uint8_t *__counted_by(cap) buf, size_t cap,
		struct clean_params params, const uint8_t *__counted_by(nbits) bits,
		size_t nbits, size_t blocks)
{
	int eight = clean_params_subbands(params) == 8;
	const int *pair_b = eight ? CLEAN_PAIR_TABLE_8BAND : CLEAN_PAIR_TABLE_4BAND;
	int escapes = clean_params_escapes(params);

	clean_bw_put(w, buf, cap, clean_params_alloc_header(params), 4);
	for (size_t m = 0; m < nbits / 2; m++) {
		const struct clean_code *table = pair_b[m] ? CLEAN_ABS_B : CLEAN_ABS_A;
		uint32_t a = reduced(bits[2 * m]);
		uint32_t b = reduced(bits[2 * m + 1]);

		if (escapes) {
			uint32_t ai = a < 8 ? a : 8;
			uint32_t bi = b < 8 ? b : 8;

			clean_bw_code(w, buf, cap, &table[(ai << 4) | bi]);
			if (a > 7)
				clean_bw_put(w, buf, cap, a - 8, 3);
			if (b > 7)
				clean_bw_put(w, buf, cap, b - 8, 3);
		} else {
			clean_bw_code(w, buf, cap, &table[(a << 4) | b]);
		}
	}
	if (escapes)
		zero_escape(w, buf, cap, bits, nbits, blocks);
}

static void write_diff(struct clean_bitwriter *w, uint8_t *__counted_by(cap) buf, size_t cap,
		struct clean_params params, const uint8_t *__counted_by(nbits) prev,
		const uint8_t *__counted_by(nbits) bits, size_t nbits, size_t blocks)
{
	int escapes = clean_params_escapes(params);

	for (size_t i = 0; i < nbits; i++) {
		int32_t v = (int32_t)reduced(bits[i]);
		size_t pv = reduced(prev[i]);
		const struct clean_code *table = CLEAN_DIFF[CLEAN_DIFF_INDEX[pv]];

		if (escapes) {
			int32_t lo = CLEAN_DIFF_RANGE[pv][0];
			int32_t hi = CLEAN_DIFF_RANGE[pv][1];
			int32_t cl = v < lo ? lo : (v > hi ? hi : v);

			clean_bw_code(w, buf, cap, &table[(cl - (int32_t)pv) & 15]);
			if (v <= lo)
				clean_bw_put(w, buf, cap, (uint32_t)(lo - v), 3);
			else if (v >= hi)
				clean_bw_put(w, buf, cap, (uint32_t)(v - hi), 3);
		} else {
			clean_bw_code(w, buf, cap, &table[(v - (int32_t)pv) & 15]);
		}
	}
	if (escapes)
		zero_escape(w, buf, cap, bits, nbits, blocks);
}

static uint8_t top_band_entry(struct clean_params params, size_t i, uint8_t b)
{
	if (clean_params_subbands(params) == 4 && b == 2 && i % 4 == 3)
		return 1;
	return b;
}

static void write_codewords(struct clean_bitwriter *w, uint8_t *__counted_by(cap) buf, size_t cap,
		struct clean_params params, const uint8_t *__counted_by(nbits) bits,
		size_t nbits, const int32_t *__counted_by(ncodes) codes, size_t ncodes)
{
	size_t width = clean_params_width(params);

	for (size_t off = 0; off + 2 * width <= ncodes; off += 2 * width) {
		const int32_t *b0 = codes + off;
		const int32_t *b1 = b0 + width;

		for (size_t i = 0; i < nbits; i++) {
			const struct clean_codeword_entry *e;
			int32_t q0, q1, h0, h1;

			if (bits[i] == 0)
				continue;
			e = &CLEAN_CODEWORD[top_band_entry(params, i, bits[i])];
			q0 = b0[i];
			q1 = b1[i];
			h0 = (q0 >> e->raw_lsbs) & e->msb_mask;
			h1 = (q1 >> e->raw_lsbs) & e->msb_mask;
						put_codeword(w, buf, cap, e,
					((uint32_t)h0 << e->pair_shift) | (uint32_t)h1);
			if (e->raw_lsbs > 0) {
				uint32_t m = (1u << e->raw_lsbs) - 1u;

				clean_bw_put(w, buf, cap, (uint32_t)q0 & m, e->raw_lsbs);
				clean_bw_put(w, buf, cap, (uint32_t)q1 & m, e->raw_lsbs);
			}
		}
	}
}

void clean_packer_init(struct clean_packer *p, struct clean_params params, size_t packet_len)
{
	memset(p, 0, sizeof(*p));
	p->params = params;
	p->packet_len = packet_len;
	clean_bw_init(&p->payload, sizeof(p->payload_buf));
	p->have_prev = 0;
	p->open = 0;
}

void clean_packer_reset(struct clean_packer *p, struct clean_params params, size_t packet_len)
{
	p->params = params;
	p->packet_len = packet_len;
	p->carry_len = 0;
	clean_bw_clear(&p->payload);
	p->have_prev = 0;
	p->open = 0;
}

void clean_packer_begin(struct clean_packer *p)
{
	clean_bw_clear(&p->payload);
	clean_bw_exp_golomb(&p->payload, p->payload_buf, sizeof(p->payload_buf), (uint32_t)p->carry_len);
	clean_bw_bytes(&p->payload, p->payload_buf, sizeof(p->payload_buf), p->carry, p->carry_len);
	p->have_prev = 0;
	p->open = 1;
}

int clean_packer_is_open(const struct clean_packer *p)
{
	return p->open;
}

size_t clean_packer_bit_len(const struct clean_packer *p)
{
	return clean_bw_bit_len(&p->payload);
}

static void write_frame(struct clean_packer *p,
		const uint8_t *__counted_by(nbits) bits, size_t nbits,
		const int32_t *__counted_by(ncodes) codes, size_t ncodes, size_t blocks)
{
	if (!p->have_prev)
		write_absolute(&p->payload, p->payload_buf, sizeof(p->payload_buf), p->params, bits, nbits, blocks);
	else
		write_diff(&p->payload, p->payload_buf, sizeof(p->payload_buf), p->params, p->prev, bits, nbits, blocks);
	write_codewords(&p->payload, p->payload_buf, sizeof(p->payload_buf), p->params, bits, nbits, codes, ncodes);
}

void clean_packer_push_frame(struct clean_packer *p, const uint8_t *__counted_by(CLEAN_MAX_WIDTH) bits,
		const int32_t *__counted_by(ncodes) codes, size_t ncodes)
{
	size_t width = clean_params_width(p->params);
	size_t blocks = ncodes / width;
	size_t nbits = width;

	if (!p->open)
		clean_packer_begin(p);
	write_frame(p, bits, nbits, codes, ncodes, blocks);
	memset(p->prev, 0, sizeof(p->prev));
	memcpy(p->prev, bits, nbits);
	p->have_prev = 1;
}

size_t clean_packer_finish(struct clean_packer *p, uint8_t *__counted_by(CLEAN_MAX_PACKET) out)
{
	size_t cap, n, pad_len;

	if (!p->open)
		clean_packer_begin(p);
	cap = p->packet_len - CLEAN_HEADER_BYTES;
	n = p->payload.len < cap ? p->payload.len : cap;
	out[0] = 0;
	out[1] = clean_params_frame_type(p->params);
	out[2] = (uint8_t)(p->packet_len / 4 - 3);
	memcpy(out + CLEAN_HEADER_BYTES, p->payload_buf, n);
	p->carry_len = p->payload.len - n;
	if (p->carry_len > 0)
		memcpy(p->carry, p->payload_buf + n, p->carry_len);
	pad_len = p->packet_len - CLEAN_HEADER_BYTES - n;
	if (pad_len > 0) {
		uint8_t *pad = out + CLEAN_HEADER_BYTES + n;
		size_t t = pad_len - 1;
		size_t ff = t / 255;
		size_t at = pad_len - 1 - ff;

		out[1] |= 0x80;
		memset(pad, 0, pad_len);
		pad[0] = 0x80;
		memset(pad + at + 1, 0xFF, ff);
		pad[at] = (uint8_t)(t % 255);
	}
	p->open = 0;
	return pad_len;
}

size_t clean_packer_packet_len(const struct clean_packer *p)
{
	return p->packet_len;
}

size_t clean_packer_carry_len(const struct clean_packer *p)
{
	return p->carry_len;
}
