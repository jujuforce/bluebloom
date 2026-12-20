/* Parity harness: C port of the former Rust vectors.rs.
 *
 * Drives the clean-room encoder (native/clean/include/aptx_clean.h) with the
 * reference packet loops and compares against tests/vectors/.  Every group
 * prints PASS or FAIL and, on a mismatch, the first differing packet and byte.
 *
 * pcm_len arguments are interleaved stereo i32 samples (frames * 2), matching
 * the Rust &[i32] slices.
 */
#include "aptx_clean.h"

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const char *vec_root = "../../tests/vectors";
static int g_pass, g_fail;
static int g_group_fail;

static char *vpath(const char *fmt, ...)
{
	static char buf[8][1024];
	static int slot;
	va_list ap;
	char *out = buf[slot++ & 7];

	va_start(ap, fmt);
	vsnprintf(out, sizeof buf[0], fmt, ap);
	va_end(ap);
	return out;
}

static uint8_t *read_file(const char *path, size_t *n)
{
	FILE *f = fopen(path, "rb");
	uint8_t *p;
	long sz;

	if (!f) {
		printf("  cannot open %s\n", path);
		return NULL;
	}
	if (fseek(f, 0, SEEK_END) != 0 || (sz = ftell(f)) < 0 ||
	    fseek(f, 0, SEEK_SET) != 0) {
		fclose(f);
		return NULL;
	}
	p = malloc((size_t)sz + 1);
	if (!p || fread(p, 1, (size_t)sz, f) != (size_t)sz) {
		free(p);
		fclose(f);
		return NULL;
	}
	fclose(f);
	p[sz] = 0;
	*n = (size_t)sz;
	return p;
}

static int32_t *read_s32(const char *path, size_t *n)
{
	size_t bytes;
	uint8_t *raw = read_file(path, &bytes);
	int32_t *v;

	if (!raw)
		return NULL;
	*n = bytes / 4;
	v = malloc(*n * sizeof *v + 1);
	if (!v) {
		free(raw);
		return NULL;
	}
	memcpy(v, raw, *n * sizeof *v);
	free(raw);
	return v;
}

/* One line per packet in a .sizes file; the forced flag is the last field. */
static uint8_t *read_forced(const char *path, size_t *n)
{
	size_t bytes, i, cap = 0;
	uint8_t *raw = read_file(path, &bytes), *flags = NULL;

	if (!raw)
		return NULL;
	*n = 0;
	for (i = 0; i < bytes;) {
		size_t j = i;
		int forced = 0;

		while (j < bytes && raw[j] != '\n')
			j++;
		if (j > i) {
			size_t k = j;
			while (k > i && (raw[k - 1] == ' ' || raw[k - 1] == '\r'))
				k--;
			forced = k > i && raw[k - 1] == '1' && k - 1 > i &&
				 raw[k - 2] == ' ';
			if (*n == cap) {
				cap = cap ? cap * 2 : 128;
				flags = realloc(flags, cap);
			}
			flags[(*n)++] = (uint8_t)forced;
		}
		i = j + 1;
	}
	free(raw);
	return flags;
}

struct result {
	uint8_t *packets;
	uint8_t *forced;
	size_t npackets, nbytes, cap, len;
};

static void res_reset(struct result *r, size_t len)
{
	free(r->packets);
	free(r->forced);
	memset(r, 0, sizeof *r);
	r->len = len;
}

static void res_add(struct result *r, const uint8_t *pkt, size_t len, int forced)
{
	if (r->npackets == r->cap) {
		r->cap = r->cap ? r->cap * 2 : 128;
		r->packets = realloc(r->packets, r->cap * len);
		r->forced = realloc(r->forced, r->cap);
		if (!r->packets || !r->forced) {
			printf("  out of memory\n");
			exit(1);
		}
	}
	memcpy(r->packets + r->npackets * len, pkt, len);
	r->forced[r->npackets] = (uint8_t)(forced != 0);
	r->npackets++;
	r->nbytes += len;
}

