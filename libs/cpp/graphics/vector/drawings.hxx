#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/primitives.h"

#include "drawings.h"
#include "paints.h"
#include "paths.h"

#ifndef __METAL_VERSION__
#include <cstddef>
#include <numbers>
#include <span>

#include "data/outcomes/borrowed.hxx"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t {
    vector_block_alignment = 16U,
    vector_item_limit = 1U << 24U,
    vector_instance_limit MEANING("Items as often as their copies place them") = 1U << 28U,
    vector_nesting_limit = 1U << 8U,
    vector_pixel_steps MEANING("Places along a pixel that the ends of arcs lie on, so neighbors meet") = 1U << 11U,
    vector_curve_pieces MEANING("Dashes one curve can show in a window. Finer ones show as their mean") = 1U << 20U,
    vector_ramp_window MEANING("Stops of a ramp one dispatch mixes") = 1U << 12U
};

CONSTANT uint32_t vector_tile_side = 1U << 4U;

enum : uint32_t {
    vector_tile_pixels = vector_tile_side * vector_tile_side,
    vector_strip_tiles = 1U << 5U,
    vector_window_strips = 1U << 2U,
    vector_window_tiles = vector_window_strips * vector_strip_tiles,
    vector_window_side = vector_window_tiles * vector_tile_side,
    vector_pixel_segments MEANING("Segments of a tile each pixel goes through itself. The coverage of a fuller tile is found once and kept") = 1U << 8U,
    vector_sample_rows = 1U << 4U,
    vector_sample_columns = 1U << 5U,
    vector_dense_segments MEANING("Segments one dispatch goes through for a pixel of a fuller tile") = 1U << 11U,
    vector_area_words = 1U + vector_sample_rows,
    vector_held_levels = 1U << 2U,
    vector_held_bytes = 44U,
    vector_progress_bytes = 224U,
    vector_composite_steps = 1U << 13U
};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [DRAWING]

struct vector_item {
    packed_float3x2 transform MEANING("Space of the path to the drawing, or to the space its copies are placed from");
    packed_float4 bounds MEANING("Corners of the box around the path");
    packed_float4 tint MEANING("Straight color and opacity multiplied into the paint");
    uint32_t first_curve;
    uint32_t curve_count;
    uint32_t stroke;
    uint32_t paint MEANING("vector_none for the clip of its level");
    uint32_t level MEANING("Innermost level around it, vector_none for none");
    uint32_t overprint;
    uint32_t id;
    uint32_t node MEANING("Row of its node in the drawing");
    uint32_t seed;
    vector_fill_rule fill_rule;
    vector_paint_space paint_space;
    uint32_t blend_mode;
};

enum __attribute__((flag_enum)) vector_level_flags : uint16_t {
    vector_level_flags_none = 0U,
    vector_level_flags_clipped = 1U << 0U,
    vector_level_flags_held MEANING("Its nodes composite in a color of their own, which then composites as one") = 1U << 1U,
    vector_level_flags_isolated = 1U << 2U,
    vector_level_flags_knockout MEANING("Nodes directly inside composite with what the nearest held level stands on") = 1U << 3U,
    vector_level_flags_shaped MEANING("Opacity and mask count as shape") = 1U << 4U,
    vector_level_flags_mask MEANING("Its color becomes the mask of the level around it") = 1U << 5U,
    vector_level_flags_colored MEANING("Its colors are read, and not its opacity") = 1U << 6U,
    vector_level_flags_inverted = 1U << 7U,
    vector_level_flags_opaque MEANING("A node inside that covers a tile hides what lies below the outermost level") = 1U << 8U,
    vector_level_flags_linear MEANING("The page is linear in the color of a node inside") = 1U << 9U,
    vector_level_flags_unseen MEANING("Part of a mask, which no result names") = 1U << 10U,
    vector_level_flags_light MEANING("Its colors are read as linear light") = 1U << 11U,
    vector_level_flags_masked MEANING("The level after it is its mask") = 1U << 12U
};

