#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#if __STDC_HOSTED__ && __has_include(<simd/base.h>)
#ifdef __cplusplus
extern "C++" {
#endif
// IWYU pragma: begin_exports
#include <simd/common.h>
#include <simd/conversion.h>
#include <simd/geometry.h>
#include <simd/logic.h>
#include <simd/math.h>
#include <simd/matrix.h>
#include <simd/matrix_types.h>
#include <simd/packed.h>
#include <simd/quaternion.h>
#include <simd/simd.h>
#include <simd/types.h>
#include <simd/vector_make.h>
#include <simd/vector_types.h>
// IWYU pragma: end_exports
#ifdef __cplusplus
}
#endif
#elif !__STDC_HOSTED__ || !__has_include(<math.h>)
#include <stdint.h>

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct packed_float2 {
    float x;
    float y;
} packed_float2;

typedef struct packed_float4 {
    float x;
    float y;
    float z;
    float w;
} packed_float4;

typedef struct simd_float2 {
    alignas(2U * sizeof(float)) float x;
    float y;
} simd_float2;

typedef struct simd_uint2 {
    alignas(2U * sizeof(uint32_t)) uint32_t x;
    uint32_t y;
} simd_uint2;

typedef struct simd_half4 {
    alignas(4U * sizeof(_Float16)) _Float16 x;
    _Float16 y;
    _Float16 z;
    _Float16 w;
} simd_half4;

typedef struct simd_float3 {
    alignas(4U * sizeof(float)) float x;
    float y;
    float z;
} simd_float3;

typedef struct simd_float4 {
    alignas(4U * sizeof(float)) float x;
    float y;
    float z;
    float w;
} simd_float4;

#else
#include <stdint.h>

// --- [TYPES] ---------------------------------------------------------------------------

// --- [VECTORS]

#define VECTOR_TYPES(element, name) \
    typedef element simd_##name##1; \
    typedef __attribute__((__ext_vector_type__(2))) element simd_##name##2; \
    typedef __attribute__((__ext_vector_type__(3))) element simd_##name##3; \
    typedef __attribute__((__ext_vector_type__(4))) element simd_##name##4; \
    typedef __attribute__((__ext_vector_type__(8))) element simd_##name##8; \
    typedef __attribute__((__ext_vector_type__(16))) element simd_##name##16; \
    typedef __attribute__((__ext_vector_type__(2), __aligned__(__alignof__(element)))) element simd_packed_##name##2; \
    typedef __attribute__((__ext_vector_type__(4), __aligned__(__alignof__(element)))) element simd_packed_##name##4; \
    typedef __attribute__((__ext_vector_type__(8), __aligned__(__alignof__(element)))) element simd_packed_##name##8; \
    typedef __attribute__((__ext_vector_type__(16), __aligned__(__alignof__(element)))) element simd_packed_##name##16; \
    typedef simd_packed_##name##2 packed_##name##2; \
    typedef simd_packed_##name##4 packed_##name##4; \
    typedef simd_packed_##name##8 packed_##name##8; \
    typedef simd_packed_##name##16 packed_##name##16;

VECTOR_TYPES(char, char)
VECTOR_TYPES(unsigned char, uchar)
VECTOR_TYPES(short, short)
VECTOR_TYPES(unsigned short, ushort)
VECTOR_TYPES(int, int)
VECTOR_TYPES(unsigned int, uint)
VECTOR_TYPES(int64_t, long)
VECTOR_TYPES(uint64_t, ulong)
VECTOR_TYPES(_Float16, half)
VECTOR_TYPES(float, float)
VECTOR_TYPES(double, double)

#undef VECTOR_TYPES

// --- [MATRICES]

#define MATRIX_TYPES(name, rows) \
    typedef struct simd_##name##2##x##rows { simd_##name##rows columns[2]; } \
    simd_##name##2##x##rows; \
    typedef struct simd_##name##3##x##rows { simd_##name##rows columns[3]; } \
    simd_##name##3##x##rows; \
    typedef struct simd_##name##4##x##rows { simd_##name##rows columns[4]; } \
    simd_##name##4##x##rows;

MATRIX_TYPES(half, 2)
MATRIX_TYPES(half, 3)
MATRIX_TYPES(half, 4)
MATRIX_TYPES(float, 2)
MATRIX_TYPES(float, 3)
MATRIX_TYPES(float, 4)
MATRIX_TYPES(double, 2)
MATRIX_TYPES(double, 3)
MATRIX_TYPES(double, 4)