static int cmp_packets(const char *what, size_t len, const struct result *got,
		       const uint8_t *want, size_t want_n)
{
	size_t i, n = got->nbytes < want_n ? got->nbytes : want_n;

	for (i = 0; i < n; i++) {
		if (got->packets[i] != want[i]) {
			printf("  %s: first difference at packet %zu byte %zu"
			       " (got %02x want %02x)\n",
			       what, i / len, i % len, got->packets[i], want[i]);
			return 0;
		}
	}
	if (got->nbytes != want_n) {
		printf("  %s: %zu bytes (%zu packets), want %zu bytes (%zu packets)\n",
		       what, got->nbytes, got->nbytes / len, want_n,
		       len ? want_n / len : 0);
		return 0;
	}
	return 1;
}

static int cmp_forced(const char *what, const struct result *got,
		      const uint8_t *want, size_t want_n)
{
	size_t i, n = got->npackets < want_n ? got->npackets : want_n;

	for (i = 0; i < n; i++) {
		if (got->forced[i] != want[i]) {
			printf("  %s: forced flag differs at packet %zu"
			       " (got %u want %u)\n",
			       what, i, got->forced[i], want[i]);
			return 0;
		}
	}
	if (got->npackets != want_n) {
		printf("  %s: %zu packets, want %zu\n", what, got->npackets,
		       want_n);
		return 0;
	}
	return 1;
}

static void note(int ok, const char *fmt, ...)
{
	va_list ap;

	printf("  %s ", ok ? "ok  " : "FAIL");
	va_start(ap, fmt);
	vprintf(fmt, ap);
	va_end(ap);
	putchar('\n');
	if (!ok)
		g_group_fail = 1;
}

/* The wrapper_loop / parity_loop step, shared by the r2 and parity groups.
 * chunk and period are in interleaved samples. */
static int run_loop(struct aptx_encoder *enc, const int32_t *pcm, size_t pcm_n,
		    size_t chunk, size_t period, size_t len, uint32_t bitrate,
		    int ll, struct result *res, const char *what)
{
	size_t win_len = len + APTX_CLEAN_WINDOW_SLACK;
	int32_t *buf = malloc(pcm_n * sizeof *buf + sizeof *buf);
	uint8_t *window = calloc(1, win_len);
	int64_t consumed = 0, deficit = 0;
	size_t pos, buf_n = 0;
	int ok = 1;

	if (!buf || !window) {
		printf("  out of memory\n");
		exit(1);
	}
	res_reset(res, len);
	for (pos = 0; pos < pcm_n && ok; pos += chunk) {
		size_t cn = pcm_n - pos < chunk ? pcm_n - pos : chunk;
		size_t c = 0, w = 0;
		int due, forced = 0, rc;

		memcpy(buf + buf_n, pcm + pos, cn * sizeof *buf);
		buf_n += cn;
		rc = aptx_encoder_encode_packet(enc, buf, buf_n, window, win_len,
						&c, &w);
		if (rc != APTX_OK || c > buf_n) {
			printf("  %s: encode_packet rc=%d consumed=%zu of %zu\n",
			       what, rc, c, buf_n);
			ok = 0;
			break;
		}
		memmove(buf, buf + c, (buf_n - c) * sizeof *buf);
		buf_n -= c;
		consumed += (int64_t)c;
		due = consumed >= (int64_t)period + deficit;
		if (w == 0) {
			if (!due)
				continue;
			forced = 1;
			rc = aptx_encoder_flush(enc, window, win_len, &w);
			if (rc != APTX_OK) {
				printf("  %s: flush rc=%d\n", what, rc);
				ok = 0;
				break;
			}
		}
		if (w != len) {
			printf("  %s: wrote %zu bytes, want %zu\n", what, w, len);
			ok = 0;
			break;
		}
		res_add(res, window, len, forced);
		deficit += (int64_t)period - consumed;
		consumed = 0;
		if (ll)
			deficit = 0;
		aptx_encoder_set_bitrate(enc, deficit > 96 ? bitrate - bitrate / 4
							   : bitrate);
	}
	free(buf);
	free(window);
	return ok;
}

static struct aptx_encoder *make_encoder(struct aptx_config cfg, uint32_t bitrate,
					 int low_power)
{
	if (low_power)
		return aptx_encoder_new_low_power(cfg, bitrate);
	return aptx_encoder_new(cfg, bitrate);
}

