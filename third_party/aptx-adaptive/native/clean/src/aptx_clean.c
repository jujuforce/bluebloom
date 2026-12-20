/* Encoder wrapper and output framing (lib.rs, frame.rs). */
#include <stdlib.h>
#include <string.h>

#include "clean_internal.h"

struct aptx_encoder {
	struct clean_params params;
	uint32_t bitrate;
	struct clean_packetiser *_Owned _Nullable pkt;
	int have_pkt;
	size_t pkt_len;
};

static int check_window_len(size_t size)
{
	if (size < CLEAN_MIN_WINDOW || size > CLEAN_MAX_PACKET || (size & 3) != 0)
		return APTX_ERR_WINDOW;
	return APTX_OK;
}

static int check_window(size_t window_len)
{
	if (window_len < CLEAN_WINDOW_SLACK)
		return APTX_ERR_WINDOW;
	return check_window_len(window_len - CLEAN_WINDOW_SLACK);
}

static int use_packetiser(struct aptx_encoder *e, size_t size)
{
	if (!e->pkt)
		return APTX_ERR_UNSUPPORTED;
	if (!e->have_pkt) {
		clean_packetiser_init(e->pkt, e->params, size, e->bitrate);
		e->have_pkt = 1;
		e->pkt_len = size;
		return APTX_OK;
	}
	if (e->pkt_len != size)
		return APTX_ERR_WINDOW;
	return APTX_OK;
}

struct aptx_encoder *_Owned _Nullable aptx_encoder_new(struct aptx_config cfg, uint32_t bitrate)
{
	struct aptx_encoder *_Owned _Nullable e;
	struct clean_params params;

	if (cfg.channels != 2 || bitrate == 0)
		return NULL;
	if (clean_params_from_config(cfg, &params) != APTX_OK)
		return NULL;
	e = calloc(1, sizeof(*e));
	if (!e)
		return NULL;
	e->pkt = calloc(1, sizeof(*e->pkt));
	if (!e->pkt) {
		free(e);
		return NULL;
	}
	e->params = params;
	e->bitrate = bitrate;
	return e;
}

/* Config 1, the low-power create profile.  Only the vector tests build it. */
struct aptx_encoder *_Owned _Nullable aptx_encoder_new_low_power(struct aptx_config cfg, uint32_t bitrate)
{
	struct aptx_encoder *_Owned _Nullable e;

	if (cfg.channels != 2 || bitrate == 0)
		return NULL;
	if (cfg.sample_rate != 44100 && cfg.sample_rate != 48000)
		return NULL;
	e = calloc(1, sizeof(*e));
	if (!e)
		return NULL;
	e->pkt = calloc(1, sizeof(*e->pkt));
	if (!e->pkt) {
		free(e);
		return NULL;
	}
	e->params = clean_params_make(CLEAN_CFG1, cfg.sample_rate);
	e->bitrate = bitrate;
	return e;
}

void aptx_encoder_free(struct aptx_encoder *_Owned _Nullable e)
{
	if (!e)
		return;
	free(_Take(e->pkt));
	free(e);
}

int aptx_encoder_prepare(struct aptx_encoder *e, size_t packet_len)
{
	int r = check_window_len(packet_len);

	if (r != APTX_OK)
		return r;
	return use_packetiser(e, packet_len);
}

int clean_encoder_reset(struct aptx_encoder *e, struct aptx_config cfg, uint32_t bitrate,
		size_t packet_len)
{
	struct clean_params params;
	int r;

	if (cfg.channels != 2 || bitrate == 0)
		return APTX_ERR_UNSUPPORTED;
	r = clean_params_from_config(cfg, &params);
	if (r != APTX_OK)
		return r;
	r = check_window_len(packet_len);
	if (r != APTX_OK)
		return r;
	e->params = params;
	e->bitrate = bitrate;
	if (!e->pkt)
		return APTX_ERR_UNSUPPORTED;
	if (e->have_pkt) {
		clean_packetiser_reset(e->pkt, params, packet_len, bitrate);
		e->pkt_len = packet_len;
	} else {
		clean_packetiser_init(e->pkt, params, packet_len, bitrate);
		e->have_pkt = 1;
		e->pkt_len = packet_len;
	}
	return APTX_OK;
}

int aptx_encoder_reset(struct aptx_encoder *e, struct aptx_config cfg, uint32_t bitrate,
		size_t packet_len)
{
	return clean_encoder_reset(e, cfg, bitrate, packet_len);
}

int aptx_encoder_encode_packet(struct aptx_encoder *e,
		const int32_t *__counted_by(pcm_len) pcm, size_t pcm_len,
		uint8_t *__counted_by(window_len) window, size_t window_len,
		size_t *consumed, size_t *written)
{
	int r = check_window(window_len);
	size_t size;

	if (r != APTX_OK)
		return r;
	size = window_len - CLEAN_WINDOW_SLACK;
	r = use_packetiser(e, size);
	if (r != APTX_OK || !e->pkt)
		return r != APTX_OK ? r : APTX_ERR_UNSUPPORTED;
	clean_packetiser_encode(e->pkt, pcm, pcm_len, window, consumed, written);
	return APTX_OK;
}

int aptx_encoder_flush(struct aptx_encoder *e,
		uint8_t *__counted_by(window_len) window, size_t window_len,
		size_t *written)
{
	int r = check_window(window_len);
	size_t size;

	if (r != APTX_OK)
		return r;
	size = window_len - CLEAN_WINDOW_SLACK;
	r = use_packetiser(e, size);
	if (r != APTX_OK || !e->pkt)
		return r != APTX_OK ? r : APTX_ERR_UNSUPPORTED;
	*written = clean_packetiser_flush(e->pkt, window);
	return APTX_OK;
}

void aptx_encoder_set_bitrate(struct aptx_encoder *e, uint32_t bps)
{
	if (e->have_pkt && e->pkt)
		clean_packetiser_set_bitrate(e->pkt, bps);
	else
		e->bitrate = bps;
}

void aptx_frame_swap16(const uint8_t *__counted_by(len) src,
		uint8_t *__counted_by(len) dst, size_t len)
{
	size_t pairs = len / 2;

	for (size_t i = 0; i < pairs; i++) {
		uint8_t a = src[2 * i];
		uint8_t b = src[2 * i + 1];

		dst[2 * i] = b;
		dst[2 * i + 1] = a;
	}
	if (len & 1)
		dst[len - 1] = src[len - 1];
}