#undef MATRIX_TYPES

// --- [OPERATIONS] ----------------------------------------------------------------------

#define VECTOR_FUNCTION static inline __attribute__((__overloadable__))

// --- [CONSTRUCTION]

#define VECTOR_MAKERS(element, name) \
    VECTOR_FUNCTION simd_##name##2 simd_make_##name##2(element x, element y) { \
        const simd_##name##2 made = {x, y}; \
        return made; \
    } \
    VECTOR_FUNCTION simd_##name##2 simd_make_##name##2(simd_##name##2 xy) { return xy; } \
    VECTOR_FUNCTION simd_##name##2 simd_make_##name##2(simd_##name##3 whole) { return whole.xy; } \
    VECTOR_FUNCTION simd_##name##2 simd_make_##name##2(simd_##name##4 whole) { return whole.xy; } \
    VECTOR_FUNCTION simd_##name##3 simd_make_##name##3(element x, element y, element z) { \
        const simd_##name##3 made = {x, y, z}; \
        return made; \
    } \
    VECTOR_FUNCTION simd_##name##3 simd_make_##name##3(simd_##name##2 xy, element z) { \
        const simd_##name##3 made = {xy.x, xy.y, z}; \
        return made; \
    } \
    VECTOR_FUNCTION simd_##name##3 simd_make_##name##3(simd_##name##3 xyz) { return xyz; } \
    VECTOR_FUNCTION simd_##name##3 simd_make_##name##3(simd_##name##4 whole) { return whole.xyz; } \
    VECTOR_FUNCTION simd_##name##4 simd_make_##name##4(element x, element y, element z, element w) { \
        const simd_##name##4 made = {x, y, z, w}; \
        return made; \
    } \
    VECTOR_FUNCTION simd_##name##4 simd_make_##name##4(simd_##name##2 xy, element z, element w) { \
        const simd_##name##4 made = {xy.x, xy.y, z, w}; \
        return made; \
    } \
    VECTOR_FUNCTION simd_##name##4 simd_make_##name##4(simd_##name##2 xy, simd_##name##2 zw) { \
        const simd_##name##4 made = {xy.x, xy.y, zw.x, zw.y}; \
        return made; \
    } \
    VECTOR_FUNCTION simd_##name##4 simd_make_##name##4(simd_##name##3 xyz, element w) { \
        const simd_##name##4 made = {xyz.x, xyz.y, xyz.z, w}; \
        return made; \
    } \
    VECTOR_FUNCTION simd_##name##4 simd_make_##name##4(simd_##name##4 whole) { return whole; }

VECTOR_MAKERS(int, int)
VECTOR_MAKERS(unsigned int, uint)
VECTOR_MAKERS(float, float)
VECTOR_MAKERS(double, double)

#undef VECTOR_MAKERS

#define VECTOR_CONVERSIONS(from, count) \
    VECTOR_FUNCTION simd_float##count simd_float(simd_##from##count held) { return __builtin_convertvector(held, simd_float##count); } \
    VECTOR_FUNCTION simd_int##count simd_int(simd_##from##count held) { return __builtin_convertvector(held, simd_int##count); } \
    VECTOR_FUNCTION simd_uint##count simd_uint(simd_##from##count held) { return __builtin_convertvector(held, simd_uint##count); } \
    VECTOR_FUNCTION simd_double##count simd_double(simd_##from##count held) { return __builtin_convertvector(held, simd_double##count); }

VECTOR_CONVERSIONS(int, 2)
VECTOR_CONVERSIONS(int, 3)
VECTOR_CONVERSIONS(int, 4)
VECTOR_CONVERSIONS(uint, 2)
VECTOR_CONVERSIONS(uint, 3)
VECTOR_CONVERSIONS(uint, 4)
VECTOR_CONVERSIONS(float, 2)
VECTOR_CONVERSIONS(float, 3)
VECTOR_CONVERSIONS(float, 4)
VECTOR_CONVERSIONS(double, 2)
VECTOR_CONVERSIONS(double, 3)
VECTOR_CONVERSIONS(double, 4)

#undef VECTOR_CONVERSIONS

// --- [LANES]

#define VECTOR_LANES(element, type, lesser, greater) \
    VECTOR_FUNCTION type simd_min(type left, type right) { return lesser(left, right); } \
    VECTOR_FUNCTION type simd_max(type left, type right) { return greater(left, right); } \
    VECTOR_FUNCTION type simd_clamp(type held, type least, type most) { return simd_min(simd_max(held, least), most); } \
    VECTOR_FUNCTION element simd_reduce_min(type held) { return __builtin_reduce_min(held); } \
    VECTOR_FUNCTION element simd_reduce_max(type held) { return __builtin_reduce_max(held); }

