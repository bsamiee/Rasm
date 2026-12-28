#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifndef __METAL_VERSION__
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { vector_shape_limit = 1U << 17U };

// --- [TYPES] ---------------------------------------------------------------------------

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

static_assert(sizeof(vector_shape) == 76U && alignof(vector_shape) == 4U);
static_assert(__builtin_offsetof(vector_shape, bounds) == 24U && __builtin_offsetof(vector_shape, first_curve) == 44U && __builtin_offsetof(vector_shape, fill_rule) == 68U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
static inline auto winding_filled(const int winding, const vector_fill_rule rule) -> bool { return rule == vector_fill_rule_even_odd ? (winding & 1) != 0 : winding != 0; }
#endif
