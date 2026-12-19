#pragma once

#include "../shading/primitives.h"

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "../shading/blend.h"
#include "../shading/fields.h"
#include "bezier.h"
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum vector_fill_rule : uint16_t { vector_fill_rule_non_zero = 0U, vector_fill_rule_even_odd = 1U } vector_fill_rule;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct vector_tile_uniforms {
    simd_float4 background_color;
    uint32_t viewport_width;
    uint32_t viewport_height;
    uint32_t tile_size;
    uint32_t primitive_count;
} vector_tile_uniforms;

typedef struct vector_primitive {
    simd_float4 bounds;
    simd_float4 fill_color;
    simd_float4 stroke_color;
    uint32_t point_offset;
    uint32_t quad_count;
    float stroke_width;
    vector_fill_rule fill_rule;
    uint16_t blend_mode;
    metal_table_texture fill_image;
    metal_table_texture stroke_image;
} vector_primitive;

typedef struct vector_clip {
    simd_float4 bounds;
    uint32_t point_offset;
    uint32_t quad_count;
    float opacity;
    vector_fill_rule fill_rule;
} vector_clip;

typedef struct vector_clip_span {
    uint32_t offset;
    uint32_t count;
} vector_clip_span;

typedef struct vector_tile_range {
    simd_uint2 first;
    simd_uint2 extent;
} vector_tile_range;

typedef struct vector_tile_bin {
    uint32_t offset;
    uint32_t count;
} vector_tile_bin;

static_assert(sizeof(vector_tile_uniforms) == 32U);
static_assert(alignof(vector_tile_uniforms) == 16U);
static_assert(__builtin_offsetof(vector_tile_uniforms, background_color) == 0U);
static_assert(__builtin_offsetof(vector_tile_uniforms, viewport_width) == 16U);
static_assert(__builtin_offsetof(vector_tile_uniforms, viewport_height) == 20U);
static_assert(__builtin_offsetof(vector_tile_uniforms, tile_size) == 24U);
static_assert(__builtin_offsetof(vector_tile_uniforms, primitive_count) == 28U);
static_assert(sizeof(vector_primitive) == 80U);
static_assert(alignof(vector_primitive) == 16U);
static_assert(__builtin_offsetof(vector_primitive, bounds) == 0U);
static_assert(__builtin_offsetof(vector_primitive, fill_color) == 16U);
static_assert(__builtin_offsetof(vector_primitive, stroke_color) == 32U);
static_assert(__builtin_offsetof(vector_primitive, point_offset) == 48U);
static_assert(__builtin_offsetof(vector_primitive, quad_count) == 52U);
static_assert(__builtin_offsetof(vector_primitive, stroke_width) == 56U);
static_assert(__builtin_offsetof(vector_primitive, fill_rule) == 60U);
static_assert(__builtin_offsetof(vector_primitive, blend_mode) == 62U);
static_assert(__builtin_offsetof(vector_primitive, fill_image) == 64U);
static_assert(__builtin_offsetof(vector_primitive, stroke_image) == 72U);
static_assert(sizeof(vector_clip) == 32U);
static_assert(alignof(vector_clip) == 16U);
static_assert(__builtin_offsetof(vector_clip, bounds) == 0U);
static_assert(__builtin_offsetof(vector_clip, point_offset) == 16U);
static_assert(__builtin_offsetof(vector_clip, quad_count) == 20U);
static_assert(__builtin_offsetof(vector_clip, opacity) == 24U);
static_assert(__builtin_offsetof(vector_clip, fill_rule) == 28U);
static_assert(sizeof(vector_clip_span) == 8U);
static_assert(alignof(vector_clip_span) == 4U);
static_assert(__builtin_offsetof(vector_clip_span, offset) == 0U);
static_assert(__builtin_offsetof(vector_clip_span, count) == 4U);
static_assert(sizeof(vector_tile_range) == 16U);
static_assert(alignof(vector_tile_range) == 8U);
static_assert(__builtin_offsetof(vector_tile_range, first) == 0U);
static_assert(__builtin_offsetof(vector_tile_range, extent) == 8U);
static_assert(sizeof(vector_tile_bin) == 8U);
static_assert(alignof(vector_tile_bin) == 4U);
static_assert(__builtin_offsetof(vector_tile_bin, offset) == 0U);
static_assert(__builtin_offsetof(vector_tile_bin, count) == 4U);

#ifdef __METAL_VERSION__
struct Vector_quad_vertex_out {
    float4 position [[position]];
    float2 sample_point;
    uint primitive_index [[flat]];
};
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline float vector_pad(const float stroke_width) { return 2.0F + (stroke_width > 0.0F ? 0.5F * stroke_width : 0.0F); }

static inline simd_uint2 vector_tile_grid(const vector_tile_uniforms uniforms) {
    const uint32_t side = uniforms.tile_size != 0U ? uniforms.tile_size : 1U;
    const simd_uint2 viewport = {uniforms.viewport_width, uniforms.viewport_height};
    const simd_uint2 cells = viewport / side;
    const simd_uint2 extra = {viewport.x % side != 0U ? 1U : 0U, viewport.y % side != 0U ? 1U : 0U};
    const simd_uint2 none = {0U, 0U};
    return uniforms.tile_size != 0U ? cells + extra : none;
}