static struct aptx_config mkcfg(enum aptx_profile profile, enum aptx_level level,
				uint32_t rate)
{
	struct aptx_config cfg = { profile, rate, 2, level };

	return cfg;
}

/* r2_vectors_r1_from_pcm / r2_vectors_r2_from_pcm */
static void check_r2(const char *name, enum aptx_level level)
{
	const char *tag = level == APTX_LEVEL_R1 ? "r1" : "r2";
	char what[128];
	size_t pcm_n, want_n, forced_n;
	int32_t *pcm;
	uint8_t *want, *want_forced;
	struct result got = { 0 };
	static const size_t blocks[] = { 672, 48 };
	size_t b;

	snprintf(what, sizeof what, "%s.%s", name, tag);
	pcm = read_s32(vpath("%s/r2/%s.s32le", vec_root, name), &pcm_n);
	want = read_file(vpath("%s/r2/%s.bin", vec_root, what), &want_n);
	want_forced = read_forced(vpath("%s/r2/%s.sizes", vec_root, what),
				  &forced_n);
	if (!pcm || !want || !want_forced) {
		note(0, "%s: missing vector", what);
		goto out;
	}
	for (b = 0; b < sizeof blocks / sizeof blocks[0]; b++) {
		struct aptx_encoder *enc =
			make_encoder(mkcfg(APTX_PROFILE_HQ, level, 48000), 364000,
				     0);
		int ok;

		if (!enc) {
			note(0, "%s: encoder_new failed", what);
			goto out;
		}
		ok = run_loop(enc, pcm, pcm_n, blocks[b] * 2, 1344, 656, 364000,
			      0, &got, what);
		aptx_encoder_free(enc);
		if (ok)
			ok = cmp_packets(what, 656, &got, want, want_n);
		if (ok)
			ok = cmp_forced(what, &got, want_forced, forced_n);
		note(ok, "%s (%zu-frame blocks)", what, blocks[b]);
	}
out:
	free(pcm);
	free(want);
	free(want_forced);
	res_reset(&got, 0);
}

static void group_r2(void)
{
	static const char *names[] = { "silence", "sine1k", "noise" };
	size_t i;

	printf("== r2 vectors (R1 and R2 from PCM)\n");
	g_group_fail = 0;
	for (i = 0; i < 3; i++)
		check_r2(names[i], APTX_LEVEL_R1);
	for (i = 0; i < 3; i++)
		check_r2(names[i], APTX_LEVEL_R2);
	printf("%s r2 vectors\n", g_group_fail ? "FAIL" : "PASS");
	g_group_fail ? g_fail++ : g_pass++;
}

/* parity_vectors */
struct run {
	char name[64];
	int low_power;
	struct aptx_config cfg;
	uint32_t bitrate, period_ms;
	size_t len, chunk_frames;
	int ll;
};

static size_t parse_runs(struct run **out)
{
	size_t bytes, n = 0, cap = 0;
	uint8_t *raw = read_file(vpath("%s/parity/runs.txt", vec_root), &bytes);
	struct run *runs = NULL;
	char *line, *save;

	if (!raw)
		return 0;
	for (line = strtok_r((char *)raw, "\n", &save); line;
	     line = strtok_r(NULL, "\n", &save)) {
		char lvl[8];
		unsigned profile, rate, bitrate, period, pkt, chunk, ll;
		struct run r;

		if (line[0] == '#' || !*line)
			continue;
		if (sscanf(line, "%63s %7s %u %u %u %u %u %u %u", r.name, lvl,
			   &profile, &rate, &bitrate, &period, &pkt, &chunk,
			   &ll) != 9) {
			printf("  bad runs.txt line: %s\n", line);
			continue;
		}
		r.low_power = profile == 1;
		r.cfg = mkcfg(profile == 3 ? APTX_PROFILE_HQ : APTX_PROFILE_LL,
			      lvl[1] == '1' ? APTX_LEVEL_R1 : APTX_LEVEL_R2,
			      rate);
		r.bitrate = bitrate;
		r.period_ms = period;
		r.len = pkt;
		r.chunk_frames = chunk;
		r.ll = ll == 1;
		if (n == cap) {
			cap = cap ? cap * 2 : 64;
			runs = realloc(runs, cap * sizeof *runs);
		}
		runs[n++] = r;
	}
	free(raw);
	*out = runs;
	return n;
}