VECTOR_LANES(int, simd_int2, __builtin_elementwise_min, __builtin_elementwise_max)
VECTOR_LANES(int, simd_int3, __builtin_elementwise_min, __builtin_elementwise_max)
VECTOR_LANES(int, simd_int4, __builtin_elementwise_min, __builtin_elementwise_max)
VECTOR_LANES(unsigned int, simd_uint2, __builtin_elementwise_min, __builtin_elementwise_max)
VECTOR_LANES(unsigned int, simd_uint3, __builtin_elementwise_min, __builtin_elementwise_max)
VECTOR_LANES(unsigned int, simd_uint4, __builtin_elementwise_min, __builtin_elementwise_max)
VECTOR_LANES(float, simd_float2, __builtin_elementwise_minnum, __builtin_elementwise_maxnum)
VECTOR_LANES(float, simd_float3, __builtin_elementwise_minnum, __builtin_elementwise_maxnum)
VECTOR_LANES(float, simd_float4, __builtin_elementwise_minnum, __builtin_elementwise_maxnum)
VECTOR_LANES(float, simd_float8, __builtin_elementwise_minnum, __builtin_elementwise_maxnum)
VECTOR_LANES(double, simd_double2, __builtin_elementwise_minnum, __builtin_elementwise_maxnum)
VECTOR_LANES(double, simd_double3, __builtin_elementwise_minnum, __builtin_elementwise_maxnum)
VECTOR_LANES(double, simd_double4, __builtin_elementwise_minnum, __builtin_elementwise_maxnum)

#undef VECTOR_LANES

#define VECTOR_TESTS(type) \
    VECTOR_FUNCTION bool simd_all(type held) { return __builtin_reduce_and(held) < 0; } \
    VECTOR_FUNCTION bool simd_any(type held) { return __builtin_reduce_or(held) < 0; } \
    VECTOR_FUNCTION type simd_abs(type held) { return __builtin_elementwise_abs(held); } \
    VECTOR_FUNCTION int simd_reduce_add(type held) { return __builtin_reduce_add(held); }

VECTOR_TESTS(simd_int2)
VECTOR_TESTS(simd_int3)
VECTOR_TESTS(simd_int4)

#undef VECTOR_TESTS

// --- [GEOMETRY]

