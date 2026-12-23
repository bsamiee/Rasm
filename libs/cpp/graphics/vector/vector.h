#pragma once

#include "../shading/primitives.h"

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "bezier.h"
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum {
    vector_coverage_samples_per_axis_index = 0,
    vector_coverage_error_pixels_index = 1,
    vector_coverage_default_samples_per_axis = 4,
    vector_coverage_max_samples_per_axis = 1U << __FLT_MANT_DIG__
};

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum vector_fill_rule : uint16_t { vector_fill_rule_non_zero = 0U, vector_fill_rule_even_odd = 1U } vector_fill_rule;

typedef enum vector_length_unit : uint8_t {
    vector_length_unit_pixels,
    vector_length_unit_viewport_width,
    vector_length_unit_viewport_height,
    vector_length_unit_viewport_short_side,
    vector_length_unit_viewport_long_side
} vector_length_unit;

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
enum class Curve_support : uint { distant, single, multiple };

struct Vector_measure {
    Quadratic_hit hit;
    float squared;
    float curvature;
    int winding;
    Curve_support support;
};
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline float vector_stroke_radius(const float width) { return 0.5F * (width > 0.0F ? width : 0.0F); }

static inline float vector_pad(const float stroke_width) { return 2.0F + vector_stroke_radius(stroke_width); }

static inline simd_float4 vector_padded_bounds(const simd_float4 bounds, const float stroke_width) {
    const float pad = vector_pad(stroke_width);
    const simd_float2 low = bounds.xy - pad;
    const simd_float2 high = bounds.xy + bounds.zw + pad;
    const simd_float4 outset = {low.x, low.y, high.x, high.y};
    return outset;
}

static inline simd_uint2 vector_tile_grid(const vector_tile_uniforms uniforms) {
    const uint32_t side = uniforms.tile_size != 0U ? uniforms.tile_size : 1U;
    const simd_uint2 viewport = {uniforms.viewport_width, uniforms.viewport_height};
    const simd_uint2 cells = viewport / side;
    const simd_uint2 extra = {viewport.x % side != 0U ? 1U : 0U, viewport.y % side != 0U ? 1U : 0U};
    const simd_uint2 none = {0U, 0U};
    return uniforms.tile_size != 0U ? cells + extra : none;
}

#ifndef __METAL_VERSION__
static inline float vector_length_in_pixels(const float length, const vector_length_unit unit, const simd_uint2 viewport) {
    const simd_float2 extent = __builtin_convertvector(viewport, simd_float2);
    switch (unit) {
    case vector_length_unit_viewport_width:
        return length * extent.x;
    case vector_length_unit_viewport_height:
        return length * extent.y;
    case vector_length_unit_viewport_short_side:
        return length * (extent.x < extent.y ? extent.x : extent.y);
    case vector_length_unit_viewport_long_side:
        return length * (extent.x > extent.y ? extent.x : extent.y);
    case vector_length_unit_pixels:
        return length;
    }
    return length;
}

static inline vector_tile_range vector_tiles_intersecting(const simd_float4 bounds, const simd_float2 padding, const vector_tile_uniforms uniforms) {
    const double size = uniforms.tile_size != 0U ? uniforms.tile_size : 1U;
    const simd_double2 pad = __builtin_convertvector(padding, simd_double2);
    const simd_double4 box = __builtin_convertvector(bounds, simd_double4);
    const simd_double2 zero = {0.0, 0.0};
    const simd_double2 grid = __builtin_convertvector(vector_tile_grid(uniforms), simd_double2);
    const simd_double2 first = __builtin_elementwise_minnum(__builtin_elementwise_maxnum(__builtin_elementwise_ceil((box.xy - pad) / size) - 1.0, zero), grid);
    const simd_double2 end = __builtin_elementwise_minnum(__builtin_elementwise_maxnum(__builtin_elementwise_floor((box.xy + box.zw + pad) / size) + 1.0, first), grid);
    const vector_tile_range range = {.first = __builtin_convertvector(first, simd_uint2), .extent = __builtin_convertvector(end - first, simd_uint2)};
    return range;
}

static inline vector_tile_range vector_tiles_covered(const simd_float4 bounds, const float stroke_width, const vector_tile_uniforms uniforms) {
    const float pad = vector_pad(stroke_width);
    const simd_float2 padding = {pad, pad};
    return vector_tiles_intersecting(bounds, padding, uniforms);
}
#else
template <typename Geometry>
[[gnu::always_inline]] static inline auto vector_quadratics(const Geometry& geometry, const device uint32_t* const points, const float2 pixel, const float2 offset) {
#pragma METAL fp math_mode(safe)
    constexpr uint component = uint(metal::numeric_limits<short>::max());
    constexpr uint width = metal::numeric_limits<ushort>::digits;
    const size_t start = geometry.point_offset;
    const float2 origin = (geometry.bounds.xy - pixel) - offset;
    const float2 extent = geometry.bounds.zw / float(component);
    return [=](const uint quad) __attribute__((always_inline)) {
        const size_t first = start + size_t(quad) * 3U;
        const auto point = [&](const uint index) { return float2(as_type<ushort2>(points[first + index] & (component | (component << width)))); };
        const float2 a = point(0U);
        const float2 b = point(1U);
        const float2 c = point(2U);
        return Quadratic_curve{metal::fma(a, extent, origin), metal::fma(b, extent, origin), metal::fma(c, extent, origin), (b - a) * extent, (c - b) * extent};
    };
}

