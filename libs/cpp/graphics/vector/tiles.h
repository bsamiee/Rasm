#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifndef __METAL_VERSION__
#include <simd/common.h>
#include <simd/logic.h>
#include <simd/types.h>
#include <simd/vector_make.h>
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t {
    vector_grid_limit = 1U << 11U,
    vector_tile_segments = 1U << 6U,
    vector_dense_window = 1U << 8U,
    vector_distance_window = 1U << 13U,
    vector_sample_rows = 16U,
    vector_sample_columns = 32U,
    vector_dense_segments = vector_sample_columns * vector_tile_segments
};

// --- [TYPES] ---------------------------------------------------------------------------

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
    float unit MEANING("Units of the stroke in one unit of its spans");
    uint32_t first_span MEANING("First of the spans measured in this view, vector_none where those of the path serve");
} vector_placement;

typedef struct vector_tile {
    int32_t backdrop;
    uint32_t first;
    uint32_t count;
    uint32_t dense MEANING("First plane of cached coverage, vector_none for sparse tiles");
} vector_tile;

typedef struct vector_segment {
    packed_float2 start;
    packed_float2 control;
    packed_float2 end;
    float crossing;
    uint32_t tile;
} vector_segment;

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

typedef struct vector_totals {
    uint32_t pieces;
    uint32_t arcs MEANING("Arcs of the pieces held, all of them once every piece fits");
    uint32_t segments;
    uint32_t dense MEANING("Tiles whose coverage is cached in a single pass");
    uint32_t most MEANING("Segments of the fullest tile, vector_none when the outline exceeds the addressable range");
    uint32_t coverage MEANING("Planes of cached coverage, each holding one word per pixel of a tile");
    uint32_t checkpoints MEANING("Tiles whose winding is assembled across passes");
} vector_totals;

typedef struct vector_dense_request {
    uint32_t chunk;
    uint32_t tail MEANING("Capacity of the dense list for partitioned work, which reads from its end; zero reads regular tiles from its start");
} vector_dense_request;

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

// --- [DISTANCES]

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

static_assert(sizeof(vector_distance_request) == 8U && alignof(vector_distance_request) == 4U);
static_assert(sizeof(vector_distance_cursor) == 32U && alignof(vector_distance_cursor) == 4U && vector_grid_limit <= 1U << 16U);
static_assert(sizeof(vector_tile_range) == 16U && alignof(vector_tile_range) == 8U);
static_assert(sizeof(vector_placement) == 72U && alignof(vector_placement) == 8U);
static_assert(__builtin_offsetof(vector_placement, shown) == 16U && __builtin_offsetof(vector_placement, first_tile) == 32U);
static_assert(sizeof(vector_layer_request) == 24U && alignof(vector_layer_request) == 8U);
static_assert(sizeof(vector_mask_cursor) == (vector_sample_rows + 4U) * sizeof(uint32_t));
static_assert(sizeof(vector_tile) == 16U && alignof(vector_tile) == 4U);
static_assert(sizeof(vector_totals) == 28U && alignof(vector_totals) == 4U);
static_assert(sizeof(vector_tile_bin) == 8U && alignof(vector_tile_bin) == 4U);
static_assert(sizeof(vector_tile_row) == 12U && alignof(vector_tile_row) == 4U);
static_assert(sizeof(vector_tile_reference) == 8U && alignof(vector_tile_reference) == 4U);
static_assert(sizeof(vector_dense_request) == 8U && alignof(vector_dense_request) == 4U);
static_assert(sizeof(vector_segment) == 32U && alignof(vector_segment) == 4U);
static_assert(sizeof(vector_exposure) == 16U && alignof(vector_exposure) == 1U);
static_assert(sizeof(vector_exposure_cursor) == 16U && alignof(vector_exposure_cursor) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

static inline auto outline_tile(const vector_placement& placement, const uint2 tile) -> uint {
    const uint2 at = tile - placement.outline.first;
    return metal::all(at < placement.outline.extent) ? placement.first_tile + at.y * placement.outline.extent.x + at.x : 0U;
}

static inline auto coverage_planes(const uint segments) -> uint { return uint(segments > vector_tile_segments) + uint(segments > vector_dense_window) * vector_sample_rows; }

#else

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

#endif
