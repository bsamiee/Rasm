#pragma once

#include "drawings.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/vectors.h"
#include "paths.h"

#ifndef __METAL_VERSION__
#include <stdint.h>
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t {
    vector_tile_side = 1U << 4U,
    vector_tile_pixels = vector_tile_side * vector_tile_side,
    vector_strip_tiles = 1U << 5U,
    vector_window_strips = 1U << 2U,
    vector_window_tiles = vector_window_strips * vector_strip_tiles,
    vector_window_side = vector_window_tiles * vector_tile_side,
    vector_tile_segments = 1U << 6U,
    vector_dense_window = 1U << 8U,
    vector_sample_rows = 1U << 4U,
    vector_sample_columns = 1U << 5U,
    vector_dense_segments = vector_sample_columns * vector_tile_segments,
    vector_area_words = 1U + vector_sample_rows,
    vector_held_levels = 1U << 2U,
    vector_held_bytes = 44U,
    vector_progress_bytes = 224U,
    vector_composite_steps = 1U << 13U
};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [WINDOWS]

struct vector_room {
    uint32_t placed;
    uint32_t curves MEANING("Curves of the placed shapes, each as often as it is placed");
    uint32_t pieces;
    uint32_t arcs;
    uint32_t strips;
    uint32_t tiles;
    uint32_t crowded;
    uint32_t row_shapes;
    uint32_t references;
};

struct vector_totals {
    vector_room room MEANING("Rows the counting passes had room for");
    vector_room found MEANING("Rows they needed");
    uint32_t listed;
    uint32_t segments;
    uint32_t most MEANING("Segments of the fullest tile, vector_none where a count passes 32 bits");
    uint32_t dense MEANING("Crowded tiles whose coverage one pass finds");
    uint32_t partitioned MEANING("Crowded tiles whose winding is put together over several passes");
    uint32_t areas MEANING("Words of coverage for each pixel of a tile, over all crowded tiles");
    uint32_t deep MEANING("Tiles that take more steps or held levels than one dispatch has");
    uint32_t steps MEANING("Most steps of one pixel for one region");
    uint32_t reserved[2];
};

struct vector_window {
    metal_packed_float3x3 matrix MEANING("Drawing to pixels of the window");
    packed_float4 background MEANING("Premultiplied");
    uint32_t origin MEANING("Pixel of the page at the corner of the window, which noise counts from")[2];
    uint32_t extent[2];
    uint32_t place MEANING("Pixel of the results at that corner")[2];
    uint32_t root MEANING("Level the nodes drawn lie in, vector_none for the page itself");
    uint32_t batch_count;
    uint32_t instance_count;
    uint32_t level_count;
    uint32_t span_count;
    uint32_t regions;
    float flatness;
    float dither;
    shading_color_encoding encoding;
    vector_room room;
    uint32_t segments;
};

// --- [PLACED_SHAPES]

struct vector_tile_range {
    simd_uint2 first;
    simd_uint2 extent;
};

struct vector_placed {
    metal_packed_float3x3 matrix MEANING("Space of the path to pixels of the window");
    packed_float4 tint;
    uint32_t item;
    uint32_t batch;
    uint32_t level MEANING("Innermost level around it, vector_none for none");
    uint32_t first_strip;
    uint32_t preceding_curves;
    vector_tile_range tiles MEANING("Tiles of the window it can touch, within every clip around it");
    uint32_t seed MEANING("Random draws that stay with the shape and its copy in every window");
    float unit MEANING("Units of the stroke in one unit of its spans");
    uint32_t first_span MEANING("First of the spans measured in this view, vector_none where those of the path serve");
};

struct vector_measured_instance {
    uint32_t instance;
    uint32_t first_span;
};

struct vector_strip {
    uint32_t crossed MEANING("Tiles its outline crosses, a bit each");
    uint32_t covered MEANING("Tiles it covers whole");
    int32_t winding MEANING("Winding at the left end of the strip");
    uint32_t first_tile MEANING("Row of the first tile it crosses");
    uint32_t placed;
};