struct vector_level {
    uint32_t parent;
    uint32_t last MEANING("One past the last level inside it");
    uint32_t clip MEANING("Placed shape it shows through, vector_none where that is out of view");
    uint32_t depth MEANING("Held levels around it and itself");
    uint32_t first_value;
    uint32_t value_count;
    float opacity;
    float outside MEANING("Mask where none of its artwork is drawn, once the level is placed");
    packed_float3 backdrop MEANING("Color the colors of a mask are read over");
    packed_float3 weights MEANING("Share of each channel in the value read from them, 0 for the usual ones");
    uint32_t id;
    uint16_t blend_mode;
    vector_level_flags flags;
};

struct vector_batch {
    packed_float3x2 transform MEANING("Space the copies are placed in to the drawing");
    packed_float2 column;
    packed_float2 row;
    float row_shift;
    int32_t cell MEANING("First repeat along a row, and first row")[2];
    uint32_t cells[2];
    uint32_t first_placement;
    uint32_t placement_count;
    uint32_t first_item;
    uint32_t item_count;
    uint32_t first_instance;
    uint32_t first_level;
    uint32_t level_count;
    uint32_t first_placed_level MEANING("Number of the first level of the first copy, once every copy has levels of its own");
    packed_float4 bounds MEANING("Corners of the box around one repeat, in the space the copies are placed in");
    packed_float4 clip MEANING("Corners of the box in the drawing its clips leave, without end where there is none");
    float margin MEANING("Pixels beyond the box that lines sized in pixels reach");
    float viewport_margin;
    float drawing_margin;
};

struct vector_rows {
    uint32_t first MEANING("Place in the block, in steps of vector_block_alignment bytes");
    uint32_t count;
};

struct vector_block {
    vector_rows items;
    vector_rows levels;
    vector_rows batches;
    vector_rows placements;
    vector_rows curves;
    vector_rows contours;
    vector_rows spans;
    vector_rows strokes;
    vector_rows dashes;
    vector_rows stations;
    vector_rows paints;
    vector_rows stops;
    vector_rows mesh_points;
    vector_rows sites;
    vector_rows values;
    vector_rows nodes MEANING("First item of each node and one past the last, so a range of nodes is a range of items");
    vector_rows drawn MEANING("Curves of all items before each one and past the last, in 64 bits");
    vector_rows measured MEANING("Items with a stroke whose dashes, tapers or stations are lengths in pixels");
    vector_rows uneven MEANING("Those of them their own transform stretches, whose lengths no single scale gives in any view");
    vector_rows looks MEANING("What each shape and copy shows, in painting order, for the drawing after this one to be compared with");
    vector_rows branches MEANING("The input and output ranges of subtrees at their original positions");
    uint32_t mixed_stops;
    uint32_t mixed_points;
    uint32_t mixed_sites;
    shading_color_encoding encoding;
    uint16_t depth MEANING("Most held levels inside each other");
    uint16_t inks;
    uint32_t length MEANING("Bytes of the whole block, in steps of vector_block_alignment");
    vector_process process;
};

// --- [OUTLINES]

struct vector_span {
    float distance MEANING("Length of the contour before this curve");
    float whole MEANING("Length of the contour");
    uint32_t contour;
    uint32_t previous MEANING("Curve of some length before this one along the contour, vector_none where there is none");
    uint32_t next MEANING("Curve of some length after this one along the contour, vector_none where there is none");
    uint16_t channels MEANING("Distance channels along this curve, one bit each");
    uint16_t closing MEANING("Distance channels of the line closing an open fill");
};

struct vector_piece {
    uint32_t placed;
    uint32_t curve;
    uint32_t dash MEANING("Number of the dash along its contour, 0 for a fill or a solid stroke and vector_none for an arrowhead, at the start of the contour where the piece lies at 0");
    float start MEANING("Distance along the contour, minus infinity where the line runs on over the seam of a closed path");
    float end MEANING("Distance along the contour, infinity where the line runs on over the seam");
};

