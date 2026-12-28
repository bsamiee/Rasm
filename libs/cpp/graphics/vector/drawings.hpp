#pragma once

#include "drawings.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/vectors.h"
#include "paints.h"
#include "paths.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <ranges>
#include <span>

#include "data/outcomes/borrowed.hpp"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { vector_block_alignment = 16U, vector_item_limit = 1U << 24U, vector_nesting_limit = 1U << 8U };

PRESET uint32_t vector_tile_side = 1U << 4U;

enum : uint32_t {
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

// --- [DRAWING]

struct vector_item {
    metal_packed_float3x2 transform MEANING("Space of the path to the drawing, or to the space its copies are placed from");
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
    metal_packed_float3x2 transform MEANING("Space the copies are placed in to the drawing");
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
    vector_rows widths;
    vector_rows paints;
    vector_rows stops;
    vector_rows mesh_points;
    vector_rows values;
    vector_rows nodes MEANING("First item of each node and one past the last, so a range of nodes is a range of items");
    vector_rows measured MEANING("Items with a stroke whose dashes, tapers or widths are lengths in pixels");
    uint32_t mixed_stops;
    uint32_t mixed_points;
    shading_color_encoding encoding;
    uint32_t depth MEANING("Most held levels inside each other");
    uint32_t length MEANING("Bytes of the whole block, in steps of vector_block_alignment");
    uint32_t reserved[3];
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
    uint32_t areas MEANING("Words of coverage for each pixel of a tile, over all crowded tiles");
    uint32_t deep MEANING("Tiles that take more steps or held levels than one dispatch has");
    uint32_t steps MEANING("Most steps of one pixel for one region");
    uint32_t reserved;
};

struct vector_window {
    metal_packed_float3x3 matrix MEANING("Drawing to pixels of the window");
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

static_assert(sizeof(vector_item) == 100U && alignof(vector_item) == 4U);
static_assert(sizeof(vector_level) == 64U && sizeof(vector_batch) == 128U && sizeof(vector_block) == 160U);
static_assert(sizeof(vector_room) == 48U && sizeof(vector_totals) == 128U && sizeof(vector_window) == 176U && sizeof(vector_distance_part) == 20U);
static_assert(sizeof(vector_tile_range) == 16U && alignof(vector_tile_range) == 8U);
static_assert(sizeof(vector_placed) == 104U && alignof(vector_placed) == 8U && __builtin_offsetof(vector_placed, tiles) == 72U);
static_assert(sizeof(vector_strip) == 20U && sizeof(vector_tile) == 16U && sizeof(vector_segment) == 32U && sizeof(vector_edge) == 44U && sizeof(vector_crowded_tile) == 12U);
static_assert(sizeof(vector_found) == 44U && sizeof(vector_query_part) == 28U);
static_assert(sizeof(vector_reference) == 8U && sizeof(vector_tile_list) == 16U && sizeof(vector_row_shapes) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Whether a mode gives a result linear in the color below it") static inline bool vector_mode_linear_below(const uint32_t mode) {
    const uint32_t modes = 1U << blending_mode_code_normal
                           | 1U << blending_mode_code_dissolve
                           | 1U << blending_mode_code_multiply
                           | 1U << blending_mode_code_screen
                           | 1U << blending_mode_code_hard_light
                           | 1U << blending_mode_code_exclusion
                           | 1U << blending_mode_code_add
                           | 1U << blending_mode_code_subtract
                           | 1U << blending_mode_code_divide
                           | 1U << blending_mode_code_linear_light
                           | 1U << blending_mode_code_linear_burn;
    return (modes >> mode & 1U) != 0U;
}

MEANING("Whether a mode gives a result linear in the color it paints with") static inline bool vector_mode_linear_above(const uint32_t mode) {
    return vector_mode_linear_below(mode) && mode != blending_mode_code_hard_light && mode != blending_mode_code_divide && mode != blending_mode_code_dissolve;
}

static inline uint32_t vector_steps(const uint32_t count, const uint32_t step) { return count / step + (count % step != 0U); }

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

constexpr constant uint simd_lanes = vector_strip_tiles;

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

static inline auto snap_to_subpixel_grid(const float2 at) -> float2 {
    constexpr float grid = float(vector_pixel_steps);
    return metal::rint(at * grid) / grid;
}

static inline auto winding_filled(const int winding, const vector_fill_rule rule) -> bool { return rule == vector_fill_rule_even_odd ? (winding & 1) != 0 : winding != 0; }

static inline auto area_words(const uint segments) -> uint { return uint(segments > vector_tile_segments) * (segments > vector_dense_window ? vector_area_words : 1U); }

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

struct Shape_tile {
    uint row MEANING("Row of the tile where its outline crosses it, vector_none where it does not");
    bool covered MEANING("Whether it covers the whole tile");

