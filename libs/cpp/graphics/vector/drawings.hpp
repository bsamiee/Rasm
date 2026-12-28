#pragma once

#include "drawings.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "paints.h"
#include "paths.h"

#ifndef __METAL_VERSION__
#include <stdint.h>
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { vector_block_alignment = 16U, vector_item_limit = 1U << 24U, vector_nesting_limit = 1U << 8U };

// --- [TYPES] ---------------------------------------------------------------------------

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
    vector_fill_rule fill_rule;
    vector_paint_space paint_space;
    uint32_t blend_mode;
};

enum __attribute__((flag_enum)) vector_level_flags : uint16_t {
    vector_level_flags_none = 0U,
    vector_level_flags_clipped = 1U << 0U,
    vector_level_flags_held = 1U << 1U MEANING("Its nodes composite in a color of their own, which then composites as one"),
    vector_level_flags_isolated = 1U << 2U,
    vector_level_flags_knockout = 1U << 3U MEANING("Nodes directly inside composite with what the nearest held level stands on"),
    vector_level_flags_shaped = 1U << 4U MEANING("Opacity and mask count as shape"),
    vector_level_flags_mask = 1U << 5U MEANING("Its color becomes the mask of the level around it"),
    vector_level_flags_luminosity = 1U << 6U,
    vector_level_flags_inverted = 1U << 7U,
    vector_level_flags_opaque = 1U << 8U MEANING("A node inside that covers a tile hides what lies below the outermost level"),
    vector_level_flags_linear = 1U << 9U MEANING("The page is linear in the color of a node inside"),
    vector_level_flags_unseen = 1U << 10U MEANING("Part of a mask, which no result names")
};

struct vector_level {
    uint32_t parent;
    uint32_t last MEANING("One past the last level inside it");
    uint32_t clip MEANING("Placed shape it shows through, vector_none where that is out of view");
    uint32_t depth MEANING("Held levels around it and itself");
    uint32_t first_value;
    uint32_t value_count;
    float opacity;
    float outside MEANING("Mask where none of its artwork is drawn");
    packed_float4 backdrop MEANING("Color the luminosity of a mask is read over");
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

static_assert(sizeof(vector_item) == 92U && alignof(vector_item) == 4U);
static_assert(sizeof(vector_level) == 52U && sizeof(vector_batch) == 124U && sizeof(vector_block) == 160U);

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

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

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

#endif