template <bool Coverage = false, typename Geometry>
[[gnu::always_inline]] static inline auto vector_field(const Geometry& geometry,
    const device uint32_t* const points,
    const float2 pixel,
    const float reach,
    const bool winding = true,
    const float2 offset = float2(0.0F),
    const float2 half_extent = float2(INFINITY)) -> Vector_measure {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const auto curve_at = vector_quadratics(geometry, points, pixel, offset);
    const float limit = reach * reach;
    const Vector_measure empty{{float2(reach, 0.0F), float2(0.0F), 0.0F, 0, true}, limit, 0.0F, 0, Curve_support::distant};
    return fold(0U, geometry.quad_count, 1U, empty, [&](const uint quad, const Vector_measure held) __attribute__((always_inline)) {
        const auto curve = curve_at(quad);
        const float2 low = metal::min3(curve.start, curve.control, curve.end);
        const float2 high = metal::max3(curve.start, curve.control, curve.end);
        const auto crossing = [&] { return low.x > 0.0F ? int(curve.start.y > 0.0F) - int(curve.end.y > 0.0F) : quadratic_ray(curve).winding(); };
        const int count = winding && high.x > 0.0F && low.y <= 0.0F && high.y > 0.0F ? crossing() : 0;
        const int total_winding = held.winding + count;
        const float2 outside = metal::max(metal::max(low, -high), 0.0F);
        const auto measure = [&] {
            const auto hit = quadratic_closest(curve);
            const float distance = metal::length_squared(hit.offset);
            const bool directed = metal::any(hit.tangent != 0.0F);
            const bool previous_directed = metal::any(held.hit.tangent != 0.0F);
            const bool nearer = distance < held.squared || (Coverage && distance == held.squared && directed && !previous_directed);
            const bool nearby = held.support != Curve_support::distant;
            const bool coincident = Coverage && nearby && directed && previous_directed && metal::all(hit.offset == held.hit.offset) && determinant(hit.tangent, held.hit.tangent) == 0.0F;
            const int opposite = metal::dot(hit.tangent, held.hit.tangent) < 0.0F ? -1 : 1;
            const auto closest = nearer ? hit : held.hit;
            const int turns = closest.winding_step + (coincident ? opposite * (nearer ? held.hit.winding_step : hit.winding_step) : 0);
            const bool same_segment = coincident && hit.linear && held.hit.linear && metal::all(hit.tangent == float(opposite) * held.hit.tangent)
                                      && hit.parameter == (opposite > 0 ? held.hit.parameter : 1.0F - held.hit.parameter);
            const auto support = Coverage && distance < limit ? (held.support == Curve_support::multiple || (nearby && !same_segment) ? Curve_support::multiple : Curve_support::single) : held.support;
            const auto curvature = [&] {
                const float speed = metal::length_squared(hit.tangent);
                return speed > 0.0F ? metal::abs(determinant(curve.first, curve.last)) / (2.0F * speed * metal::precise::sqrt(speed)) : INFINITY;
            };
            const float bend = Coverage && nearer ? hit.linear ? 0.0F : curvature() : held.curvature;
            return Vector_measure{{closest.offset, closest.tangent, closest.parameter, turns, closest.linear}, metal::min(distance, held.squared), bend, total_winding, support};
        };
        const bool within = (!Coverage || metal::all(outside < half_extent)) && metal::length_squared(outside) < (Coverage ? limit : held.squared);
        return within ? measure() : Vector_measure{held.hit, held.squared, held.curvature, total_winding, held.support};
    });
}

static inline auto vector_filled(const int winding, const uint rule) -> bool { return rule == vector_fill_rule_even_odd ? (uint(winding) & 1U) != 0U : winding != 0; }

static inline auto vector_signed_distance(const Vector_measure field, const uint rule) -> float {
    const float distance = metal::fast::sqrt(field.squared);
    return vector_filled(field.winding, rule) ? -distance : distance;
}

static inline auto vector_bounds_overlap(const float4 bounds, const float2 point, const float2 reach, const float2 offset = float2(0.0F)) -> bool {
    const float2 local = (bounds.xy - point) - offset;
    return metal::all(metal::max(local, -local - bounds.zw) <= reach);
}

static inline auto vector_clip_overlaps(const device vector_clip& clip, const float2 point, const float2 reach, const float2 offset = float2(0.0F)) -> bool {
    return clip.quad_count != 0U && clip.opacity > 0.0F && vector_bounds_overlap(clip.bounds, point, reach, offset);
}

[[gnu::always_inline]] static inline auto vector_clip_coverage(
    const vector_clip_span span, const device vector_clip* const clips, const device uint32_t* const points, const float2 point, const float pixel_width) -> float2 {
    const float2 reach(0.5F * pixel_width);
    const float support = metal::length(reach);
    return fold(
        0U,
        span.count,
        1U,
        float2(-pixel_width, 1.0F),
        [&](const uint index, const float2 held) {
            const device vector_clip& clip = clips[size_t(span.offset) + index];
            const float distance = vector_clip_overlaps(clip, point, reach) ? vector_signed_distance(vector_field(clip, points, point, pixel_width), clip.fill_rule) : pixel_width;
            return float2(metal::max(held.x, distance), distance < support ? held.y * metal::saturate(clip.opacity) : 0.0F);
        },
        [](const float2 held) { return held.y > 0.0F; });
}

#endif
