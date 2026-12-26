#pragma once

#include "../shading/color.h"
#include "../shading/parameter.h"
#include "../shading/primitives.h"

#ifndef __METAL_VERSION__
#include <simd/common.h>
#include <simd/conversion.h>
#include <simd/geometry.h>
#include <simd/logic.h>
#include <simd/matrix.h>
#include <simd/types.h>
#include <simd/vector_make.h>
#include <stddef.h>
#include <stdint.h>

#include "paints.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t {
    vector_none = ~0U,
    vector_pixel_steps = 1U << 11U,
    vector_shape_limit = 1U << 17U,
    vector_curve_limit = 1U << 24U,
    vector_contour_limit = 1U << 19U,
    vector_dash_limit = 1U << 6U,
    vector_slice_dashes = 1U << 2U,
    vector_grid_limit = 1U << 11U,
    vector_tile_segments = 1U << 6U,
    vector_dense_window = 1U << 8U,
    vector_distance_window = 1U << 13U,
    vector_sample_rows = 16U,
    vector_sample_columns = 32U,
    vector_layer_words = sizeof(packed_float4) / sizeof(uint32_t),
    vector_layer_paints = 2U,
    vector_resolve_contributors = 32U,
    vector_mask_window = 8U,
    vector_shallow_masks = 2U,
    vector_dense_segments = vector_sample_columns * vector_tile_segments
};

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
    uint32_t previous MEANING("Curve of some length before this one along the contour, vector_none where there is none");
    uint32_t next MEANING("Curve of some length after this one along the contour, vector_none where there is none");
} vector_station;

typedef struct vector_arc {
    packed_float2 start;
    packed_float2 control;
    packed_float2 end;
    uint32_t shape;
} vector_arc;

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
    float width MEANING("Lengths of a stroke are units of the path or pixels, as its space says");
    float offset MEANING("Distance of the stroke's middle from the path, positive on its left");
    float miter_limit PARAMETER(parameter_unit_one, 1.0F, 1000.0F, "Longest miter as a multiple of the width, a bevel beyond it");
    float start_taper MEANING("Length over which the width grows from 0 at the start");
    float end_taper MEANING("Length over which the width falls to 0 at the end");
    float bristle_width MEANING("Width of one bristle of a brushed cap");
    float bristle_length MEANING("Longest reach of a bristle past the end");
    float dash_phase MEANING("Length into the pattern at which the path starts");
    uint32_t first_dash;
    uint32_t dash_count MEANING("Lengths drawn and left out in turn, at most vector_dash_limit, 0 for a solid stroke");
    uint32_t first_width;
    uint32_t width_count MEANING("Entries of the width profile, ascending in position, 0 for an even width");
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
    float longest_curve MEANING("Longest way along the control points of one curve, which dashes are counted from");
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
    float tolerance MEANING("Pixels an arc may leave its curve by, at least one step of the grid of vector_pixel_steps outline ends sit on");
    float dither;
    metal_display_encoding encoding;
} vector_view;

typedef struct vector_distance_request {
    uint32_t shape;
    float reach;
} vector_distance_request;

typedef struct vector_distance_cursor {
    packed_float2 offset;
    float distance;
    uint32_t visited;
    uint16_t column;
    uint16_t row;
    uint32_t path;
    uint32_t level;
    int32_t winding;
} vector_distance_cursor;

typedef enum vector_resolve_kind : uint32_t { vector_resolve_kind_plain, vector_resolve_kind_masked, vector_resolve_kind_nested } vector_resolve_kind;

typedef struct vector_resolve_request {
    uint32_t first MEANING("Layers of each tile that earlier passes have drawn");
    uint32_t last MEANING("1 for the pass that writes the picture");
} vector_resolve_request;

// --- [TILES]

typedef struct vector_tile_range {
    simd_uint2 first;
    simd_uint2 extent;
} vector_tile_range;

typedef struct vector_layer_range {
    uint32_t first;
    uint32_t rounds;
} vector_layer_range;