static void group_parity(void)
{
	struct run *runs = NULL;
	size_t nruns, i, pcm_n, want_n, forced_n;
	int32_t *pcm = NULL;
	uint32_t pcm_rate = 0;
	struct result got = { 0 };
	int failed = 0;

	printf("== parity vectors (runs.txt)\n");
	g_group_fail = 0;
	nruns = parse_runs(&runs);
	printf("  %zu runs\n", nruns);
	for (i = 0; i < nruns; i++) {
		const struct run *r = &runs[i];
		struct aptx_encoder *enc;
		uint8_t *want, *want_forced;
		size_t period;
		int ok;

		if (r->cfg.sample_rate != pcm_rate) {
			free(pcm);
			pcm = read_s32(vpath("%s/parity/mix%u.s32le", vec_root,
					     r->cfg.sample_rate),
				       &pcm_n);
			pcm_rate = r->cfg.sample_rate;
		}
		want = read_file(vpath("%s/parity/%s.bin", vec_root, r->name),
				 &want_n);
		want_forced = read_forced(
			vpath("%s/parity/%s.sizes", vec_root, r->name),
			&forced_n);
		if (!pcm || !want || !want_forced) {
			note(0, "%s: missing vector", r->name);
			free(want);
			free(want_forced);
			failed++;
			continue;
		}
		enc = make_encoder(r->cfg, r->bitrate, r->low_power);
		if (!enc) {
			note(0, "%s: encoder_new failed", r->name);
			free(want);
			free(want_forced);
			failed++;
			continue;
		}
		period = (size_t)((int64_t)r->period_ms * r->cfg.sample_rate * 2 /
				  1000);
		ok = run_loop(enc, pcm, pcm_n, r->chunk_frames * 2, period,
			      r->len, r->bitrate, r->ll, &got, r->name);
		aptx_encoder_free(enc);
		if (ok)
			ok = cmp_packets(r->name, r->len, &got, want, want_n);
		if (ok)
			ok = cmp_forced(r->name, &got, want_forced, forced_n);
		note(ok, "%s", r->name);
		if (!ok)
			failed++;
		free(want);
		free(want_forced);
	}
	free(pcm);
	res_reset(&got, 0);
	free(runs);
	printf("%s parity vectors: %zu/%zu runs\n", failed ? "FAIL" : "PASS",
	       nruns - (size_t)failed, nruns);
	failed ? g_fail++ : g_pass++;
}

/* stages_* */
static void check_stage(const char *name, struct aptx_config cfg,
			uint32_t bitrate, int low_power)
{
	char dir[512];
	size_t pcm_n, want_n, meta_n, len, win_len, pos = 0;
	int32_t *pcm;
	uint8_t *want, *meta, *window;
	struct aptx_encoder *enc;
	struct result got = { 0 };
	int ok = 1;

	snprintf(dir, sizeof dir, "%s/stages/%s", vec_root, name);
	pcm = read_s32(vpath("%s/pcm_in.s32", dir), &pcm_n);
	want = read_file(vpath("%s/packets.bin", dir), &want_n);
	meta = read_file(vpath("%s/meta.json", dir), &meta_n);
	if (!pcm || !want || !meta) {
		note(0, "%s: missing vector", name);
		goto out;
	}
	{
		char *p = strstr((char *)meta, "\"packet_len\": ");

		if (!p || meta_n == 0) {
			note(0, "%s: no packet_len in meta.json", name);
			goto out;
		}
		len = strtoul(p + 14, NULL, 10);
	}
	enc = make_encoder(cfg, bitrate, low_power);
	if (!enc) {
		note(0, "%s: encoder_new failed", name);
		goto out;
	}
	win_len = len + APTX_CLEAN_WINDOW_SLACK;
	window = calloc(1, win_len);
	res_reset(&got, len);
	while (got.nbytes < want_n) {
		size_t c = 0, w = 0;
		int rc = aptx_encoder_encode_packet(enc, pcm + pos, pcm_n - pos,
						    window, win_len, &c, &w);

		if (rc != APTX_OK || c > pcm_n - pos) {
			printf("  %s: encode_packet rc=%d\n", name, rc);
			ok = 0;
			break;
		}
		pos += c;
		if (w == 0)
			break;
		if (w != len) {
			printf("  %s: wrote %zu bytes, want %zu\n", name, w, len);
			ok = 0;
			break;
		}
		res_add(&got, window, len, 0);
	}
	if (ok)
		ok = cmp_packets(name, len, &got, want, want_n);
	if (ok && pos != pcm_n) {
		printf("  %s: consumed %zu samples, want %zu\n", name, pos, pcm_n);
		ok = 0;
	}
	note(ok, "%s (%zu-byte packets, %zu consumed)", name, len, pos);
	aptx_encoder_free(enc);
	free(window);
out:
	free(pcm);
	free(want);
	free(meta);
	res_reset(&got, 0);
}

