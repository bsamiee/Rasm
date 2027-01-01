#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#ifndef __METAL_VERSION__
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { vector_ribbon_group_pieces = 64U, vector_ribbon_group_limit = 1024U, vector_sketch_pass_limit = 8U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) vector_ribbon_slot : uint32_t {
    vector_ribbon_slot_ribbons,
    vector_ribbon_slot_paths,
    vector_ribbon_slot_joints,
    vector_ribbon_slot_distances MEANING("Distance of each joint along its path, in units of the joints"),
    vector_ribbon_slot_strokes,
    vector_ribbon_slot_view,
    vector_ribbon_slot_dashes,
    vector_ribbon_slot_paints,
    vector_ribbon_slot_media MEANING("A vector_medium for each stroke"),
    vector_ribbon_slot_page,
    vector_ribbon_slot_stations,
    vector_ribbon_slot_sketches MEANING("A vector_sketch for each stroke"),
    vector_ribbon_slot_softness MEANING("Share of the half width over which colored joints fade to clear"),
    vector_ribbon_slot_ranges MEANING("A vector_ribbon_range for each object group"),
    vector_ribbon_slot_dispatch MEANING("The vector_ribbon_dispatch of the draw, and all of them for vector_ribbon_dispatches"),
    vector_ribbon_slot_drawn MEANING("Rows the GPU drew, one word. This and the slots after it serve the kernels that write ranges and draws for such rows"),
    vector_ribbon_slot_capacity MEANING("Rows there is room for, one word"),
    vector_ribbon_slot_layers MEANING("Most layers of a row, one word. A long row takes one draw for each, after one for the short rows before it"),
    vector_ribbon_slot_counts MEANING("Ranges each row takes, 0 past the rows drawn"),
    vector_ribbon_slot_flags MEANING("1 for each row too long for one object group"),
    vector_ribbon_slot_range_sums MEANING("Sums of the counts, one more than the rows"),
    vector_ribbon_slot_flag_sums MEANING("Sums of the flags, one more than the rows"),
    vector_ribbon_slot_places MEANING("Long rows in order")
} vector_ribbon_slot;

MEANING("Choices of a pipeline. One left out is false") typedef enum __attribute__((enum_extensibility(closed))) vector_ribbon_constant : uint32_t {
    vector_ribbon_constant_gathers MEANING("Each line gathers its ink in a second color attachment and is laid once, so it keeps one tone where it crosses itself. Without it the pipeline blends "
                                           "premultiplied color over the target"),
    vector_ribbon_constant_identified MEANING("The third color attachment receives the identity of the line on top"),
    vector_ribbon_constant_inked MEANING("Lines are laid by their medium on the page, their arrowheads even. Without it all is even"),
    vector_ribbon_constant_moves
    MEANING("Lines are drawn as a picture of motion in place of color, without gathering or blending: the unit way each was drawn, right and down, then coverage times pressure. A "
            "shading_motion_field reads it with confident at 1, and its across and down say how many pixels a stroke pushes. The surer stroke stays on top"),
    vector_ribbon_constant_sketched MEANING("Lines are drawn by hand, as their vector_sketch says"),
    vector_ribbon_constant_colored MEANING("Multiply paint by the straight RGBA of the four joint values, including values stated at the two ends"),
    vector_ribbon_constant_ranged MEANING("Object groups take their part of the work from ranges in place of one whole ribbon each, as rows too long for one group need")
} vector_ribbon_constant;

typedef struct vector_joint {
    packed_float3 position MEANING("Place in the model, or on the page with a third number of 0");
    float width MEANING("Factor on the width of the stroke there. A negative sign lifts the pen between this joint and the next");
    packed_float4 values MEANING("Four numbers whose meaning the caller gives, which any control of the stroke can follow");
} vector_joint;

typedef struct vector_ribbon_path {
    uint32_t first_joint MEANING("Joints of a path follow one another, and dashes count from the first");
    uint32_t joint_count;
    uint32_t closed MEANING("1 where the last joint runs on to the first");
} vector_ribbon_path;

typedef struct SUBJECT(form) vector_ribbon_end {
    uint32_t piece MEANING("Piece between two joints, counted from the first of the path. A run over the seam of a closed path counts on past the last piece");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way along that piece");
    packed_float4 values MEANING("The four numbers at the end itself, where they can differ from those between its joints");
} vector_ribbon_end;