struct vector_arc {
    packed_float2 start;
    packed_float2 control;
    packed_float2 end;
    uint32_t placed MEANING("Placed shape it belongs to");
    uint32_t channels;
};

struct vector_run {
    uint32_t contour;
    packed_float2 along MEANING("Distance along the contour where an arc of the middle of a stroke begins and where it ends, in units of the stroke");
    packed_float2 half_width MEANING("Half the width of the line there, square to it, in pixels, and below 0 in a view that mirrors it");
    packed_float2 pressure MEANING("Share the line has there of the width stated");
};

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
    uint32_t segments;
    uint32_t middles MEANING("Pieces of the middles of strokes, where a view traces them");
    uint32_t edges MEANING("Runs of outlines the nodes lie on one side of alone, where a view measures distances");
};

struct vector_totals {
    vector_room room MEANING("Rows the counting passes had room for");
    vector_room found MEANING("Rows they needed");
    uint32_t listed;
    uint32_t most MEANING("Segments of the fullest tile, vector_none where a count passes 32 bits");
    uint32_t dense MEANING("Crowded tiles whose coverage one pass finds");
    uint32_t partitioned MEANING("Crowded tiles whose winding is put together over several passes");
    uint32_t strips MEANING("Strips of the placed shapes that fit in full");
    uint32_t deep MEANING("Tiles that take more steps or held levels than one dispatch has");
    uint32_t steps MEANING("Most steps of one pixel over all its passes");
    uint32_t reserved;
};

struct vector_window {
    packed_float2 viewport;
    packed_float3x3 matrix MEANING("Drawing to pixels of the window");
    packed_float4 background MEANING("Premultiplied");
    uint32_t origin MEANING("Pixel of the page at the corner of the window, which noise counts from")[2];
    uint32_t extent[2];
    uint32_t first MEANING("Pixel of the window where the view begins. What lies beside the view only ends distances")[2];
    uint32_t drawn MEANING("Pixels of the view in the window")[2];
    uint32_t place MEANING("Pixel of the results where the first of them goes")[2];
    uint32_t root MEANING("Level the nodes drawn lie in, vector_none for the page itself");
    uint32_t batch_count;
    uint32_t instance_count;
    uint32_t level_count;
    uint32_t span_count;
    uint32_t regions;
    float flatness;
    float dither;
    shading_color_encoding encoding;
    uint32_t first_ink;
    vector_room room;
};

struct vector_distance_part {
    packed_float2 corner MEANING("Corner of the window in the pixels of a tree, which holds the edges or the middles of a whole view");
    float extent MEANING("Pixels along the longer side of all the tree covers");
    float reach;
    uint32_t first MEANING("First row of the window among those of the tree");
};

// --- [PLACED_SHAPES]

struct vector_tile_range {
    simd_uint2 first;
    simd_uint2 extent;
};

