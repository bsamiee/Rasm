#pragma once

#include "../shading/color.h"
#include "../shading/parameter.h"
#include "../shading/primitives.h"

#ifndef __METAL_VERSION__
#include <math.h>
#include <simd/simd.h>
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { vector_none = ~0U };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [OUTLINES]

typedef struct vector_curve {
    packed_float2 start;
    packed_float2 start_control;
    packed_float2 end_control;
    packed_float2 end;
} vector_curve;

typedef struct vector_contour {
    uint32_t first_curve;
    uint32_t curve_count;
    uint32_t closed;
    float length;
} vector_contour;

typedef struct vector_station {
    float distance;
    uint32_t contour;
} vector_station;

// --- [STROKES]

typedef enum vector_cap : uint16_t { vector_cap_butt, vector_cap_square, vector_cap_round, vector_cap_brushed } vector_cap;

typedef enum vector_join : uint16_t { vector_join_miter, vector_join_round, vector_join_bevel } vector_join;

typedef enum vector_width_space : uint16_t { vector_width_space_path, vector_width_space_pixels } vector_width_space;

typedef struct vector_width {
    float position MEANING("Share of the contour's length");
    float left PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Half width on the left, 1 at the stroke's own width");
    float right PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Half width on the right, 1 at the stroke's own width");
} vector_width;

typedef struct vector_stroke {
    float width;
    float offset;
    float miter_limit;
    float start_taper;
    float end_taper;
    float bristle_width;
    float bristle_length;
    float dash_phase;
    uint32_t first_dash;
    uint32_t dash_count;
    uint32_t first_width;
    uint32_t width_count;
    vector_cap start_cap;
    vector_cap end_cap;
    vector_join join;
    vector_width_space space;
} vector_stroke;

// --- [SHAPES]

typedef enum vector_fill_rule : uint16_t { vector_fill_rule_non_zero = 0U, vector_fill_rule_even_odd = 1U, vector_fill_rule_disjoint = 2U } vector_fill_rule;

typedef struct vector_shape {
    metal_packed_float3x2 transform;
    packed_float4 bounds;
    uint32_t first_curve;
    uint32_t curve_count;
    uint32_t stroke;
    uint32_t paint;
    uint32_t mask MEANING("Earlier shape whose area and paint opacity this one shows through, itself masked by its own");
    uint32_t over MEANING("Shape painted above this one in the same pixels, as a stroke over its fill");
    vector_fill_rule fill_rule;
    uint16_t blend_mode;
    uint32_t drawn;
} vector_shape;

typedef struct vector_view {
    metal_packed_float3x3 transform;
    packed_float4 background;
    uint32_t width;
    uint32_t height;
    uint32_t tile_size;
    uint32_t shape_count;
    uint32_t segment_capacity MEANING("Segments the buffer holds, 0 while they are counted");
    float tolerance;
    float dither;
    metal_display_encoding encoding;
} vector_view;

typedef struct vector_distance_request {
    uint32_t shape;
    float reach;
} vector_distance_request;

// --- [TILES]

typedef struct vector_tile_range {
    simd_uint2 first;
    simd_uint2 extent;
} vector_tile_range;

typedef struct vector_placement {
    vector_tile_range outline;
    vector_tile_range shown;
    uint32_t first_tile;
    uint32_t preceding_curves;
} vector_placement;

typedef struct vector_tile {
    int32_t backdrop;
    uint32_t first MEANING("First segment of this tile, and in tile 0 the number of segments of all tiles");
    uint32_t count;
} vector_tile;

typedef struct vector_tile_bin {
    uint32_t offset;
    uint32_t count;
} vector_tile_bin;

typedef struct vector_tile_reference {
    uint32_t shape;
    uint32_t tile;
} vector_tile_reference;

typedef struct vector_segment {
    packed_float2 start;
    packed_float2 control;
    packed_float2 end;
    float crossing;
} vector_segment;

typedef struct vector_storage {
    uint32_t curves;
    uint32_t tiles;
    uint32_t references;
} vector_storage;