#define VECTOR_SUMS(element) \
    VECTOR_FUNCTION element simd_reduce_add(simd_##element##2 held) { return held.x + held.y; } \
    VECTOR_FUNCTION element simd_reduce_add(simd_##element##3 held) { return held.x + held.y + held.z; } \
    VECTOR_FUNCTION element simd_reduce_add(simd_##element##4 held) { return simd_reduce_add(held.lo + held.hi); } \
    VECTOR_FUNCTION element simd_reduce_add(simd_##element##8 held) { return simd_reduce_add(held.lo + held.hi); }

VECTOR_SUMS(float)
VECTOR_SUMS(double)

#undef VECTOR_SUMS

#define VECTOR_GEOMETRY(element, type) \
    VECTOR_FUNCTION type simd_abs(type held) { return __builtin_elementwise_abs(held); } \
    VECTOR_FUNCTION element simd_dot(type left, type right) { return simd_reduce_add(left * right); } \
    VECTOR_FUNCTION element simd_length_squared(type held) { return simd_dot(held, held); } \
    VECTOR_FUNCTION element simd_length(type held) { return __builtin_elementwise_sqrt(simd_length_squared(held)); } \
    VECTOR_FUNCTION type simd_normalize(type held) { return held / simd_length(held); } \
    VECTOR_FUNCTION element simd_distance(type left, type right) { return simd_length(left - right); }

VECTOR_GEOMETRY(float, simd_float2)
VECTOR_GEOMETRY(float, simd_float3)
VECTOR_GEOMETRY(float, simd_float4)
VECTOR_GEOMETRY(float, simd_float8)
VECTOR_GEOMETRY(double, simd_double2)
VECTOR_GEOMETRY(double, simd_double3)
VECTOR_GEOMETRY(double, simd_double4)
VECTOR_GEOMETRY(double, simd_double8)

#undef VECTOR_GEOMETRY

VECTOR_FUNCTION simd_float3 simd_cross(simd_float3 left, simd_float3 right) { return left.yzx * right.zxy - left.zxy * right.yzx; }

VECTOR_FUNCTION simd_double3 simd_cross(simd_double3 left, simd_double3 right) { return left.yzx * right.zxy - left.zxy * right.yzx; }

// --- [MATRICES]

#define MATRIX_FUNCTIONS(rows) \
    VECTOR_FUNCTION simd_float2x##rows simd_matrix(simd_float##rows x, simd_float##rows y) { \
        const simd_float2x##rows made = {{x, y}}; \
        return made; \
    } \
    VECTOR_FUNCTION simd_float3x##rows simd_matrix(simd_float##rows x, simd_float##rows y, simd_float##rows z) { \
        const simd_float3x##rows made = {{x, y, z}}; \
        return made; \
    } \
    VECTOR_FUNCTION simd_float4x##rows simd_matrix(simd_float##rows x, simd_float##rows y, simd_float##rows z, simd_float##rows w) { \
        const simd_float4x##rows made = {{x, y, z, w}}; \
        return made; \
    } \
    VECTOR_FUNCTION simd_float##rows simd_mul(simd_float2x##rows held, simd_float2 at) { return held.columns[0] * at.x + held.columns[1] * at.y; } \
    VECTOR_FUNCTION simd_float##rows simd_mul(simd_float3x##rows held, simd_float3 at) { return held.columns[0] * at.x + held.columns[1] * at.y + held.columns[2] * at.z; } \
    VECTOR_FUNCTION simd_float##rows simd_mul(simd_float4x##rows held, simd_float4 at) { return held.columns[0] * at.x + held.columns[1] * at.y + held.columns[2] * at.z + held.columns[3] * at.w; }

MATRIX_FUNCTIONS(2)
MATRIX_FUNCTIONS(3)
MATRIX_FUNCTIONS(4)

#undef MATRIX_FUNCTIONS

VECTOR_FUNCTION simd_float2x2 simd_mul(simd_float2x2 left, simd_float2x2 right) { return simd_matrix(simd_mul(left, right.columns[0]), simd_mul(left, right.columns[1])); }

VECTOR_FUNCTION simd_float3x3 simd_mul(simd_float3x3 left, simd_float3x3 right) {
    return simd_matrix(simd_mul(left, right.columns[0]), simd_mul(left, right.columns[1]), simd_mul(left, right.columns[2]));
}

VECTOR_FUNCTION simd_float4x4 simd_mul(simd_float4x4 left, simd_float4x4 right) {
    return simd_matrix(simd_mul(left, right.columns[0]), simd_mul(left, right.columns[1]), simd_mul(left, right.columns[2]), simd_mul(left, right.columns[3]));
}

// --- [QUATERNIONS]

typedef struct simd_quatf {
    simd_float4 vector;
} simd_quatf;

VECTOR_FUNCTION simd_quatf simd_quaternion(simd_float4 xyzw) {
    const simd_quatf made = {xyzw};
    return made;
}

VECTOR_FUNCTION simd_float3 simd_act(simd_quatf turn, simd_float3 held) {
    const simd_float3 across = 2.0F * simd_cross(turn.vector.xyz, held);
    return held + turn.vector.w * across + simd_cross(turn.vector.xyz, across);
}

#undef VECTOR_FUNCTION

#endif

typedef struct packed_float3 {
    float x;
    float y;
    float z;
} packed_float3;
#endif

// --- [PACKED]

typedef packed_float4 packed_quaternion;

typedef struct packed_float3x2 {
    packed_float2 rows[3];
} packed_float3x2;

typedef struct packed_float3x3 {
    packed_float3 c0;
    packed_float3 c1;
    packed_float3 c2;
} packed_float3x3;

typedef struct packed_float4x4 {
    packed_float4 rows[4];
} packed_float4x4;

static_assert(sizeof(packed_float2) == 8U && alignof(packed_float2) == 4U);
static_assert(sizeof(packed_float3) == 12U && alignof(packed_float3) == 4U);
static_assert(sizeof(packed_float4) == 16U && alignof(packed_float4) == 4U);
static_assert(sizeof(packed_float3x2) == 24U && alignof(packed_float3x2) == 4U);
static_assert(sizeof(packed_float3x3) == 36U && alignof(packed_float3x3) == 4U);
static_assert(sizeof(packed_float4x4) == 64U && alignof(packed_float4x4) == 4U);