typedef struct SUBJECT(variation) vector_sketch {
    uint32_t passes PARAMETER(parameter_unit_one, 0U, vector_sketch_pass_limit, "Times a line is drawn over, each a little beside the others. 0 for once") USUAL(1U, 3U);
    float overshoot MEANING("Farthest a pass runs on past an end of its path, in units of the stroke. The end of a stretch that goes into hiding stays where it is");
    float wobble MEANING("Standard deviation by which a pass strays to a side, in equal parts for its whole length and on its way, in units of the stroke");
    float wavelength PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Length of path over which it strays and comes back, 0 for a straight pass");
    float end_pressure PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the width left at both ends of a path, 1 for an even hand");
    float pressing PARAMETER(parameter_unit_one, 0.01F, 100.0F, "Exponent of the way it grows toward the middle. Below 1 it is reached early") USUAL(0.5F, 2.0F);
    float fading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ink a line loses as the third of its four values grows, as one that lies deep under a surface");
    float fading_reach MEANING("Value at which it has lost all of that share");
    uint32_t seed SEED("Draw of the hand");
} vector_sketch;

typedef struct vector_ribbon_view {
    packed_float4x4 transform MEANING("Space of the joints to clip space");
    packed_float2 extent MEANING("Pixels of the target");
    float scale MEANING("Pixels a unit of the joints takes where the clip distance is 1");
    float nearest MEANING("Least clip distance drawn. A line that passes the eye is cut there");
    uint32_t moving MEANING("1 for a camera that turns. Dashes sized in pixels then keep their place on the line, and halve and double in length as it nears");
} vector_ribbon_view;

typedef struct vector_ribbon {
    uint32_t path MEANING("Path it runs along");
    vector_ribbon_end start;
    vector_ribbon_end end;
    uint32_t stroke;
    uint32_t beneath MEANING("Stroke drawn under this one, as a halo that parts it from what it crosses. vector_none for none");
    uint32_t paint;
    uint32_t beneath_paint MEANING("Paint of the stroke beneath. vector_none takes away what lies there, where lines gather their ink");
    uint32_t identity MEANING("Name the caller gives, written where an attachment for it is bound");
    packed_float2 lean MEANING("Way the pen leans on the page, of length 0 upright and 1 where it lies flat");
} vector_ribbon;

MEANING("Part of a ribbon one object group draws. A row that fits takes one from 0 with all its layers. A longer one takes ranges of vector_ribbon_group_limit groups at most, layer after "
        "layer") typedef struct vector_ribbon_range {
    uint32_t ribbon MEANING("Row among those bound");
    uint32_t first_group MEANING("First mesh group, counted on through the layers of the ribbon");
} vector_ribbon_range;

MEANING("Draw of consecutive ranges, whose first 12 bytes are its indirect arguments") typedef struct vector_ribbon_dispatch {
    uint32_t x MEANING("Object groups, one for each range");
    uint32_t y;
    uint32_t z;
    uint32_t first_range;
} vector_ribbon_dispatch;

static_assert(sizeof(vector_joint) == 32U && alignof(vector_joint) == 4U && __builtin_offsetof(vector_joint, values) == 16U);
static_assert(sizeof(vector_ribbon_path) == 12U && sizeof(vector_ribbon_end) == 24U && alignof(vector_ribbon_end) == 4U);
static_assert(sizeof(vector_sketch) == 36U && alignof(vector_sketch) == 4U);
static_assert(sizeof(vector_ribbon_view) == 84U && alignof(vector_ribbon_view) == 4U && __builtin_offsetof(vector_ribbon_view, extent) == 64U);
static_assert(sizeof(vector_ribbon) == 80U && alignof(vector_ribbon) == 4U && __builtin_offsetof(vector_ribbon, stroke) == 52U);
static_assert(sizeof(vector_ribbon_range) == 8U && alignof(vector_ribbon_range) == 4U && __builtin_offsetof(vector_ribbon_range, first_group) == 4U);
static_assert(sizeof(vector_ribbon_dispatch) == 16U && alignof(vector_ribbon_dispatch) == 4U && __builtin_offsetof(vector_ribbon_dispatch, first_range) == 12U);

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("One layer per sketch pass and one for a halo, each paired with a resolve layer when gathering ink") MEMBER(vector_ribbon, layerCount(passes:halo:gathers:)) static inline uint32_t
vector_ribbon_layers(const uint32_t passes, const bool halo, const bool gathers) {
    const uint32_t limit = vector_sketch_pass_limit;
    const uint32_t drawn = passes == 0U ? 1U : passes;
    const uint32_t layers = (drawn > limit ? limit : drawn) + STATIC_CAST(uint32_t, halo);
    return layers * (1U + STATIC_CAST(uint32_t, gathers));
}
