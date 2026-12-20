/* PCM to packets (codec-core.md §8.1–§8.8). */
#include <string.h>

#include "clean_internal.h"

static struct clean_rate rate_new(uint32_t b)
{
	struct clean_rate r = {b, b, b, b, b, b};

	return r;
}

__unsafe static void packetiser_zero(struct clean_packetiser *p)
{
	memset(p, 0, sizeof(*p));
}

void clean_packetiser_init(struct clean_packetiser *p, struct clean_params params,
		size_t packet_len, uint32_t bitrate)
{
	uint32_t lo, hi;

	packetiser_zero(p);
	clean_bitrate_range(params, &lo, &hi);
	if (bitrate < lo)
		bitrate = lo;
	if (bitrate > hi)
		bitrate = hi;
	clean_engine_init(&p->engine, params);
	clean_packer_init(&p->packer, params, packet_len);
	p->p_est = clean_pool(params, bitrate);
	p->rate = rate_new(bitrate);
}

void clean_packetiser_reset(struct clean_packetiser *p, struct clean_params params,
		size_t packet_len, uint32_t bitrate)
{
	uint32_t lo, hi;

	clean_bitrate_range(params, &lo, &hi);
	if (bitrate < lo)
		bitrate = lo;
	if (bitrate > hi)
		bitrate = hi;
	clean_engine_init(&p->engine, params);
	clean_packer_reset(&p->packer, params, packet_len);
	p->frame_len = 0;
	p->codes_len = 0;
	p->pad_hist = 0;
	p->pad1 = 0;
	p->pad2 = 0;
	p->has_pending_pad = 0;
	p->pending_pad = 0;
	p->ov_hist = 0;
	p->ov_prev = 0;
	p->p_est = clean_pool(params, bitrate);
	p->rate = rate_new(bitrate);
	p->carry_in = 0;
	p->packet_blocks = 0;
}

size_t clean_packetiser_packet_len(const struct clean_packetiser *p)
{
	return clean_packer_packet_len(&p->packer);
}

void clean_packetiser_set_bitrate(struct clean_packetiser *p, uint32_t bitrate)
{
	uint32_t lo, hi;

	clean_bitrate_range(clean_engine_params(&p->engine), &lo, &hi);
	if (bitrate < lo)
		bitrate = lo;
	if (bitrate > hi)
		bitrate = hi;
	p->rate = rate_new(bitrate);
}

static size_t frame_blocks(const struct clean_packetiser *p)
{
	return p->frame_len / clean_params_width(clean_engine_params(&p->engine));
}

static int64_t cap(const struct clean_packetiser *p)
{
	return (int64_t)(clean_packetiser_packet_len(p) - CLEAN_HEADER_BYTES);
}

static void frame_size(const struct clean_packetiser *p, size_t *req, int *close)
{
	int64_t space, hold, v, x;
	uint32_t nominal = p->rate.nominal, target = p->rate.target;
	int64_t q;

	if (clean_packer_is_open(&p->packer)) {
		space = cap(p) - (int64_t)(clean_packer_bit_len(&p->packer) / 8);
		hold = p->ov_hist;
	} else {
		int64_t carry = (int64_t)clean_packer_carry_len(&p->packer);

		space = cap(p) - carry;
		hold = carry + p->ov_hist;
	}
	v = space - hold + (p->pad_hist < 30 ? p->pad_hist : 30);
	if (v < 0) {
		*req = 8;
		*close = 1;
		return;
	}
	x = 8 * v;
	if (target > nominal) {
		int64_t k = (int64_t)(nominal / (target - nominal));

		if (k != 0)
			x += x / k;
	}
	q = x / (int64_t)p->p_est;
	if (q >= 48) {
		*req = 64;
		*close = 0;
	} else if (q <= 7) {
		*req = 8;
		*close = 1;
	} else if (q <= 15) {
		*req = 16;
		*close = 1;
	} else if (q <= 31) {
		*req = 32;
		*close = 1;
	} else {
		*req = 48;
		*close = 1;
	}
}

static void code_frame(struct clean_packetiser *p)
{
	struct clean_params params = clean_engine_params(&p->engine);
	size_t w = clean_params_width(params);
	size_t blocks = frame_blocks(p);
	uint8_t bits[CLEAN_MAX_WIDTH];
	int32_t recon[CLEAN_MAX_WIDTH];
	int first;

	memset(bits, 0, sizeof(bits));
	p->p_est = clean_allocate(params, p->rate.target, p->rate.nominal, p->frame,
			p->frame_len, bits);
	p->codes_len = p->frame_len;
	for (size_t off = 0; off + w <= p->frame_len; off += w)
		clean_engine_code(&p->engine, p->frame + off, bits, p->codes + off, recon);
	first = !clean_packer_is_open(&p->packer);
	if (first) {
		p->carry_in = clean_packer_carry_len(&p->packer);
		clean_packer_begin(&p->packer);
	}
	clean_packer_push_frame(&p->packer, bits, p->codes, p->codes_len);
	p->frame_len = 0;
	p->packet_blocks += blocks;
	if (first && p->has_pending_pad) {
		p->pad2 = p->pad1;
		p->pad1 = p->pending_pad;
		p->has_pending_pad = 0;
		p->pad_hist = (410 * (p->pad_hist + p->pad2) + 205 * p->pad1) >> 10;
	}
}

