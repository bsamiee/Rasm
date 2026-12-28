#pragma once

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "tiles.h"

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

#include "drawings.h"
#include "paints.h"
#include "paths.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { vector_layer_words = sizeof(packed_float4) / sizeof(uint32_t), vector_layer_paints = 2U, vector_resolve_contributors = 24U, vector_mask_window = 8U, vector_shallow_masks = 2U };

// --- [TYPES] ---------------------------------------------------------------------------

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

typedef struct vector_storage {
    uint32_t curves;
    uint32_t tiles MEANING("Tiles of all shapes. The buffer holds one more, the empty tile 0");
    uint32_t references;
    uint32_t row_shapes;
    uint32_t mask_depth;
    uint32_t dash_count;
    uint32_t spans MEANING("Spans measured in this view for strokes whose lengths are pixels");
} vector_storage;

typedef enum __attribute__((enum_extensibility(closed))) vector_resolve_kind : uint32_t { vector_resolve_kind_plain, vector_resolve_kind_masked, vector_resolve_kind_nested } vector_resolve_kind;

typedef struct vector_resolve_request {
    uint32_t first MEANING("Layers of each tile that earlier passes have drawn");
    uint32_t last MEANING("1 for the pass that writes the picture");
} vector_resolve_request;

static_assert(sizeof(vector_view) == 84U && alignof(vector_view) == 4U);
static_assert(__builtin_offsetof(vector_view, background) == 36U && __builtin_offsetof(vector_view, width) == 52U && __builtin_offsetof(vector_view, tolerance) == 72U);
static_assert(sizeof(vector_resolve_request) == 8U && alignof(vector_resolve_request) == 4U);
static_assert(sizeof(vector_storage) == 28U && alignof(vector_storage) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline simd_uint2 vector_tile_grid(const vector_view view) {
    const uint32_t side = view.tile_size > 0U ? view.tile_size : 1U;
    const simd_uint2 grid = {view.width / side + (view.width % side != 0U), view.height / side + (view.height % side != 0U)};
    return grid;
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

#else

#ifdef __cplusplus
extern "C" {
#endif

// --- [COVERAGE]

[[gnu::nothrow]] uint32_t vector_distance_rounds(vector_view view, vector_totals totals, simd_uint2 extent, float reach);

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

// --- [PLACEMENT]

#pragma clang unsafe_buffer_usage begin

static inline simd_float3x3 vector_shape_matrix(const vector_view view, const vector_shape shape) {
    const metal_packed_float3x3 scene = view.transform;
    return simd_mul(simd_matrix(simd_make_float3(scene.c0.x, scene.c0.y, scene.c0.z), simd_make_float3(scene.c1.x, scene.c1.y, scene.c1.z), simd_make_float3(scene.c2.x, scene.c2.y, scene.c2.z)),
        simd_matrix(simd_make_float3(shape.transform.rows[0], 0.0F), simd_make_float3(shape.transform.rows[1], 0.0F), simd_make_float3(shape.transform.rows[2], 1.0F)));
}

static inline vector_stroke vector_stroke_of(const vector_shape shape, const vector_stroke* _Nullable const strokes) {
    const vector_stroke plain = {};
    return strokes != nullptr && shape.stroke != vector_none ? strokes[shape.stroke] : plain;
}

static inline vector_tile_range vector_outline_tiles(const vector_view view, const vector_shape shape, const vector_stroke* _Nullable const strokes) {
    const vector_stroke stroke = vector_stroke_of(shape, strokes);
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

MEANING("Scale of a matrix that only scales, turns, mirrors and moves the plane, 0 for any other") static inline float vector_plane_scale(const simd_float3x3 matrix) {
    const simd_float2 across = simd_make_float2(matrix.columns[0]);
    const simd_float2 down = simd_make_float2(matrix.columns[1]);
    const float squared = simd_length_squared(across);
    const float skewed = simd_reduce_max(simd_abs(simd_make_float2(simd_dot(across, down), squared - simd_length_squared(down))));
    const bool even = matrix.columns[0].z == 0.0F && matrix.columns[1].z == 0.0F && matrix.columns[2].z > 0.0F && skewed <= 0x1p-20F * squared;
    return even ? simd_length(across) / matrix.columns[2].z : 0.0F;
}

static inline bool vector_drawable(const vector_view view, const vector_storage storage) {
    return view.tile_size != 0U && view.tile_size <= UINT16_MAX && simd_reduce_max(vector_tile_grid(view)) <= vector_grid_limit && view.shape_count <= vector_shape_limit
           && storage.curves <= vector_curve_limit && storage.mask_depth <= view.shape_count && storage.dash_count <= vector_dash_limit && storage.tiles < vector_none
           && storage.references < vector_none;
}

static inline uint32_t vector_accumulated(const uint32_t before, const uint32_t count) { return count > vector_none - before ? vector_none : before + count; }

[[gnu::nothrow]] uint32_t vector_shared_mask(const vector_shape* _Nullable shapes, vector_shape shape, uint32_t count);

MEANING("Places the shape after the ones before it, whose storage is given, and returns the storage up to and with it. Hosts fold it over all shapes from an empty storage")

static inline vector_storage vector_arranged(const vector_view view,
    const vector_shape* _Nullable const shapes,
    const vector_stroke* _Nullable const strokes,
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
    const vector_stroke stroke = vector_stroke_of(shape, strokes);
    const bool scaled = outline.extent.x != 0U && stroke.space == vector_width_space_pixels && vector_stroke_measured(stroke);
    const float scale = scaled ? vector_plane_scale(vector_shape_matrix(view, shape)) : 1.0F;
    const bool measured = scale == 0.0F;
    const vector_placement placement = {
        outline,
        shown,
        vector_accumulated(before.tiles, 1U),
        before.curves,
        mask_depth,
        vector_shared_mask(shapes, shape, view.shape_count),
        {},
        {},
        measured ? 1.0F : scale,
        measured ? before.spans : vector_none
    };
    const vector_storage after = {
        vector_accumulated(before.curves, shape.curve_count),
        vector_accumulated(before.tiles, outline.extent.x * outline.extent.y),
        vector_accumulated(before.references, shape.drawn != 0U ? shown.extent.x * shown.extent.y : 0U),
        before.row_shapes + (shape.drawn != 0U ? shown.extent.y : 0U),
        before.mask_depth > mask_depth ? before.mask_depth : mask_depth,
        before.dash_count > stroke.dash_count ? before.dash_count : stroke.dash_count,
        vector_accumulated(before.spans, measured ? shape.curve_count : 0U)
    };
    placements[index] = placement;
    return after;
}

[[gnu::nothrow]] MEANING("Fills the spans measured in this view, as many as the storage counts, and returns the most pieces its outlines can hold, vector_none beyond the addressable range") uint32_t
    vector_placed_measure(vector_view view,
        const vector_shape* _Nullable shapes,
        const vector_stroke* _Nullable strokes,
        const float* _Nullable dashes,
        const vector_placement* _Nullable placements,
        const vector_curve* _Nullable curves,
        uint32_t curve_count,
        const vector_contour* _Nullable contours,
        uint32_t contour_count,
        const vector_span* _Nullable spans,
        vector_span* _Nullable placed);

[[gnu::nothrow]] MEANING("Most drawn shapes one tile can hold. changes has a place for each corner of the tile grid, one more a side than there are tiles, and starts at 0") uint32_t
    vector_deepest_tile(vector_view view, const vector_shape* _Nullable shapes, const vector_placement* _Nullable placements, uint32_t* _Nullable changes);

// --- [LAYERS]

[[gnu::nothrow]] uint32_t vector_layer_planes(vector_view view, const vector_shape* _Nullable shapes, const vector_paint* _Nullable paints, vector_placement* _Nullable placements, uint32_t coverage);

static inline uint32_t vector_layer_passes(const vector_view view, const vector_placement placement, const bool mesh) {
    const uint32_t full = placement.shown.extent.y * view.tile_size;
    const uint32_t available = view.height - placement.shown.first.y * view.tile_size;
    const uint32_t height = full < available ? full : available;
    const uint32_t rows = vector_tile_grid(view).y;
    return mesh ? placement.mesh.rounds : rows > 0U ? placement.masks.rounds * (height / rows + (height % rows != 0U)) : 0U;
}

static inline vector_layer_request vector_layer_at(const vector_view view, const vector_placement placement, const bool mesh, const uint32_t shape, const uint32_t pass) {
    const vector_tile_range bounds = mesh ? vector_tiles_shared(placement.outline, placement.shown) : placement.shown;
    const simd_uint2 origin = bounds.first * view.tile_size;
    const simd_uint2 size = simd_min(bounds.extent * view.tile_size, simd_make_uint2(view.width, view.height) - origin);
    const uint32_t rows = mesh ? size.y : vector_tile_grid(view).y;
    const uint32_t rounds = mesh ? placement.mesh.rounds : placement.masks.rounds;
    const uint32_t row = (pass / rounds) * rows;
    const vector_layer_request request = {{origin.x, origin.y + row}, {size.x, size.y - row < rows ? size.y - row : rows}, shape, pass % rounds};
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