struct vector_placed {
    packed_float3x3 matrix MEANING("Space of the path to pixels of the window");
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
    packed_float4 axes MEANING("Path axes in the drawing, before the view");
    uint32_t copy MEANING("Copy of the batch, over all repeats of the window");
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

struct vector_edge {
    packed_float2 start;
    packed_float2 control;
    packed_float2 end;
    packed_float2 along MEANING("Distance along its stroke at both ends, 0 for an outline");
    packed_float2 half_width MEANING("Of its stroke at both ends, 0 for an outline");
    float side MEANING("1 where the left of its stroke lies on its left, -1 in a view that mirrors the stroke");
    uint32_t channels;
};

struct vector_crowded_tile {
    uint32_t placed;
    uint32_t tile;
    uint32_t place MEANING("Column in the lower half, row in the upper");
};

struct vector_found {
    vector_hit hit;
    uint32_t batch;
    uint32_t item MEANING("vector_none past the last");
    uint32_t inside;
};

struct vector_query_part {
    vector_query query;
    uint32_t window MEANING("Number of the window among those of the view");
    uint32_t window_count;
    uint32_t placed_count;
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
    uint32_t bottom MEANING("First reference for picking, including the shapes a solid fill hides from compositing");
    uint32_t first;
    uint32_t count;
    uint32_t linear MEANING("First reference after which every one is linear in what lies below it");
    uint32_t deep MEANING("Place in the list of deep tiles, vector_none for one that a single dispatch finishes");
};

struct vector_deep_request {
    uint32_t first MEANING("First deep tile of the batch");
    uint32_t round MEANING("Dispatch of a pixel that takes several, or all of them where one draw finishes it");
    uint32_t held MEANING("Levels a pixel has room for, 0 for the tiles one dispatch finishes");
    packed_float2 page MEANING("Pixels of the target a draw covers");
};

enum vector_result_constant : uint32_t { vector_result_constant_color, vector_result_constant_coverage, vector_result_constant_identity, vector_result_constant_multichannel };

static_assert(sizeof(vector_span) == 24U && sizeof(vector_piece) == 20U && sizeof(vector_arc) == 32U && sizeof(vector_run) == 28U);
static_assert(sizeof(vector_item) == 100U && alignof(vector_item) == 4U);
static_assert(sizeof(vector_level) == 64U && sizeof(vector_batch) == 136U && sizeof(vector_block) == 196U);
static_assert(sizeof(vector_room) == 48U && sizeof(vector_totals) == 128U && sizeof(vector_window) == 188U && sizeof(vector_distance_part) == 20U);
static_assert(sizeof(vector_tile_range) == 16U && alignof(vector_tile_range) == 8U);
static_assert(sizeof(vector_placed) == 120U && alignof(vector_placed) == 8U && __builtin_offsetof(vector_placed, tiles) == 72U);
static_assert(sizeof(vector_strip) == 20U && sizeof(vector_tile) == 16U && sizeof(vector_segment) == 32U && sizeof(vector_edge) == 48U && sizeof(vector_crowded_tile) == 12U);
static_assert(sizeof(vector_found) == 44U && sizeof(vector_query_part) == 28U);
static_assert(sizeof(vector_reference) == 8U && sizeof(vector_tile_list) == 20U && sizeof(vector_row_shapes) == 8U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}

namespace graphics::vector {

struct Block {
    std::span<const std::byte> bytes;

    explicit Block(const vector_block& header [[clang::lifetimebound]])
        : bytes{data::outcomes::borrowed(std::as_bytes(std::span{&header, 1UZ}).data(), std::size_t{header.length} * vector_block_alignment)} {}

    auto header() const -> const vector_block& { return *static_cast<const vector_block*>(__builtin_assume_aligned(bytes.data(), alignof(vector_block))); }

