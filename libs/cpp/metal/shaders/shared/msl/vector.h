#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "compute_shader_types.h"
#include "metal/shaders/shared/msl/math.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Vector_vertex_out {
    float4 position [[position]];
    float2 sample_point;
    uint primitive_index [[flat]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto vector_pad(const rasm_vector_primitive primitive) -> float { return 0.5F * metal::max(primitive.stroke_width, 0.0F) + 2.0F; }

[[gnu::always_inline]] inline auto vector_field(const rasm_vector_primitive primitive, const device float2* const points, const float2 pixel) -> float2 {
    const uint first = primitive.point_offset;
    const uint count = primitive.point_count;
    const auto traced = [points, pixel, first, count](const auto& self, const float2 field, const metal::float3x2 curve, const uint at) __attribute__((always_inline)) -> float2 {
        const float2 next = float2(field.x + float(sq_bezier_winding(curve, pixel)), metal::min(field.y, sq_bezier_distance_sq(curve, pixel)));
        return at + 4U < count ? self(self, next, metal::float3x2(curve[2], points[first + at + 3U], points[first + at + 4U]), at + 2U) : next;
    };
    const float2 empty = float2(0.0F, FLT_MAX);
    const float2 field = count > 2U ? traced(traced, empty, metal::float3x2(points[first], points[first + 1U], points[first + 2U]), 0U) : empty;
    return float2(field.x, metal::sqrt(field.y));
}

#endif