/* §8.1a, in unsigned 32-bit arithmetic, with `bytes` the packet's own bytes (W). */
static void rate_check(struct clean_packetiser *p, uint32_t bytes, uint32_t pad)
{
	uint32_t blocks = (uint32_t)p->packet_blocks;
	struct clean_params params;
	uint32_t per_s, pps, a_new, b_new, measured, v;

	if (blocks == 0)
		return;
	params = clean_engine_params(&p->engine);
	per_s = 2 * params.sample_rate /
		((uint32_t)clean_params_subbands(params) * blocks);
	pps = (per_s & 1) + (per_s >> 1);
#define SMOOTH(cur, prev, nbytes) \
	((410u * ((prev) + (cur)) + 1640u * (nbytes) * pps) >> 10)
	a_new = SMOOTH(p->rate.a, p->rate.ap, bytes + pad);
	p->rate.ap = p->rate.a;
	p->rate.a = a_new;
	b_new = SMOOTH(p->rate.bq, p->rate.bp, bytes);
	p->rate.bp = p->rate.bq;
	p->rate.bq = b_new;
#undef SMOOTH
	measured = a_new > p->rate.nominal ? a_new : b_new;
	v = p->rate.nominal - measured + p->rate.target;
	if (p->rate.nominal > v)
		p->rate.target = p->rate.nominal;
	else if (clean_params_subbands(params) == 8)
		p->rate.target = v < ((5 * p->rate.nominal) >> 2) ? v :
			((5 * p->rate.nominal) >> 2);
	else
		p->rate.target = v;
}

static size_t close_packet(struct clean_packetiser *p,
		uint8_t *__counted_by(CLEAN_MAX_PACKET) out)
{
	size_t written = clean_packer_bit_len(&p->packer) / 8;
	size_t pad = clean_packer_finish(&p->packer, out);
	int64_t carry = (int64_t)clean_packer_carry_len(&p->packer);
	uint32_t w;

	p->ov_hist = (410 * (p->ov_hist + p->ov_prev) + 205 * carry) >> 10;
	p->ov_prev = carry;
	p->pending_pad = (int64_t)pad;
	p->has_pending_pad = 1;
	w = (uint32_t)(written + CLEAN_HEADER_BYTES - p->carry_in);
	rate_check(p, w, (uint32_t)pad);
	p->carry_in = 0;
	p->packet_blocks = 0;
	return clean_packetiser_packet_len(p);
}

void clean_packetiser_encode(struct clean_packetiser *p,
		const int32_t *__counted_by(pcm_len) pcm, size_t pcm_len,
		uint8_t *__counted_by(CLEAN_MAX_PACKET) out, size_t *consumed,
		size_t *written)
{
	size_t w = clean_params_width(clean_engine_params(&p->engine));
	size_t pos = 0;

	for (;;) {
		size_t req, have;
		int close;

		frame_size(p, &req, &close);
		have = frame_blocks(p);
		if (have < req) {
			size_t take = req - have;
			int32_t x[CLEAN_MAX_WIDTH];

			if (take > (pcm_len - pos) / w)
				take = (pcm_len - pos) / w;
			take &= ~(size_t)1;
			for (size_t b = 0; b < take; b++) {
				clean_engine_analyse(&p->engine, pcm + pos + b * w, x);
				memcpy(p->frame + p->frame_len, x, w * sizeof(x[0]));
				p->frame_len += w;
			}
			pos += take * w;
			if (have + take < req) {
				*consumed = pos;
				*written = 0;
				return;
			}
		}
		code_frame(p);
		if (close || (int64_t)(clean_packer_bit_len(&p->packer) / 8) >= cap(p)) {
			*consumed = pos;
			*written = close_packet(p, out);
			return;
		}
	}
}

size_t clean_packetiser_flush(struct clean_packetiser *p,
		uint8_t *__counted_by(CLEAN_MAX_PACKET) out)
{
	if (p->frame_len == 0 && !clean_packer_is_open(&p->packer))
		return 0;
	if (p->frame_len != 0)
		code_frame(p);
	return close_packet(p, out);
}