    template <typename Row>
    auto rows(const vector_rows& held) const -> std::span<const Row> {
        const auto place = bytes.subspan(std::size_t{held.first} * vector_block_alignment, std::size_t{held.count} * sizeof(Row));
        return data::outcomes::borrowed(static_cast<const Row*>(__builtin_assume_aligned(place.data(), alignof(Row))), held.count);
    }
};

}

extern "C" {
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Whether a mode gives a result linear in the color below it") static inline bool vector_mode_linear_below(const uint32_t mode) {
    const uint32_t modes = 1U << shading_blend_mode_normal
                           | 1U << shading_blend_mode_dissolve
                           | 1U << shading_blend_mode_multiply
                           | 1U << shading_blend_mode_screen
                           | 1U << shading_blend_mode_hard_light
                           | 1U << shading_blend_mode_exclusion
                           | 1U << shading_blend_mode_add
                           | 1U << shading_blend_mode_subtract
                           | 1U << shading_blend_mode_divide
                           | 1U << shading_blend_mode_linear_light
                           | 1U << shading_blend_mode_linear_burn;
    return (modes >> mode & 1U) != 0U;
}

MEANING("Whether a mode gives a result linear in the color it paints with") static inline bool vector_mode_linear_above(const uint32_t mode) {
    return vector_mode_linear_below(mode) && mode != shading_blend_mode_hard_light && mode != shading_blend_mode_divide && mode != shading_blend_mode_dissolve;
}

MEANING("Farthest a stroke lies from its path, with its joins, ends and arrowheads") static inline float vector_stroke_reach(const vector_stroke stroke) {
#ifdef __METAL_VERSION__
    constexpr float square = M_SQRT2_F;
#else
    constexpr float square = std::numbers::sqrt2_v<float>;
#endif
    const float corner = stroke.join == vector_join_miter && stroke.miter_limit > square ? stroke.miter_limit : square;
    const float even = (stroke.tip.offset < 0.0F ? -stroke.tip.offset : stroke.tip.offset) + 0.5F * stroke.width + stroke.tip.bristles.y;
    const float line = (stroke.excursion > even ? stroke.excursion : even) * corner;
    const float first = 2.0F * (stroke.start.arrow.x + stroke.start.arrow.y);
    const float last = 2.0F * (stroke.end.arrow.x + stroke.end.arrow.y);
    const float start = stroke.start.reach + (line > first ? line : first);
    const float end = stroke.end.reach + (line > last ? line : last);
    return start > end ? start : end;
}

static inline bool vector_stroke_measured(const vector_stroke stroke) { return stroke.dash_count != 0U || stroke.station_count != 0U || stroke.tip.taper.x > 0.0F || stroke.tip.taper.y > 0.0F; }

static inline bool vector_paint_has_ramp(const vector_paint_kind kind) { return kind == vector_paint_kind_linear || kind == vector_paint_kind_radial || kind == vector_paint_kind_conic; }

static inline uint32_t vector_ramp_continuations(const vector_paint paint) {
    return (vector_paint_has_ramp(paint.kind) || paint.kind == vector_paint_kind_freeform) && paint.count > 0U ? (paint.count - 1U) / vector_ramp_window : 0U;
}

static inline uint32_t vector_steps(const uint32_t count, const uint32_t step) { return count / step + (count % step != 0U ? 1U : 0U); }

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint simd_lanes = vector_strip_tiles;

// --- [TYPES] ---------------------------------------------------------------------------

struct Drawing_block {
    const device uchar* bytes;

    auto header() const -> const device vector_block& { return *reinterpret_cast<const device vector_block*>(bytes); }

    template <typename Row>
    auto rows(const vector_rows held) const -> const device Row* {
        return reinterpret_cast<const device Row*>(bytes + size_t(held.first) * vector_block_alignment);
    }

    auto items() const -> const device vector_item* { return rows<vector_item>(header().items); }

    auto levels() const -> const device vector_level* { return rows<vector_level>(header().levels); }

    auto placements() const -> const device vector_placement* { return rows<vector_placement>(header().placements); }

    auto strokes() const -> const device vector_stroke* { return rows<vector_stroke>(header().strokes); }

    auto paints() const -> const device vector_paint* { return rows<vector_paint>(header().paints); }

    auto values() const -> const device float* { return rows<float>(header().values); }
};

struct Strip_place {
    uint strip;
    uint column;

    auto bit() const -> uint { return 1U << column; }

    auto row_in(const vector_strip held) const -> uint { return held.first_tile + metal::popcount(held.crossed & (bit() - 1U)); }
};

struct Shape_tile {
    uint row MEANING("Row of the tile where its outline crosses it, vector_none where it does not");
    bool covered MEANING("Whether it covers the whole tile");