#ifndef __METAL_VERSION__
static inline vector_tile_range vector_tiles_covered(const simd_float4 bounds, const float stroke_width, const vector_tile_uniforms uniforms) {
    const uint32_t size = uniforms.tile_size != 0U ? uniforms.tile_size : 1U;
    const simd_uint2 tile = {size, size};
    const simd_float2 side = __builtin_convertvector(tile, simd_float2);
    const float pad = vector_pad(stroke_width);
    const simd_float2 none = {0.0F, 0.0F};
    const simd_float2 grid = __builtin_convertvector(vector_tile_grid(uniforms), simd_float2);
    const simd_float2 low = (bounds.xy - pad) / side;
    const simd_float2 high = (bounds.xy + bounds.zw + pad) / side;
    const simd_float2 first = __builtin_elementwise_minnum(__builtin_elementwise_maxnum(__builtin_elementwise_ceil(low) - 1.0F, none), grid);
    const simd_float2 end = __builtin_elementwise_minnum(__builtin_elementwise_maxnum(__builtin_elementwise_floor(high) + 1.0F, first), grid);
    const vector_tile_range range = {.first = __builtin_convertvector(first, simd_uint2), .extent = __builtin_convertvector(end - first, simd_uint2)};
    return range;
}
#else
static inline auto vector_padded_bounds(const device vector_primitive& primitive) -> float4 {
    const float4 bounds = primitive.bounds;
    const float pad = vector_pad(primitive.stroke_width);
    return float4(bounds.xy - pad, bounds.xy + bounds.zw + pad);
}

static inline auto vector_reaches(const device vector_primitive& primitive, const float2 pixel) -> bool {
    const float4 bounds = vector_padded_bounds(primitive);
    return metal::all(float4(pixel, bounds.zw) >= float4(bounds.xy, pixel));
}

static inline auto unpack_point16(const uint32_t packed, const float4 bounds) -> float2 { return metal::fma(metal::unpack_snorm2x16_to_float(packed & 0x7FFF7FFFU), bounds.zw, bounds.xy); }

struct Vector_measure {
    float squared;
    int winding;
};

template <typename Geometry>
[[gnu::always_inline]] static inline auto vector_field(const Geometry geometry, const device uint32_t* const points, const float2 pixel, const float reach, const bool winding = true)
    -> Vector_measure {
#pragma METAL fp math_mode(safe)
    const float4 local(geometry.bounds.xy - pixel, geometry.bounds.zw);
    return fold(0U, geometry.quad_count, 1U, Vector_measure{reach * reach, 0}, [&](const uint quad, const Vector_measure held) __attribute__((always_inline)) {
        const uint first = geometry.point_offset + quad * 3U;
        const auto point = [&](const uint index) { return unpack_point16(points[first + index], local); };
        const metal::float3x2 curve(point(0U), point(1U), point(2U));
        const float2 low = metal::min3(curve[0], curve[1], curve[2]);
        const float2 high = metal::max3(curve[0], curve[1], curve[2]);
        const auto crossing = [&] { return low.x > 0.0F ? int(curve[0].y > 0.0F) - int(curve[2].y > 0.0F) : sq_bezier_winding(curve, float2(0.0F)); };
        const int count = winding && high.x > 0.0F && low.y <= 0.0F && high.y > 0.0F ? crossing() : 0;
        const float2 outside = metal::max(metal::max(low, -high), 0.0F);
        const float closest = metal::length_squared(outside) < held.squared ? metal::min(held.squared, sq_bezier_distance_sq(curve, float2(0.0F))) : held.squared;
        return Vector_measure{closest, held.winding + count};
    });
}

static inline auto vector_inside(const int winding, const uint rule) -> bool { return (winding & metal::select(~0, 1, rule == vector_fill_rule_even_odd)) != 0; }

static inline auto vector_signed_distance(const Vector_measure field, const uint rule) -> float {
    const float distance = metal::fast::sqrt(field.squared);
    return metal::select(distance, -distance, vector_inside(field.winding, rule));
}

[[gnu::always_inline]] static inline auto vector_clip_coverage(
    const vector_clip_span span, const device vector_clip* const clips, const device uint32_t* const points, const float2 pixel, const float pixel_width) -> float2 {
    const float edge = 0.5F * pixel_width;
    const float support = M_SQRT2_F * edge;
    return fold(
        span.offset,
        span.offset + span.count,
        1U,
        float2(-pixel_width, 1.0F),
        [&](const uint slot, const float2 held) __attribute__((always_inline)) {
            const vector_clip clip = clips[slot];
            const float2 offset = pixel - clip.bounds.xy;
            const bool intersects = clip.quad_count != 0U && clip.opacity > 0.0F && metal::all(metal::max(-offset, offset - clip.bounds.zw) <= edge);
            const float distance = intersects ? vector_signed_distance(vector_field(clip, points, pixel, pixel_width), clip.fill_rule) : pixel_width;
            return float2(metal::max(held.x, distance), distance < support ? held.y * clip.opacity : 0.0F);
        },
        [](const float2 held) { return held.y > 0.0F; });
}
#endif
