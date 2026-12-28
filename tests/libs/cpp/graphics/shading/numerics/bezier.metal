#include "graphics/shading/numerics/bezier.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void bezier_probe(device packed_float2* output [[buffer(0)]], const device packed_float2* curves [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    const device packed_float2* const sample = curves + 4U * index;
    const Quadratic_curve arc{float2(sample[0]), float2(sample[1]), float2(sample[2])};
    const float2 point = float2(sample[3]);
    output[index] = packed_float2(float(arc.winding(point)), metal::length_squared(arc.closest(point).offset));
}