    auto met() const -> bool { return covered || row != vector_none; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto snap_to_subpixel_grid(const float2 at) -> float2 {
    constexpr float grid = float(vector_pixel_steps);
    return metal::rint(at * grid) / grid;
}

static inline auto winding_filled(const int winding, const vector_fill_rule rule) -> bool { return rule == vector_fill_rule_even_odd ? (winding & 1) != 0 : winding != 0; }

static inline auto window_grid(constant vector_window& window) -> uint2 { return uint2(vector_steps(window.extent[0], vector_tile_side), vector_steps(window.extent[1], vector_tile_side)); }

static inline auto tile_index(constant vector_window& window, const uint2 tile) -> uint { return tile.y * window_grid(window).x + tile.x; }

static inline auto window_drawn(constant vector_window& window, const uint2 pixel) -> bool {
    return metal::all(pixel - uint2(window.first[0], window.first[1]) < uint2(window.drawn[0], window.drawn[1]));
}

static inline auto repeat_of(constant vector_batch& batch, const uint copy) -> int2 {
    const uint repeat = copy / metal::max(batch.placement_count, 1U);
    return int2(batch.cell[0], batch.cell[1]) + int2(uint2(repeat % batch.cells[0], repeat / batch.cells[0]));
}

static inline auto shared_tiles(const vector_tile_range one, const vector_tile_range other) -> vector_tile_range {
    const uint2 first = metal::max(one.first, other.first);
    const uint2 end = metal::min(one.first + one.extent, other.first + other.extent);
    return {first, metal::all(first < end) ? end - first : uint2(0U)};
}

static inline auto strips_across(const vector_tile_range tiles) -> uint {
    return tiles.extent.x > 0U ? (tiles.first.x + tiles.extent.x - 1U) / vector_strip_tiles - tiles.first.x / vector_strip_tiles + 1U : 0U;
}

static inline auto strip_at(const device vector_placed& placed, const uint2 tile) -> Strip_place {
    const vector_tile_range tiles = placed.tiles;
    const uint2 at = tile - tiles.first;
    const uint strip = placed.first_strip + at.y * strips_across(tiles) + tile.x / vector_strip_tiles - tiles.first.x / vector_strip_tiles;
    return {metal::all(at < tiles.extent) ? strip : uint(vector_none), tile.x % vector_strip_tiles};
}

static inline auto shape_tile(const device vector_placed* const placed, const device vector_strip* const strips, const uint shape, const uint2 tile) -> Shape_tile {
    const Strip_place at = shape != vector_none ? strip_at(placed[shape], tile) : Strip_place{vector_none, 0U};
    const auto held = [&] {
        const vector_strip strip = strips[at.strip];
        const bool crossed = (strip.crossed & at.bit()) != 0U && strip.first_tile != vector_none;
        return Shape_tile{crossed ? at.row_in(strip) : uint(vector_none), (strip.covered & at.bit()) != 0U};
    };
    return at.strip != vector_none ? held() : Shape_tile{vector_none, false};
}

MEANING("What a mask shows of its group where its own nodes drew a premultiplied color") static inline auto mask_value(
    const vector_level mask, const device float* const values, const shading_color_encoding encoding, const float4 drawn) -> float {
    const bool light = (mask.flags & vector_level_flags_light) != 0;
    const auto colored = [&] {
        const float3 backdrop(mask.backdrop);
        const float3 over = (light ? transfer_decoded(drawn, encoding) : drawn).rgb + (1.0F - drawn.a) * (light ? transfer_decoded(backdrop, encoding) : backdrop);
        const float3 usual = light ? luminance_weights(shading_encoding_gamut(encoding)) : float3(0.3F, 0.59F, 0.11F);
        const float3 stated(mask.weights);
        return luminance(over, metal::any(stated != 0.0F) ? stated : usual);
    };
    const float read = (mask.flags & vector_level_flags_colored) != 0 ? colored() : drawn.a;
    const float value = metal::saturate((mask.flags & vector_level_flags_inverted) != 0 ? 1.0F - read : read);
    const auto curved = [&] {
        const device float* const own = values + mask.first_value;
        const uint last = mask.value_count - 1U;
        const float at = value * float(last);
        const uint below = metal::min(uint(at), last);
        return metal::mix(own[below], own[metal::min(below + 1U, last)], at - float(below));
    };
    return mask.value_count > 0U ? curved() : value;
}

#endif
