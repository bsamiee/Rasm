#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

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

typedef struct vector_ribbon {
    uint32_t path MEANING("Path it runs along");
    vector_ribbon_end start;
    vector_ribbon_end end;
    uint32_t stroke;
    uint32_t beneath MEANING("Stroke drawn under this one, as a halo that clears what it crosses. vector_none for none");
    uint32_t paint;
    uint32_t identity MEANING("Name the caller gives, written where an attachment for it is bound");
} vector_ribbon;

static_assert(sizeof(vector_joint) == 32U && alignof(vector_joint) == 4U && __builtin_offsetof(vector_joint, values) == 16U);
static_assert(sizeof(vector_ribbon_path) == 12U && sizeof(vector_ribbon_end) == 24U && alignof(vector_ribbon_end) == 4U);
static_assert(sizeof(vector_ribbon) == 68U && alignof(vector_ribbon) == 4U && __builtin_offsetof(vector_ribbon, stroke) == 52U);
