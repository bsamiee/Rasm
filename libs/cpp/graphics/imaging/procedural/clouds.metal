#include <metal_stdlib>

#include "graphics/imaging/procedural/clouds.h"
#include "graphics/shading/grid.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void cloud_picture(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Cloud_picture& cloud [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(cloud_picture_applied(float4(0.0F), shading::sample_position(position), cloud), position);
}

[[stitchable]] auto cloud(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    return run<cloud_picture_applied>(color, shading::sample_position(position), step);
}
