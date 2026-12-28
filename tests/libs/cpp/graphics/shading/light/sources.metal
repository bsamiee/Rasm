#include <metal_stdlib>

#include "graphics/shading/light/sources.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void excited_probe(device packed_float4* output [[buffer(0)]],
    const device metal_light* lamps [[buffer(1)]],
    constant fluorescence& body [[buffer(2)]],
    constant uint& count [[buffer(3)]],
    const uint index [[thread_position_in_grid]]) {
    constexpr float3 normal(0.0F, 0.0F, 1.0F);
    const shading::Lamps<2U, const device metal_light*> lit{lamps, count};
    output[index] = packed_float4(float4(lit.fluoresced(float3(0.0F), normal, body), lit.irradiance(float3(0.0F), normal).y));
}