typedef struct vector_placement {
    vector_tile_range outline;
    vector_tile_range shown;
    uint32_t first_tile;
    uint32_t preceding_curves;
    uint32_t mask_depth MEANING("Masks this shape shows through, vector_none where one is no earlier shape");
    uint32_t shared_mask MEANING("First mask already applied to the whole object when its upper layer has its own masks");
    vector_layer_range mesh MEANING("Four planes per visible outline tile for mesh patches searched across passes");
    vector_layer_range masks MEANING("Four planes per visible tile for nested masks intersected across passes");
} vector_placement;

typedef struct vector_layer_request {
    simd_uint2 origin;
    simd_uint2 extent;
    uint32_t shape;
    uint32_t round;
} vector_layer_request;

typedef struct vector_mask_cursor {
    float opacity;
    float area;
    uint32_t partial;
    uint32_t next;
    uint32_t rows[vector_sample_rows];
} vector_mask_cursor;

typedef struct vector_tile {
    int32_t backdrop;
    uint32_t first;
    uint32_t count;
    uint32_t dense MEANING("First plane of cached coverage, vector_none for sparse tiles");
} vector_tile;

typedef struct vector_totals {
    uint32_t arcs;
    uint32_t segments;
    uint32_t dense MEANING("Tiles whose coverage is cached in a single pass");
    uint32_t most MEANING("Segments of the fullest tile, vector_none when the outline exceeds the addressable range");
    uint32_t coverage MEANING("Planes of cached coverage, each holding one word per pixel of a tile");
    uint32_t checkpoints MEANING("Tiles whose winding is assembled across passes");
} vector_totals;

typedef struct vector_tile_bin {
    uint32_t offset;
    uint32_t count;
} vector_tile_bin;

typedef struct vector_tile_row {
    uint32_t first MEANING("First entry of this row in the list of shapes by row");
    uint32_t count;
    uint32_t references MEANING("References of all rows above");
} vector_tile_row;

typedef struct vector_tile_reference {
    uint32_t shape;
    uint32_t tile;
} vector_tile_reference;

typedef struct vector_dense_request {
    uint32_t chunk;
    uint32_t tail MEANING("Capacity of the dense list for partitioned work, which reads from its end; zero reads regular tiles from its start");
} vector_dense_request;

typedef struct vector_segment {
    packed_float2 start;
    packed_float2 control;
    packed_float2 end;
    float crossing;
    uint32_t tile;
} vector_segment;

typedef struct vector_exposure {
    uint8_t first MEANING("Part of each eighth of the segment within its tile that divides inside from outside, from first to last of 255, none where last is less")[8];
    uint8_t last[8];
} vector_exposure;

typedef struct vector_exposure_cursor {
    uint32_t first;
    int32_t positive;
    int32_t negative;
    uint8_t part;
    uint8_t stage;
    uint8_t before;
    uint8_t lower;
} vector_exposure_cursor;

typedef struct vector_storage {
    uint32_t curves;
    uint32_t tiles MEANING("Tiles of all shapes. The buffer holds one more, the empty tile 0");
    uint32_t references;
    uint32_t row_shapes;
    uint32_t mask_depth;
    uint32_t dash_count;
    uint32_t dash_slices MEANING("Threads one curve takes to draw its dashes");
} vector_storage;