struct vector_tile {
    int32_t backdrop MEANING("Winding at the left edge of the tile");
    uint32_t first;
    uint32_t count;
    uint32_t dense MEANING("Place of its coverage in the areas, vector_none for one with few segments");
};

struct vector_segment {
    packed_float2 start;
    packed_float2 control;
    packed_float2 end;
    float crossing MEANING("Height at which it meets the left edge of the tile, NAN where it does not");
    uint32_t arc;
};

struct vector_crowded_tile {
    uint32_t placed;
    uint32_t tile;
    uint32_t place MEANING("Column in the lower half, row in the upper");
};

struct vector_dense_request {
    uint32_t chunk;
    uint32_t tail MEANING("Rows of the list, which partitioned tiles fill from its end. 0 for the tiles at its start");
};

// --- [LISTS]

struct vector_row_shapes {
    uint32_t first;
    uint32_t count;
};

struct vector_reference {
    uint32_t placed;
    uint32_t tile MEANING("Row of the tile, vector_none where the shape covers it whole");
};

struct vector_tile_list {
    uint32_t first;
    uint32_t count;
    uint32_t linear MEANING("First reference after which every one is linear in what lies below it");
    uint32_t deep MEANING("Place in the list of deep tiles, vector_none for one that a single dispatch finishes");
};

struct vector_deep_request {
    uint32_t first MEANING("First deep tile of the batch");
    uint32_t round;
    uint32_t held MEANING("Levels a pixel has room for, 0 for the tiles one dispatch finishes");
    packed_float2 page MEANING("Pixels of the target a draw covers");
};

enum vector_result_constant : uint32_t { vector_result_constant_color, vector_result_constant_coverage, vector_result_constant_identity };

static_assert(sizeof(vector_room) == 36U && sizeof(vector_totals) == 112U && sizeof(vector_window) == 152U);
static_assert(sizeof(vector_tile_range) == 16U && alignof(vector_tile_range) == 8U);
static_assert(sizeof(vector_placed) == 104U && alignof(vector_placed) == 8U && __builtin_offsetof(vector_placed, tiles) == 72U);
static_assert(sizeof(vector_strip) == 20U && sizeof(vector_tile) == 16U && sizeof(vector_segment) == 32U && sizeof(vector_crowded_tile) == 12U);
static_assert(sizeof(vector_reference) == 8U && sizeof(vector_tile_list) == 16U && sizeof(vector_row_shapes) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline uint32_t vector_steps(const uint32_t count, const uint32_t step) { return count / step + (count % step != 0U); }

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

static inline auto snap_to_subpixel_grid(const float2 at) -> float2 {
    constexpr float grid = float(vector_pixel_steps);
    return metal::rint(at * grid) / grid;
}

static inline auto winding_filled(const int winding, const vector_fill_rule rule) -> bool { return rule == vector_fill_rule_evenodd ? (winding & 1) != 0 : winding != 0; }

static inline auto area_words(const uint segments) -> uint { return uint(segments > vector_tile_segments) * (segments > vector_dense_window ? vector_area_words : 1U); }

static inline auto window_grid(constant vector_window& window) -> uint2 { return uint2(vector_steps(window.extent[0], vector_tile_side), vector_steps(window.extent[1], vector_tile_side)); }

static inline auto strips_across(const vector_tile_range tiles) -> uint {
    return tiles.extent.x > 0U ? (tiles.first.x + tiles.extent.x - 1U) / vector_strip_tiles - tiles.first.x / vector_strip_tiles + 1U : 0U;
}

struct Strip_place {
    uint strip;
    uint column;

    auto bit() const -> uint { return 1U << column; }

    auto row_in(const vector_strip held) const -> uint { return held.first_tile + metal::popcount(held.crossed & (bit() - 1U)); }
};

static inline auto strip_at(const device vector_placed& placed, const uint2 tile) -> Strip_place {
    const vector_tile_range tiles = placed.tiles;
    const uint2 at = tile - tiles.first;
    const uint strip = placed.first_strip + at.y * strips_across(tiles) + tile.x / vector_strip_tiles - tiles.first.x / vector_strip_tiles;
    return {metal::all(at < tiles.extent) ? strip : uint(vector_none), tile.x % vector_strip_tiles};
}

#endif
