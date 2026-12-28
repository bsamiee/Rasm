#include <metal_stdlib>

#include "density.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_density(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant imaging_density_picture& picture [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(density_applied(float4(0.0F), shading::sample_position(position), picture), position);
}

[[stitchable]] auto imaging_density_step(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    return run<density_applied>(color, {shading::sample_position(position), float2(extent)}, step);
}
