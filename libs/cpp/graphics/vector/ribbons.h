#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifndef __METAL_VERSION__
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

typedef enum vector_ribbon_slot : uint32_t {
    vector_ribbon_slot_ribbons,
    vector_ribbon_slot_paths,
    vector_ribbon_slot_joints,
    vector_ribbon_slot_distances MEANING("Distance of each joint along its path, as vector_ribbons_measure fills it"),
    vector_ribbon_slot_strokes,
    vector_ribbon_slot_view,
    vector_ribbon_slot_dashes,
    vector_ribbon_slot_paints,
    vector_ribbon_slot_media MEANING("A vector_medium for each stroke"),
    vector_ribbon_slot_page
} vector_ribbon_slot;

typedef enum vector_ribbon_constant : uint32_t {
    vector_ribbon_constant_gathers MEANING("Each line gathers its ink in a second color attachment and is laid once, so it keeps one tone where it crosses itself. Without it the pipeline blends "
                                           "premultiplied color over the target"),
    vector_ribbon_constant_identified MEANING("The third color attachment receives the identity of the line on top"),
    vector_ribbon_constant_inked MEANING("Lines are laid by their medium on the page. Without it they are even")
} vector_ribbon_constant;

enum : uint32_t { vector_ribbon_group_pieces = 64U, vector_ribbon_group_limit = 1024U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct vector_joint {
    packed_float3 position MEANING("Place in the model, or on the page with a third number of 0");
    float width MEANING("Factor on the width of the stroke there");
    packed_float4 values MEANING("Four numbers whose meaning the caller gives, which any control of the stroke can follow");
} vector_joint;

typedef struct vector_ribbon_path {
    uint32_t first_joint MEANING("Joints of a path follow one another, and dashes count from the first");
    uint32_t joint_count;
    uint32_t closed MEANING("1 where the last joint runs on to the first");
} vector_ribbon_path;

typedef struct vector_ribbon_end {
    uint32_t piece MEANING("Piece between two joints, counted from the first of the path. A run over the seam of a closed path counts on past the last piece");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way along that piece");
    packed_float4 values MEANING("The four numbers at the end itself, where they can differ from those between its joints");
} vector_ribbon_end;

typedef struct vector_ribbon_view {
    metal_packed_float4x4 transform MEANING("Space of the joints to clip space");
    packed_float2 extent MEANING("Pixels of the target");
    float scale MEANING("Pixels a unit of the joints takes where the clip distance is 1");
    float nearest MEANING("Least clip distance drawn. A line that passes the eye is cut there");
    uint32_t moving MEANING("1 for a camera that turns. Dashes sized in pixels then keep their place on the line, and halve and double in length as it nears");
} vector_ribbon_view;

typedef struct vector_ribbon {
    uint32_t path MEANING("Path it runs along, over at most 65,536 pieces, half as many with a stroke beneath, and half again where lines gather their ink");
    vector_ribbon_end start;
    vector_ribbon_end end;
    uint32_t stroke;
    uint32_t beneath MEANING("Stroke drawn under this one, as a halo that parts it from what it crosses. vector_none for none");
    uint32_t paint;
    uint32_t beneath_paint MEANING("Paint of the stroke beneath. vector_none takes away what lies there, where lines gather their ink");
    uint32_t identity MEANING("Name the caller gives, written where an attachment for it is bound");
} vector_ribbon;

static_assert(sizeof(vector_joint) == 32U && alignof(vector_joint) == 4U && __builtin_offsetof(vector_joint, values) == 16U);
static_assert(sizeof(vector_ribbon_path) == 12U && sizeof(vector_ribbon_end) == 24U && alignof(vector_ribbon_end) == 4U);
static_assert(sizeof(vector_ribbon) == 72U && alignof(vector_ribbon) == 4U && __builtin_offsetof(vector_ribbon, stroke) == 52U);
static_assert(sizeof(vector_ribbon_view) == 84U && alignof(vector_ribbon_view) == 4U && __builtin_offsetof(vector_ribbon_view, extent) == 64U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] MEANING("Fills the distance of each joint along its path, in units of the joints") void vector_ribbons_measure(
    const vector_joint* _Nullable joints, uint32_t joint_count, const vector_ribbon_path* _Nullable paths, uint32_t path_count, float* _Nullable distances);

#ifdef __cplusplus
}
#endif
#endif