static void group_stages(void)
{
	printf("== stage vectors\n");
	g_group_fail = 0;
	check_stage("cfg0_48k_noise", mkcfg(APTX_PROFILE_HQ, APTX_LEVEL_R1, 48000),
		    364000, 0);
	check_stage("cfg0_48k_sine", mkcfg(APTX_PROFILE_HQ, APTX_LEVEL_R1, 48000),
		    364000, 0);
	check_stage("cfg1_48k_noise", mkcfg(APTX_PROFILE_LL, APTX_LEVEL_R1, 48000),
		    279000, 1);
	check_stage("cfg3_48k_noise", mkcfg(APTX_PROFILE_HQ, APTX_LEVEL_R2, 48000),
		    420000, 0);
	check_stage("cfg3_48k_sine", mkcfg(APTX_PROFILE_HQ, APTX_LEVEL_R2, 48000),
		    420000, 0);
	check_stage("cfg3_96k_noise", mkcfg(APTX_PROFILE_HQ, APTX_LEVEL_R2, 96000),
		    420000, 0);
	printf("%s stage vectors\n", g_group_fail ? "FAIL" : "PASS");
	g_group_fail ? g_fail++ : g_pass++;
}

/* stream_ll_matches_parity */
static void check_stream_ll(const char *name, enum aptx_level level, uint32_t rate,
			    size_t chunk_frames)
{
	size_t pcm_n, want_n, pos;
	int32_t *pcm;
	uint8_t *want, out[1024], pkt[1024];
	struct aptx_config cfg = mkcfg(APTX_PROFILE_LL, level, rate);
	struct aptx_row row;
	struct aptx_stream *s;
	struct result got = { 0 };
	uint32_t kbps = level == APTX_LEVEL_R1 ? 265 : 270;
	int ok = 1;

	pcm = read_s32(vpath("%s/parity/mix%u.s32le", vec_root, rate), &pcm_n);
	want = read_file(vpath("%s/parity/%s.bin", vec_root, name), &want_n);
	if (!pcm || !want) {
		note(0, "%s: missing vector", name);
		goto out;
	}
	if (aptx_table_row_for(cfg, 895, &row) != APTX_OK) {
		note(0, "%s: table_row_for failed", name);
		goto out;
	}
	if (row.bitrate != kbps * 1000 || row.period_ms != 10 ||
	    row.packet_bytes != 348) {
		note(0, "%s: row %u/%u/%zu, want %u/10/348", name, row.bitrate,
		     row.period_ms, row.packet_bytes, kbps * 1000);
		goto out;
	}
	s = aptx_stream_new(cfg, 895);
	if (!s) {
		note(0, "%s: stream_new failed", name);
		goto out;
	}
	aptx_stream_set_budget(s, row.packet_bytes);
	res_reset(&got, 348);
	for (pos = 0; pos < pcm_n; pos += chunk_frames * 2) {
		size_t cn = pcm_n - pos < chunk_frames * 2 ? pcm_n - pos
							   : chunk_frames * 2;
		size_t w = 0;

		if (aptx_stream_push(s, pcm + pos, cn, out, sizeof out, &w) !=
		    APTX_OK) {
			printf("  %s: push failed\n", name);
			ok = 0;
			break;
		}
		if (!w)
			continue;
		aptx_frame_swap16(out, pkt, w);
		res_add(&got, pkt, w, 0);
	}
	if (ok)
		ok = cmp_packets(name, 348, &got, want, want_n);
	note(ok, "%s (%u Hz, %zu-frame chunks)", name, rate, chunk_frames);
	aptx_stream_free(s);
out:
	free(pcm);
	free(want);
	res_reset(&got, 0);
}

