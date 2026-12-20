/* Generated from the former Rust bundled_tables.rs by
 * .scratch/gen_clean_tables.py.  Do not edit by hand. */
#ifndef CLEAN_TABLES_H
#define CLEAN_TABLES_H

#include <stddef.h>
#include <stdint.h>
#include "safec.h"

struct clean_code {
	uint32_t code;
	uint8_t len;
};

struct clean_frontend {
	uint8_t add[2];
	uint8_t sub[2];
	uint8_t diff_out;
	uint32_t diff_const;
	uint8_t sum_out;
	uint32_t sum_const;
};

/* The three pointers name const arrays in clean_tables.c, so they are
 * _Static: the table itself is a global that never owns what it points at. */
struct clean_quant_table {
	const int32_t *_Static threshold;
	const int32_t *_Static dither;
	const int16_t *_Static incr;
	uint32_t len;
};

struct clean_codeword_entry {
	const struct clean_code *_Static __unsafe_indexable table;
	uint32_t pair_shift;
	uint32_t raw_lsbs;
	int32_t msb_mask;
	uint32_t len;
};

extern const int32_t CLEAN_OUTER_16[16];
extern const int32_t CLEAN_INNER_16[16];
extern const int32_t CLEAN_OUTER_12[12];
extern const int32_t CLEAN_INNER_12[12];
extern const int32_t CLEAN_PROTO_256[256];
extern const int32_t CLEAN_PROTO_128[128];
extern const int32_t CLEAN_LOG_TABLE[32];
extern const size_t CLEAN_TAPS_8BAND_48K[8];
extern const size_t CLEAN_TAPS_8BAND_96K[8];
extern const int8_t CLEAN_OFFSET_4BAND_DUAL_MONO[32];
extern const int8_t CLEAN_OFFSET_8BAND_DUAL_MONO[80];
extern const int8_t CLEAN_OFFSET_8BAND_DUAL_MONO_TONE[80];
extern const uint8_t CLEAN_MAX_BITS_4BAND_MAX[8];
extern const uint8_t CLEAN_MAX_BITS_4BAND_370[8];
extern const uint8_t CLEAN_MAX_BITS_4BAND_320[8];
extern const uint8_t CLEAN_MAX_BITS_8BAND_MAX[16];
extern const uint8_t CLEAN_MAX_BITS_8BAND_520[16];
extern const uint8_t CLEAN_MAX_BITS_8BAND_420[16];
extern const uint8_t CLEAN_MAX_BITS_8BAND_370[16];
extern const uint8_t CLEAN_MAX_BITS_8BAND_320[16];
extern const uint8_t CLEAN_MAX_BITS_8BAND_250[16];
extern const uint8_t CLEAN_MAX_BITS_8BAND_96K_MAX[16];
extern const uint8_t CLEAN_MAX_BITS_8BAND_96K_650[16];
extern const uint8_t CLEAN_MAX_BITS_8BAND_96K_600[16];
extern const uint8_t CLEAN_MAX_BITS_8BAND_96K_500[16];
extern const uint8_t CLEAN_MAX_BITS_8BAND_96K_420[16];
extern const int32_t CLEAN_DCT[7];
extern const size_t CLEAN_TAPS_4BAND[4];
extern const int CLEAN_PAIR_TABLE_8BAND[8];
extern const int CLEAN_PAIR_TABLE_4BAND[8];
extern const size_t CLEAN_DIFF_INDEX[16];
extern const struct clean_code CLEAN_T1[16];
extern const struct clean_code CLEAN_T2[16];
extern const struct clean_code CLEAN_T3[64];
extern const struct clean_code CLEAN_T4[256];
extern const struct clean_code CLEAN_ABS_A[138];
extern const struct clean_code CLEAN_ABS_B[138];
extern const struct clean_code CLEAN_DIFF[9][16];
extern const int32_t CLEAN_DIFF_RANGE[16][2];
extern const struct clean_frontend CLEAN_FRONTEND[4];
extern const struct clean_quant_table CLEAN_QUANT[8];
extern const struct clean_codeword_entry CLEAN_CODEWORD[17];

#endif
