#include "graphics/imaging/filters/structure_tensor.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/sampling.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void structure_tensor(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]]) {
    const uint2 position = grid_position();
    const auto scharr = [taps = clamped_window(source, int2(position), float4(0.0F))](const uint4 corners, const uint2 sides) {
        const float4 corner = taps[corners.x] + taps[corners.y] - taps[corners.z] - taps[corners.w];
        return (3.0F * corner + 10.0F * (taps[sides.x] - taps[sides.y])).rgb / 32.0F;
    };
    output.write(float4(structure_tensor(scharr(uint4(2U, 8U, 0U, 6U), uint2(5U, 3U)), scharr(uint4(6U, 8U, 0U, 2U), uint2(7U, 1U))), 1.0F), position);
}