static_assert(sizeof(vector_curve) == 32U && alignof(vector_curve) == 4U);
static_assert(sizeof(vector_contour) == 16U && alignof(vector_contour) == 4U);
static_assert(sizeof(vector_station) == 8U && alignof(vector_station) == 4U);
static_assert(sizeof(vector_width) == 12U && alignof(vector_width) == 4U);
static_assert(sizeof(vector_stroke) == 56U && alignof(vector_stroke) == 4U);
static_assert(__builtin_offsetof(vector_stroke, first_dash) == 32U && __builtin_offsetof(vector_stroke, start_cap) == 48U);
static_assert(sizeof(vector_shape) == 72U && alignof(vector_shape) == 4U);
static_assert(__builtin_offsetof(vector_shape, bounds) == 24U && __builtin_offsetof(vector_shape, first_curve) == 40U && __builtin_offsetof(vector_shape, fill_rule) == 64U);
static_assert(sizeof(vector_view) == 84U && alignof(vector_view) == 4U);
static_assert(__builtin_offsetof(vector_view, background) == 36U && __builtin_offsetof(vector_view, width) == 52U && __builtin_offsetof(vector_view, tolerance) == 72U);
static_assert(sizeof(vector_distance_request) == 8U && alignof(vector_distance_request) == 4U);
static_assert(sizeof(vector_tile_range) == 16U && alignof(vector_tile_range) == 8U);
static_assert(sizeof(vector_placement) == 40U && alignof(vector_placement) == 8U);
static_assert(__builtin_offsetof(vector_placement, shown) == 16U && __builtin_offsetof(vector_placement, first_tile) == 32U);
static_assert(sizeof(vector_tile) == 12U && alignof(vector_tile) == 4U);
static_assert(sizeof(vector_tile_bin) == 8U && alignof(vector_tile_bin) == 4U);
static_assert(sizeof(vector_tile_reference) == 8U && alignof(vector_tile_reference) == 4U);
static_assert(sizeof(vector_segment) == 28U && alignof(vector_segment) == 4U);
static_assert(sizeof(vector_storage) == 12U && alignof(vector_storage) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline simd_uint2 vector_tile_grid(const vector_view view) {
    const simd_uint2 extent = {view.width, view.height};
    return (extent + (view.tile_size - 1U)) / view.tile_size;
}

static inline float vector_stroke_reach(const vector_stroke stroke) {
    const float square = 1.41421356F;
    const float corner = stroke.join == vector_join_miter && stroke.miter_limit > square ? stroke.miter_limit : square;
    return ((stroke.offset < 0.0F ? -stroke.offset : stroke.offset) + 0.5F * stroke.width) * corner + stroke.bristle_length;
}

#ifdef __METAL_VERSION__
static inline auto outline_tile(const vector_placement& placement, const uint2 tile) -> uint {
    const uint2 at = tile - placement.outline.first;
    return metal::all(at < placement.outline.extent) ? placement.first_tile + at.y * placement.outline.extent.x + at.x : 0U;
}

static inline auto winding_filled(const int winding, const vector_fill_rule rule) -> bool { return rule == vector_fill_rule_even_odd ? (winding & 1) != 0 : winding != 0; }
#else

// --- [CURVES]

static inline vector_curve vector_cubic(const simd_float2 start, const simd_float2 start_control, const simd_float2 end_control, const simd_float2 end) {
    const vector_curve curve = {{start.x, start.y}, {start_control.x, start_control.y}, {end_control.x, end_control.y}, {end.x, end.y}};
    return curve;
}

static inline vector_curve vector_quadratic(const simd_float2 start, const simd_float2 control, const simd_float2 end) {
    return vector_cubic(start, start + (control - start) * (2.0F / 3.0F), end + (control - end) * (2.0F / 3.0F), end);
}

static inline vector_curve vector_line(const simd_float2 start, const simd_float2 end) { return vector_cubic(start, start + (end - start) / 3.0F, end + (start - end) / 3.0F, end); }

// --- [LENGTHS]

typedef enum vector_length_unit : uint8_t {
    vector_length_unit_pixels,
    vector_length_unit_viewport_width,
    vector_length_unit_viewport_height,
    vector_length_unit_viewport_short_side,
    vector_length_unit_viewport_long_side
} vector_length_unit;

static inline float vector_length_in_pixels(const float length, const vector_length_unit unit, const simd_uint2 viewport) {
    const simd_float2 extent = simd_float(viewport);
    const simd_float4 sides = {extent.x, extent.y, simd_reduce_min(extent), simd_reduce_max(extent)};
    return unit == vector_length_unit_pixels ? length : length * sides[unit - vector_length_unit_viewport_width];
}

// --- [PLACEMENT]

static inline vector_tile_range vector_tiles_between(const simd_uint2 first, const simd_uint2 last) {
    const vector_tile_range range = {first, simd_all(first < last) ? last - first : simd_make_uint2(0U, 0U)};
    return range;
}

static inline vector_tile_range vector_tiles_joined(const vector_tile_range a, const vector_tile_range b) {
    const vector_tile_range joined = vector_tiles_between(simd_min(a.first, b.first), simd_max(a.first + a.extent, b.first + b.extent));
    return a.extent.x == 0U ? b : b.extent.x == 0U ? a : joined;
}

static inline vector_tile_range vector_tiles_shared(const vector_tile_range a, const vector_tile_range b) {
    return vector_tiles_between(simd_max(a.first, b.first), simd_min(a.first + a.extent, b.first + b.extent));
}

#pragma clang unsafe_buffer_usage begin

static inline vector_tile_range vector_outline_tiles(const vector_view view, const vector_shape shape, const vector_stroke* const strokes) {
    const vector_stroke plain = {};
    const vector_stroke stroke = shape.stroke != vector_none ? strokes[shape.stroke] : plain;
    const float reach = vector_stroke_reach(stroke);
    const float grown = stroke.space == vector_width_space_path ? reach : 0.0F;
    const float margin = reach - grown;
    const metal_packed_float3x3 scene = view.transform;
    const simd_float3x3 matrix =
        simd_mul(simd_matrix(simd_make_float3(scene.c0.x, scene.c0.y, scene.c0.z), simd_make_float3(scene.c1.x, scene.c1.y, scene.c1.z), simd_make_float3(scene.c2.x, scene.c2.y, scene.c2.z)),
            simd_matrix(simd_make_float3(shape.transform.rows[0], 0.0F), simd_make_float3(shape.transform.rows[1], 0.0F), simd_make_float3(shape.transform.rows[2], 1.0F)));
    const simd_float4 sides = shape.bounds + simd_make_float4(-grown, -grown, grown, grown);
    const simd_float4 x = matrix.columns[0].x * sides.xzxz + matrix.columns[1].x * sides.yyww + matrix.columns[2].x;
    const simd_float4 y = matrix.columns[0].y * sides.xzxz + matrix.columns[1].y * sides.yyww + matrix.columns[2].y;
    const simd_float4 depth = matrix.columns[0].z * sides.xzxz + matrix.columns[1].z * sides.yyww + matrix.columns[2].z;
    const float horizon = 0x1p-12F * simd_length(simd_make_float3(matrix.columns[0].z, matrix.columns[1].z, matrix.columns[2].z));
    const simd_float2 none = {0.0F, 0.0F};
    const simd_uint2 viewport = {view.width, view.height};
    const simd_float2 limit = simd_float(viewport);
    const bool ahead = simd_reduce_min(depth) > horizon;
    const simd_float2 low = ahead ? simd_make_float2(simd_reduce_min(x / depth), simd_reduce_min(y / depth)) - margin : none;
    const simd_float2 high = ahead ? simd_make_float2(simd_reduce_max(x / depth), simd_reduce_max(y / depth)) + margin : limit;
    const bool seen = shape.curve_count != 0U && simd_all(low < limit) && simd_all(high > none);
    const simd_uint2 first = simd_uint(simd_clamp(low, none, limit)) / view.tile_size;
    const simd_uint2 last = simd_min(simd_uint(simd_clamp(high, none, limit)) / view.tile_size + 1U, vector_tile_grid(view));
    return vector_tiles_between(first, seen ? last : first);
}

static inline vector_storage vector_arrange(const vector_view view, const vector_shape* const shapes, const vector_stroke* const strokes, vector_placement* const placements) {
    vector_storage storage = {0U, 1U, 0U};
    for (uint32_t index = 0U; index < view.shape_count; ++index) {
        const vector_shape shape = shapes[index];
        const vector_tile_range outline = vector_outline_tiles(view, shape, strokes);
        const vector_tile_range topped = shape.over != vector_none ? vector_tiles_joined(outline, vector_outline_tiles(view, shapes[shape.over], strokes)) : outline;
        const vector_tile_range shown = shape.mask < index ? vector_tiles_shared(topped, placements[shape.mask].shown) : topped;
        const vector_placement placement = {outline, shown, storage.tiles, storage.curves};
        const vector_storage next = {
            storage.curves + shape.curve_count, storage.tiles + outline.extent.x * outline.extent.y, storage.references + (shape.drawn != 0U ? shown.extent.x * shown.extent.y : 0U)
        };
        placements[index] = placement;
        storage = next;
    }
    return storage;
}

#pragma clang unsafe_buffer_usage end

#endif