static_assert(sizeof(vector_curve) == 32U && alignof(vector_curve) == 4U);
static_assert(sizeof(vector_contour) == 16U && alignof(vector_contour) == 4U);
static_assert(sizeof(vector_station) == 16U && alignof(vector_station) == 4U);
static_assert(sizeof(vector_arc) == 28U && alignof(vector_arc) == 4U);
static_assert(sizeof(vector_width) == 12U && alignof(vector_width) == 4U);
static_assert(sizeof(vector_stroke) == 56U && alignof(vector_stroke) == 4U);
static_assert(__builtin_offsetof(vector_stroke, first_dash) == 32U && __builtin_offsetof(vector_stroke, start_cap) == 48U);
static_assert(sizeof(vector_shape) == 76U && alignof(vector_shape) == 4U);
static_assert(__builtin_offsetof(vector_shape, bounds) == 24U && __builtin_offsetof(vector_shape, first_curve) == 44U && __builtin_offsetof(vector_shape, fill_rule) == 68U);
static_assert(sizeof(vector_view) == 84U && alignof(vector_view) == 4U);
static_assert(__builtin_offsetof(vector_view, background) == 36U && __builtin_offsetof(vector_view, width) == 52U && __builtin_offsetof(vector_view, tolerance) == 72U);
static_assert(sizeof(vector_distance_request) == 8U && alignof(vector_distance_request) == 4U);
static_assert(sizeof(vector_distance_cursor) == 32U && alignof(vector_distance_cursor) == 4U && vector_grid_limit <= 1U << 16U);
static_assert(sizeof(vector_tile_range) == 16U && alignof(vector_tile_range) == 8U);
static_assert(sizeof(vector_placement) == 64U && alignof(vector_placement) == 8U);
static_assert(__builtin_offsetof(vector_placement, shown) == 16U && __builtin_offsetof(vector_placement, first_tile) == 32U);
static_assert(sizeof(vector_layer_request) == 24U && alignof(vector_layer_request) == 8U);
static_assert(sizeof(vector_mask_cursor) == (vector_sample_rows + 4U) * sizeof(uint32_t));
static_assert(sizeof(vector_tile) == 16U && alignof(vector_tile) == 4U);
static_assert(sizeof(vector_totals) == 24U && alignof(vector_totals) == 4U);
static_assert(sizeof(vector_tile_bin) == 8U && alignof(vector_tile_bin) == 4U);
static_assert(sizeof(vector_tile_row) == 12U && alignof(vector_tile_row) == 4U);
static_assert(sizeof(vector_tile_reference) == 8U && alignof(vector_tile_reference) == 4U);
static_assert(sizeof(vector_dense_request) == 8U && alignof(vector_dense_request) == 4U);
static_assert(sizeof(vector_segment) == 32U && alignof(vector_segment) == 4U);
static_assert(sizeof(vector_exposure) == 16U && alignof(vector_exposure) == 1U);
static_assert(sizeof(vector_exposure_cursor) == 16U && alignof(vector_exposure_cursor) == 4U);
static_assert(sizeof(vector_resolve_request) == 8U && alignof(vector_resolve_request) == 4U);
static_assert(sizeof(vector_storage) == 28U && alignof(vector_storage) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline simd_uint2 vector_tile_grid(const vector_view view) {
    const uint32_t side = view.tile_size > 0U ? view.tile_size : 1U;
    const simd_uint2 grid = {view.width / side + (view.width % side != 0U), view.height / side + (view.height % side != 0U)};
    return grid;
}

static inline float vector_stroke_reach(const vector_stroke stroke) {
    const float square = 1.41421356F;
    const float corner = stroke.join == vector_join_miter && stroke.miter_limit > square ? stroke.miter_limit : square;
    return ((stroke.offset < 0.0F ? -stroke.offset : stroke.offset) + 0.5F * stroke.width) * corner + stroke.bristle_length;
}

#ifdef __METAL_VERSION__
static constexpr uint32_t vector_resolve_masks(const vector_resolve_kind kind) {
#else
static inline uint32_t vector_resolve_masks(const vector_resolve_kind kind) {
#endif
    switch (kind) {
    case vector_resolve_kind_plain:
        return 0U;
    case vector_resolve_kind_masked:
        return vector_shallow_masks;
    case vector_resolve_kind_nested:
        return vector_mask_window;
    }
}

#ifdef __METAL_VERSION__
static constexpr uint32_t vector_resolve_layers(const vector_resolve_kind kind) {
#else
static inline uint32_t vector_resolve_layers(const vector_resolve_kind kind) {
#endif
    return vector_resolve_contributors / (vector_layer_paints * (1U + vector_resolve_masks(kind)));
}

#ifdef __METAL_VERSION__
static inline auto outline_tile(const vector_placement& placement, const uint2 tile) -> uint {
    const uint2 at = tile - placement.outline.first;
    return metal::all(at < placement.outline.extent) ? placement.first_tile + at.y * placement.outline.extent.x + at.x : 0U;
}

static inline auto winding_filled(const int winding, const vector_fill_rule rule) -> bool { return rule == vector_fill_rule_even_odd ? (winding & 1) != 0 : winding != 0; }

static inline auto coverage_planes(const uint segments) -> uint { return uint(segments > vector_tile_segments) + uint(segments > vector_dense_window) * vector_sample_rows; }

static inline auto layer_offset(constant vector_view& view, const vector_tile_range range, const uint first, const uint2 pixel) -> size_t {
    const uint2 local = pixel - range.first * view.tile_size;
    return size_t(first) * view.tile_size * view.tile_size + vector_layer_words * (size_t(local.y) * range.extent.x * view.tile_size + local.x);
}

static inline auto mesh_offset(constant vector_view& view, const vector_placement placement, const uint2 pixel) -> size_t {
    const uint2 first = metal::max(placement.outline.first, placement.shown.first);
    const uint2 end = metal::min(placement.outline.first + placement.outline.extent, placement.shown.first + placement.shown.extent);
    return layer_offset(view, {first, end - first}, placement.mesh.first, pixel);
}

static inline auto scene_projection(constant vector_view& view) -> metal::float3x3 {
    const metal::float3x3 matrix = transform(view.transform);
    return metal::transpose(metal::float3x3(metal::cross(matrix[1], matrix[2]), metal::cross(matrix[2], matrix[0]), metal::cross(matrix[0], matrix[1])));
}
#endif

#ifndef __METAL_VERSION__

#ifdef __cplusplus
extern "C" {
#endif

// --- [COVERAGE]

static inline uint32_t vector_distance_rounds(const vector_view view, const vector_totals totals, const simd_uint2 extent, const float reach) {
    const uint32_t longest = simd_reduce_max(extent);
    const simd_float2 limits = simd_float(simd_make_uint2(view.tile_size, vector_grid_limit));
    const float radius = __builtin_ceilf(reach / limits.x);
    const uint32_t span = radius < limits.y ? 2U * simd_uint(simd_make_float2(radius, 0.0F)).x + 2U : vector_grid_limit;
    const simd_uint2 nearby = simd_min(extent, simd_make_uint2(span, span));
    const uint32_t leaves = nearby.x * nearby.y;
    const uint32_t segments = leaves > 0U && totals.most > totals.segments / leaves ? totals.segments : leaves * totals.most;
    uint32_t children = 0U;
    for (uint32_t side = 2U; side <= vector_grid_limit && side / 2U < longest; side *= 2U) {
        const uint32_t across = span / side + 2U;
        const simd_uint2 cells = simd_min((extent + side - 1U) / side, simd_make_uint2(across, across));
        const uint32_t branches = cells.x * cells.y;
        children += 4U * (branches < totals.segments ? branches : totals.segments);
    }
    return 1U + segments / vector_distance_window + (children + segments % vector_distance_window) / vector_distance_window;
}

static inline uint32_t vector_segment_windows(const vector_totals totals) { return totals.most / vector_dense_window + (totals.most % vector_dense_window != 0U); }

static inline uint32_t vector_dense_rounds(const vector_totals totals) {
    const uint32_t sampled = totals.checkpoints > 0U ? totals.most / vector_dense_segments + (totals.most % vector_dense_segments != 0U) : 0U;
    return sampled + (totals.dense > 0U);
}

static inline vector_dense_request vector_dense_at(const vector_totals totals, const uint32_t tile_capacity, const uint32_t round) {
    const uint32_t regular = totals.dense > 0U;
    const vector_dense_request request = {round >= regular ? round - regular : 0U, round >= regular ? tile_capacity : 0U};
    return request;
}

static inline simd_uint3 vector_dense_grid(const vector_view view, const vector_totals totals, const vector_dense_request request) {
    const simd_uint3 grid = {view.tile_size * view.tile_size, request.tail > 0U ? totals.checkpoints : totals.dense, 1U};
    return grid;
}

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

static inline vector_tile_range vector_tiles_joined(const vector_tile_range one, const vector_tile_range other) {
    const vector_tile_range joined = vector_tiles_between(simd_min(one.first, other.first), simd_max(one.first + one.extent, other.first + other.extent));
    return one.extent.x == 0U ? other : other.extent.x == 0U ? one : joined;
}

static inline vector_tile_range vector_tiles_shared(const vector_tile_range one, const vector_tile_range other) {
    return vector_tiles_between(simd_max(one.first, other.first), simd_min(one.first + one.extent, other.first + other.extent));
}

#pragma clang unsafe_buffer_usage begin

static inline simd_float3x3 vector_shape_matrix(const vector_view view, const vector_shape shape) {
    const metal_packed_float3x3 scene = view.transform;
    return simd_mul(simd_matrix(simd_make_float3(scene.c0.x, scene.c0.y, scene.c0.z), simd_make_float3(scene.c1.x, scene.c1.y, scene.c1.z), simd_make_float3(scene.c2.x, scene.c2.y, scene.c2.z)),
        simd_matrix(simd_make_float3(shape.transform.rows[0], 0.0F), simd_make_float3(shape.transform.rows[1], 0.0F), simd_make_float3(shape.transform.rows[2], 1.0F)));
}

static inline vector_tile_range vector_outline_tiles(const vector_view view, const vector_shape shape, const vector_stroke* _Nullable const strokes) {
    const vector_stroke plain = {};
    const vector_stroke stroke = shape.stroke != vector_none ? strokes[shape.stroke] : plain;
    const float reach = vector_stroke_reach(stroke);
    const float grown = stroke.space == vector_width_space_path ? reach : 0.0F;
    const float margin = reach - grown;
    const simd_float3x3 matrix = vector_shape_matrix(view, shape);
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

static inline uint32_t vector_dash_slices(const vector_view view, const vector_shape shape, const vector_stroke* _Nullable const strokes, const float* _Nullable const dashes) {
    const vector_stroke plain = {};
    const vector_stroke stroke = shape.stroke != vector_none ? strokes[shape.stroke] : plain;
    const uint32_t entries = stroke.dash_count < vector_dash_limit ? stroke.dash_count : vector_dash_limit;
    const uint32_t doubled = (entries & 1U) + 1U;
    const simd_float4 counts = simd_float(simd_make_uint4(doubled, entries * doubled, vector_none / vector_slice_dashes, vector_slice_dashes));
    float period = 0.0F;
    for (uint32_t index = 0U; index < entries; ++index) {
        period += dashes[stroke.first_dash + index] > 0.0F ? counts.x * dashes[stroke.first_dash + index] : 0.0F;
    }
    const float unit = stroke.space == vector_width_space_path ? 1.0F : __builtin_sqrtf(__builtin_fabsf(simd_determinant(vector_shape_matrix(view, shape))));
    const float cycles = period > 0.0F ? (unit * shape.longest_curve + 2.0F * vector_stroke_reach(stroke)) / period + 4.0F : 0.0F;
    const float drawn = cycles * 0.5F * counts.y;
    const float slices = __builtin_ceilf(drawn / counts.w);
    return slices >= counts.z ? vector_none : slices > 1.0F ? simd_uint(simd_make_float2(slices, 0.0F)).x : 1U;
}

static inline bool vector_drawable(const vector_view view, const vector_storage storage) {
    return view.tile_size != 0U && view.tile_size <= UINT16_MAX && simd_reduce_max(vector_tile_grid(view)) <= vector_grid_limit && view.shape_count <= vector_shape_limit
           && storage.curves <= vector_curve_limit && storage.mask_depth <= view.shape_count && storage.dash_count <= vector_dash_limit && storage.tiles < vector_none
           && storage.references < vector_none && storage.dash_slices != vector_none;
}

static inline uint32_t vector_accumulated(const uint32_t before, const uint32_t count) { return count > vector_none - before ? vector_none : before + count; }

static inline uint32_t vector_shared_mask(const vector_shape* _Nullable const shapes, const vector_shape shape, const uint32_t count) {
    simd_uint2 masks = {shape.mask, shape.over < count ? shapes[shape.over].mask : vector_none};
    for (uint32_t left = count; left > 0U && masks.x != masks.y && simd_reduce_max(masks) < count; --left) {
        const uint32_t later = masks.y > masks.x;
        masks[later] = shapes[masks[later]].mask;
    }
    return masks.x == masks.y ? masks.x : vector_none;
}

MEANING("Places the shape after the ones before it, whose storage is given, and returns the storage up to and with it. Hosts fold it over all shapes from an empty storage")

static inline vector_storage vector_arranged(const vector_view view,
    const vector_shape* _Nullable const shapes,
    const vector_stroke* _Nullable const strokes,
    const float* _Nullable const dashes,
    vector_placement* _Nullable const placements,
    const vector_storage before,
    const uint32_t index) {
    const vector_shape shape = shapes[index];
    const bool drawable = vector_drawable(view, before);
    const vector_tile_range empty = {};
    const vector_tile_range outline = drawable ? vector_outline_tiles(view, shape, strokes) : empty;
    const vector_tile_range topped = drawable && shape.over != vector_none ? vector_tiles_joined(outline, vector_outline_tiles(view, shapes[shape.over], strokes)) : outline;
    const vector_tile_range shown = shape.mask < index ? vector_tiles_shared(topped, placements[shape.mask].shown) : topped;
    const uint32_t nested = shape.mask < index ? placements[shape.mask].mask_depth : vector_none;
    const uint32_t mask_depth = shape.mask == vector_none ? 0U : nested == vector_none ? vector_none : nested + 1U;
    const uint32_t dash_count = shape.stroke != vector_none ? strokes[shape.stroke].dash_count : 0U;
    const uint32_t dash_slices = vector_dash_slices(view, shape, strokes, dashes);
    const vector_placement placement = {outline, shown, vector_accumulated(before.tiles, 1U), before.curves, mask_depth, vector_shared_mask(shapes, shape, view.shape_count), {}, {}};
    const vector_storage after = {
        vector_accumulated(before.curves, shape.curve_count),
        vector_accumulated(before.tiles, outline.extent.x * outline.extent.y),
        vector_accumulated(before.references, shape.drawn != 0U ? shown.extent.x * shown.extent.y : 0U),
        before.row_shapes + (shape.drawn != 0U ? shown.extent.y : 0U),
        before.mask_depth > mask_depth ? before.mask_depth : mask_depth,
        before.dash_count > dash_count ? before.dash_count : dash_count,
        before.dash_slices > dash_slices ? before.dash_slices : dash_slices
    };
    placements[index] = placement;
    return after;
}

MEANING("Most drawn shapes one tile can hold. changes has a place for each corner of the tile grid, one more a side than there are tiles, and starts at 0")

static inline uint32_t vector_deepest_tile(const vector_view view, const vector_shape* _Nullable const shapes, const vector_placement* _Nullable const placements, uint32_t* _Nullable const changes) {
    const simd_uint2 grid = vector_tile_grid(view);
    const uint32_t stride = grid.x + 1U;
    uint32_t most = 0U;
    for (uint32_t index = 0U; index < view.shape_count; ++index) {
        const simd_uint2 first = placements[index].shown.first;
        const simd_uint2 last = first + placements[index].shown.extent;
        const uint32_t drawn = shapes[index].drawn != 0U && placements[index].shown.extent.x > 0U ? 1U : 0U;
        changes[first.y * stride + first.x] += drawn;
        changes[first.y * stride + last.x] -= drawn;
        changes[last.y * stride + first.x] -= drawn;
        changes[last.y * stride + last.x] += drawn;
    }
    for (uint32_t row = 0U; row < grid.y; ++row) {
        for (uint32_t column = 0U; column < grid.x; ++column) {
            const uint32_t left = column > 0U ? changes[row * stride + column - 1U] : 0U;
            const uint32_t above = row > 0U ? changes[(row - 1U) * stride + column] : 0U;
            const uint32_t corner = column > 0U && row > 0U ? changes[(row - 1U) * stride + column - 1U] : 0U;
            changes[row * stride + column] += left + above - corner;
            most = changes[row * stride + column] > most ? changes[row * stride + column] : most;
        }
    }
    return most;
}

// --- [LAYERS]

static inline uint32_t vector_layer_planes(const vector_view view,
    const vector_shape* _Nullable const shapes,
    const vector_paint* _Nullable const paints,
    vector_placement* _Nullable const placements,
    const uint32_t coverage) {
    uint32_t planes = coverage;
    for (uint32_t index = 0U; index < view.shape_count; ++index) {
        const vector_shape shape = shapes[index];
        vector_placement* const placement = placements + index;
        const simd_uint2 extent = vector_tiles_shared(placement->outline, placement->shown).extent;
        const uint32_t outline = extent.x * extent.y;
        const uint32_t shown = placement->shown.extent.x * placement->shown.extent.y;
        const uint32_t mesh = outline > 0U && shape.paint != vector_none && paints[shape.paint].kind == vector_paint_kind_mesh
                                  ? vector_mesh_rounds(paints[shape.paint].count, paints[shape.paint].columns)
                                  : 0U;
        const uint32_t shared = placement->shared_mask == vector_none ? 0U : placements[placement->shared_mask].mask_depth + 1U;
        const uint32_t upper = shape.over == vector_none ? 0U : placements[shape.over].mask_depth - shared;
        const uint32_t depth = placement->mask_depth > upper ? placement->mask_depth : upper;
        const uint32_t masks = shape.drawn != 0U && shown > 0U && depth > vector_mask_window ? 1U + (depth - 1U) / vector_mask_window : 0U;
        const vector_layer_range shaded = {planes, mesh};
        planes = vector_accumulated(planes, mesh > 0U ? vector_layer_words * outline : 0U);
        const vector_layer_range clipped = {planes, masks};
        planes = vector_accumulated(planes, masks > 0U ? vector_layer_words * shown : 0U);
        placement->mesh = shaded;
        placement->masks = clipped;
    }
    return planes;
}

static inline uint32_t vector_layer_passes(const vector_view view, const vector_placement placement, const bool mesh) {
    const uint32_t full = placement.shown.extent.y * view.tile_size;
    const uint32_t available = view.height - placement.shown.first.y * view.tile_size;
    const uint32_t height = full < available ? full : available;
    const uint32_t rows = vector_tile_grid(view).y;
    return mesh ? placement.mesh.rounds : rows > 0U ? placement.masks.rounds * (height / rows + (height % rows != 0U)) : 0U;
}

static inline vector_layer_request vector_layer_at(const vector_view view, const vector_placement placement, const bool mesh, const uint32_t shape, const uint32_t index) {
    const vector_tile_range bounds = mesh ? vector_tiles_shared(placement.outline, placement.shown) : placement.shown;
    const simd_uint2 origin = bounds.first * view.tile_size;
    const simd_uint2 size = simd_min(bounds.extent * view.tile_size, simd_make_uint2(view.width, view.height) - origin);
    const uint32_t rows = mesh ? size.y : vector_tile_grid(view).y;
    const uint32_t rounds = mesh ? placement.mesh.rounds : placement.masks.rounds;
    const uint32_t row = (index / rounds) * rows;
    const vector_layer_request request = {{origin.x, origin.y + row}, {size.x, size.y - row < rows ? size.y - row : rows}, shape, index % rounds};
    return request;
}

static inline size_t vector_mask_scratch(const vector_view view, const vector_placement placement) {
    const simd_uint2 band = placement.masks.rounds > 0U ? vector_layer_at(view, placement, false, 0U, 0U).extent : simd_make_uint2(0U, 0U);
    return sizeof(vector_mask_cursor) * vector_layer_paints * band.x * band.y;
}

static inline vector_resolve_kind vector_resolve_kind_of(const vector_storage storage, const bool meshes) {
    return meshes || storage.mask_depth > vector_shallow_masks ? vector_resolve_kind_nested : storage.mask_depth > 0U ? vector_resolve_kind_masked : vector_resolve_kind_plain;
}

static inline uint32_t vector_resolve_passes(const vector_resolve_kind kind, const uint32_t deepest) { return 1U + (deepest > 0U ? deepest - 1U : 0U) / vector_resolve_layers(kind); }

static inline vector_resolve_request vector_resolve_at(const vector_resolve_kind kind, const uint32_t passes, const uint32_t index) {
    const vector_resolve_request request = {index * vector_resolve_layers(kind), index + 1U == passes};
    return request;
}

#pragma clang unsafe_buffer_usage end

#ifdef __cplusplus
}
#endif

#endif