    auto met() const -> bool { return covered || row != vector_none; }
};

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
        const float3 usual = light ? luminance_weights(gamut_of(encoding)) : float3(0.3F, 0.59F, 0.11F);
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

#else

namespace graphics::vector {

// --- [TYPES] ---------------------------------------------------------------------------

struct Box {
    double left{std::numeric_limits<double>::infinity()};
    double top{std::numeric_limits<double>::infinity()};
    double right{-std::numeric_limits<double>::infinity()};
    double bottom{-std::numeric_limits<double>::infinity()};

    constexpr Box() = default;

    constexpr Box(double low_x, double low_y, double high_x, double high_y)
        : left{low_x}, top{low_y}, right{high_x}, bottom{high_y} {}

    explicit constexpr Box(const packed_float4& corners)
        : Box{static_cast<double>(corners.x), static_cast<double>(corners.y), static_cast<double>(corners.z), static_cast<double>(corners.w)} {}

    static constexpr auto endless() -> Box {
        constexpr auto most = double{std::numeric_limits<float>::max()};
        return {-most, -most, most, most};
    }

    static auto around(std::span<const vector_curve> curves) -> Box {
        return std::ranges::fold_left(
            curves, Box{}, [](const Box& held, const vector_curve& curve) static { return held.with(curve.start).with(curve.start_control).with(curve.end_control).with(curve.end); });
    }

    constexpr auto corners() const -> std::array<std::array<double, 2>, 4> { return {{{left, top}, {right, top}, {left, bottom}, {right, bottom}}}; }

    constexpr auto empty() const -> bool { return left > right || top > bottom; }

    constexpr auto with(const packed_float2& point) const -> Box {
        const auto x = static_cast<double>(point.x);
        const auto y = static_cast<double>(point.y);
        return joined({x, y, x, y});
    }

    constexpr auto joined(const Box& other) const -> Box { return {std::min(left, other.left), std::min(top, other.top), std::max(right, other.right), std::max(bottom, other.bottom)}; }

    constexpr auto shared(const Box& other) const -> Box { return {std::max(left, other.left), std::max(top, other.top), std::min(right, other.right), std::min(bottom, other.bottom)}; }

    constexpr auto grown(double margin) const -> Box { return {left - margin, top - margin, right + margin, bottom + margin}; }

    constexpr auto packed() const -> packed_float4 {
        const auto held = empty() ? Box{0.0, 0.0, 0.0, 0.0} : shared(endless());
        return {static_cast<float>(held.left), static_cast<float>(held.top), static_cast<float>(held.right), static_cast<float>(held.bottom)};
    }
};

struct Plane {
    std::array<double, 2> across{1.0, 0.0};
    std::array<double, 2> down{0.0, 1.0};
    std::array<double, 2> origin{};

    constexpr Plane() = default;

    constexpr Plane(std::array<double, 2> x, std::array<double, 2> y, std::array<double, 2> at)
        : across{x}, down{y}, origin{at} {}

    explicit constexpr Plane(const metal_packed_float3x2& matrix)
        : across{static_cast<double>(matrix.rows[0].x), static_cast<double>(matrix.rows[0].y)},
          down{static_cast<double>(matrix.rows[1].x), static_cast<double>(matrix.rows[1].y)},
          origin{static_cast<double>(matrix.rows[2].x), static_cast<double>(matrix.rows[2].y)} {}

    constexpr auto turned(double x, double y) const -> std::array<double, 2> { return {across[0] * x + down[0] * y, across[1] * x + down[1] * y}; }

    constexpr auto at(double x, double y) const -> std::array<double, 2> {
        const auto [moved_x, moved_y] = turned(x, y);
        return {moved_x + origin[0], moved_y + origin[1]};
    }

    constexpr auto operator*(const Plane& inner) const -> Plane { return {turned(inner.across[0], inner.across[1]), turned(inner.down[0], inner.down[1]), at(inner.origin[0], inner.origin[1])}; }

    constexpr auto around(const Box& box) const -> Box {
        return box.empty() ? box : std::ranges::fold_left(box.corners(), Box{}, [this](const Box& held, const std::array<double, 2>& corner) {
            const auto [x, y] = at(corner[0], corner[1]);
            return held.joined({x, y, x, y});
        });
    }

    constexpr auto packed() const -> metal_packed_float3x2 {
        const auto row = [](const std::array<double, 2>& values) static { return packed_float2{static_cast<float>(values[0]), static_cast<float>(values[1])}; };
        return {{row(across), row(down), row(origin)}};
    }
};

struct Block {
    std::span<const std::byte> bytes;

    explicit Block(const void* first)
        : bytes{data::outcomes::borrowed(static_cast<const std::byte*>(first), std::size_t{static_cast<const vector_block*>(first)->length} * vector_block_alignment)} {}

    auto header() const -> const vector_block& { return *static_cast<const vector_block*>(__builtin_assume_aligned(bytes.data(), alignof(vector_block))); }

    template <typename Row>
    auto rows(const vector_rows& held) const -> std::span<const Row> {
        const auto place = bytes.subspan(std::size_t{held.first} * vector_block_alignment, std::size_t{held.count} * sizeof(Row));
        return data::outcomes::borrowed(static_cast<const Row*>(__builtin_assume_aligned(place.data(), alignof(Row))), held.count);
    }
};

}

#endif