static void group_stream_ll(void)
{
	printf("== stream LL against parity\n");
	g_group_fail = 0;
	check_stream_ll("c0_48k_ll", APTX_LEVEL_R1, 48000, 48);
	check_stream_ll("c0_44k_ll", APTX_LEVEL_R1, 44100, 44);
	check_stream_ll("c4_48k_i1_L3", APTX_LEVEL_R2, 48000, 48);
	check_stream_ll("c4_44k_i1_L3", APTX_LEVEL_R2, 44100, 44);
	printf("%s stream LL\n", g_group_fail ? "FAIL" : "PASS");
	g_group_fail ? g_fail++ : g_pass++;
}

/* levels_* */
struct step {
	size_t k;
	uint8_t level;
};

static const struct step LEVEL_SCHEDULE[] = {
	{ 10, 2 }, { 20, 1 }, { 30, 2 }, { 40, 3 }, { 50, 4 },
};
static const struct step FAST_SCHEDULE[] = {
	{ 1, 4 },  { 2, 3 },  { 3, 2 },  { 4, 3 },  { 5, 4 },  { 6, 2 },
	{ 7, 4 },  { 9, 3 },  { 11, 2 }, { 12, 4 }, { 13, 3 },
};

static int cmp_sizes(const char *what, char **lines, size_t n, const char *path)
{
	size_t bytes, i = 0, nwant = 0;
	uint8_t *raw = read_file(path, &bytes);
	char *save, *line;
	int ok = 1;

	if (!raw)
		return 0;
	for (line = strtok_r((char *)raw, "\n", &save); line;
	     line = strtok_r(NULL, "\n", &save)) {
		size_t k = strlen(line);
		char copy[128], *f1, *f2, *f3;

		while (k && (line[k - 1] == '\r' || line[k - 1] == ' '))
			line[--k] = 0;
		if (!k)
			continue;
		snprintf(copy, sizeof copy, "%s", line);
		f1 = strtok(copy, " ");
		f2 = f1 ? strtok(NULL, " ") : NULL;
		f3 = f2 ? strtok(NULL, " ") : NULL;
		if (!f3 || strcmp(f3, "1") != 0) {
			printf("  %s: want line %zu is not forced\n", what,
			       nwant);
			ok = 0;
		}
		if (i >= n) {
			printf("  %s: got %zu lines, want more\n", what, n);
			ok = 0;
			break;
		}
		if (strcmp(lines[i], line) != 0) {
			printf("  %s: sizes line %zu: got \"%s\" want \"%s\"\n",
			       what, i, lines[i], line);
			ok = 0;
			break;
		}
		i++;
		nwant++;
	}
	if (ok && nwant != n) {
		printf("  %s: %zu sizes lines, want %zu\n", what, n, nwant);
		ok = 0;
	}
	free(raw);
	return ok;
}

