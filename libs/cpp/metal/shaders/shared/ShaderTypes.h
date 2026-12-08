#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#if __STDC_HOSTED__ && __has_include(<simd/packed.h>)
#include <simd/packed.h>
#endif
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __METAL_VERSION__
typedef metal::texture2d<float, metal::access::read> TableTexture;
#else
#if !__STDC_HOSTED__ || !__has_include(<simd/packed.h>)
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
#endif

typedef struct packed_float3 {
    float x;
    float y;
    float z;
} packed_float3;

typedef struct TableTexture {
    uint64_t Handle;
} TableTexture;
#endif

typedef packed_float4 packed_quaternion;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct packed_float3x2 {
    packed_float2 Rows[3];
} packed_float3x2;

typedef struct packed_float4x4 {
    packed_float4 Rows[4];
} packed_float4x4;

typedef struct StepHeader {
    uint32_t Stride;
    uint32_t Reserved[3];
} StepHeader;

typedef struct GridOrigin {
    uint32_t X;
    uint32_t Y;
} GridOrigin;

typedef struct StepWindow {
    uint32_t Start;
    uint32_t End;
} StepWindow;

#ifdef __METAL_VERSION__
template <typename T>
struct Optional {
    T Value;
    bool HasValue;
};

static_assert(sizeof(TableTexture) == sizeof(uint64_t), "TableTexture size differs from MTLResourceID");
static_assert(sizeof(StepHeader) == 16, "StepHeader size differs from parameters alignment");
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto transform(const packed_float4x4 matrix) -> metal::float4x4 { return metal::float4x4(float4(matrix.Rows[0]), float4(matrix.Rows[1]), float4(matrix.Rows[2]), float4(matrix.Rows[3])); }

inline auto transform(const packed_float3x2 matrix) -> metal::float3x2 { return metal::float3x2(float2(matrix.Rows[0]), float2(matrix.Rows[1]), float2(matrix.Rows[2])); }

inline auto grid_position(const uint2 within, constant GridOrigin& origin) -> uint2 { return within + uint2(origin.X, origin.Y); }

inline auto unassociated(const float4 stored) -> float4 { return stored.a > 0.0F && stored.a < 1.0F ? float4(stored.rgb / stored.a, stored.a) : stored; }

inline auto associated(const float4 straight) -> float4 { return straight.a > 0.0F && straight.a < 1.0F ? float4(straight.rgb * straight.a, straight.a) : straight; }

template <typename Parameters>
inline auto parameters_of(const device uchar* const record) -> const device Parameters& {
    return *reinterpret_cast<const device Parameters*>(record + sizeof(StepHeader));
}

inline auto next_record(const device uchar* const record) -> const device uchar* { return record + reinterpret_cast<const device StepHeader*>(record)->Stride; }

template <typename Parameters>
inline auto records_after(const device Parameters& parameters) -> const device uchar* {
    return reinterpret_cast<const device uchar*>(&parameters) + (sizeof(Parameters) + sizeof(StepHeader) - 1) / sizeof(StepHeader) * sizeof(StepHeader);
}
#endif
