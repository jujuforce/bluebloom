/* Arithmetic conventions (spec codec-core.md §0). */
#include "clean_internal.h"

int32_t clean_sat24(int64_t v)
{
	if (v < -(INT64_C(1) << 23))
		return -(1 << 23);
	if (v > (INT64_C(1) << 23) - 1)
		return (1 << 23) - 1;
	return (int32_t)v;
}

int32_t clean_sat32(int64_t v)
{
	if (v < INT32_MIN)
		return INT32_MIN;
	if (v > INT32_MAX)
		return INT32_MAX;
	return (int32_t)v;
}

int64_t clean_sat64(__int128 v)
{
	if (v < INT64_MIN)
		return INT64_MIN;
	if (v > INT64_MAX)
		return INT64_MAX;
	return (int64_t)v;
}

int32_t clean_add(int32_t a, int32_t b)
{
	int32_t r;

	if (__builtin_add_overflow(a, b, &r))
		return a < 0 ? INT32_MIN : INT32_MAX;
	return r;
}

int32_t clean_sub(int32_t a, int32_t b)
{
	int32_t r;

	if (__builtin_sub_overflow(a, b, &r))
		return a < 0 ? INT32_MIN : INT32_MAX;
	return r;
}

/* Convergent rounding by 2^n, half to even. */
int64_t clean_cr(int64_t v, unsigned n)
{
	int64_t t = ((v >> (n - 1)) + 1) >> 1;

	if ((v & ((INT64_C(1) << n) - 1)) == (INT64_C(1) << (n - 1)))
		t &= ~INT64_C(1);
	return t;
}

int32_t clean_cr32(int32_t v, unsigned n)
{
	return (int32_t)clean_cr(v, n);
}

/* sat24(lo32(CR23(v))), the most common rounding in the quantiser. */
int32_t clean_r23(int64_t v)
{
	return clean_sat24((int32_t)clean_cr(v, 23));
}

/* R64(v): round the high word. */
int32_t clean_r64(__int128 v)
{
	__int128 s = clean_sat64(v);

	s = (s + ((__int128)1 << 31)) >> 32;
	return clean_sat32((int64_t)s);
}

int32_t clean_sext24(int32_t v)
{
	return (int32_t)((uint32_t)v << 8) >> 8;
}