static void check_levels_with(const char *name, uint32_t rate,
			      size_t chunk_frames, int map1,
			      const struct step *sched, size_t nsched, int now)
{
	size_t pcm_n, want_n, pos, nl = 0, lcap = 0;
	int32_t *pcm;
	uint8_t *want;
	char **lines = NULL;
	struct aptx_config cfg = mkcfg(APTX_PROFILE_HQ, APTX_LEVEL_R1, rate);
	struct aptx_row row;
	struct aptx_stream *s = NULL;
	struct result got = { 0 };
	char label[128];
	int ok = 1;

	snprintf(label, sizeof label, "%s%s", name, now ? " (applied now)" : "");
	pcm = read_s32(vpath("%s/parity/mix%u.s32le", vec_root, rate), &pcm_n);
	want = read_file(vpath("%s/levels/%s.bin", vec_root, name), &want_n);
	if (!pcm || !want) {
		note(0, "%s: missing vector", label);
		goto out;
	}
	if (aptx_table_row_for(cfg, 895, &row) != APTX_OK ||
	    row.bitrate != 364000 || row.packet_bytes != 656) {
		note(0, "%s: unexpected table row", label);
		goto out;
	}
	s = aptx_stream_new(cfg, 895);
	if (!s) {
		note(0, "%s: stream_new failed", label);
		goto out;
	}
	aptx_stream_set_budget(s, row.packet_bytes);
	aptx_stream_set_map_level_1(s, map1);
	res_reset(&got, 656);
	for (pos = 0; pos < pcm_n; pos += chunk_frames * 2) {
		size_t cn = pcm_n - pos < chunk_frames * 2 ? pcm_n - pos
							   : chunk_frames * 2;
		uint8_t out[1024], pkt[1024];
		size_t n = got.npackets, w = 0, j;
		uint8_t level = aptx_stream_level(s);
		size_t p = aptx_stream_samples_per_packet(s);

		if (!now) {
			for (j = 0; j < nsched; j++)
				if (sched[j].k == n + 1 &&
				    !aptx_stream_request_level(s, sched[j].level)) {
					printf("  %s: request level %u failed\n",
					       label, sched[j].level);
					ok = 0;
				}
		}
		if (aptx_stream_push(s, pcm + pos, cn, out, sizeof out, &w) !=
		    APTX_OK) {
			printf("  %s: push failed\n", label);
			ok = 0;
			break;
		}
		if (!w)
			continue;
		aptx_frame_swap16(out, pkt, w);
		res_add(&got, pkt, w, 0);
		if (nl == lcap) {
			lcap = lcap ? lcap * 2 : 128;
			lines = realloc(lines, lcap * sizeof *lines);
			if (!lines) {
				printf("  out of memory\n");
				exit(1);
			}
		}
		lines[nl] = malloc(96);
		snprintf(lines[nl], 96, "%zu %zu 1 %u %zu %d", n, w, level, p,
			 aptx_stream_deficit(s));
		nl++;
		if (now) {
			for (j = 0; j < nsched; j++)
				if (sched[j].k == n + 1) {
					if (!aptx_stream_request_level(
						    s, sched[j].level) ||
					    !aptx_stream_apply_level_now(s)) {
						printf("  %s: apply level %u"
						       " failed\n",
						       label, sched[j].level);
						ok = 0;
					}
				}
		}
	}
	if (!ok)
		goto out;
	if (!cmp_packets(label, 656, &got, want, want_n))
		ok = 0;
	else if (!cmp_sizes(label, lines, nl,
			    vpath("%s/levels/%s.sizes", vec_root, name)))
		ok = 0;
	note(ok, "%s", label);
out:
	while (nl)
		free(lines[--nl]);
	free(lines);
	if (s)
		aptx_stream_free(s);
	free(pcm);
	free(want);
	res_reset(&got, 0);
}

static void check_levels(const char *name, uint32_t rate, size_t chunk_frames,
			 int map1, const struct step *sched, size_t nsched)
{
	check_levels_with(name, rate, chunk_frames, map1, sched, nsched, 0);
	check_levels_with(name, rate, chunk_frames, map1, sched, nsched, 1);
}

static void group_levels(void)
{
	size_t n = sizeof LEVEL_SCHEDULE / sizeof LEVEL_SCHEDULE[0];

	printf("== level change vectors\n");
	g_group_fail = 0;
	check_levels("lv_48k_ref", 48000, 48, 1, LEVEL_SCHEDULE, n);
	check_levels("lv_48k_raw1", 48000, 48, 0, LEVEL_SCHEDULE, n);
	check_levels("lv_44k_ref", 44100, 44, 1, LEVEL_SCHEDULE, n);
	check_levels("lv_48k_fast", 48000, 48, 1, FAST_SCHEDULE,
		     sizeof FAST_SCHEDULE / sizeof FAST_SCHEDULE[0]);
	printf("%s level vectors\n", g_group_fail ? "FAIL" : "PASS");
	g_group_fail ? g_fail++ : g_pass++;
}

int main(int argc, char **argv)
{
	if (argc > 1)
		vec_root = argv[1];
	printf("vectors: %s\n\n", vec_root);
	group_r2();
	group_parity();
	group_stages();
	group_stream_ll();
	group_levels();
	printf("\n%d groups passed, %d failed\n", g_pass, g_fail);
	return g_fail ? 1 : 0;
}
