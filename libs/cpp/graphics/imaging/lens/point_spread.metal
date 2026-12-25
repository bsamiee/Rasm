#include <metal_stdlib>

#include "graphics/imaging/lens/point_spread.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/sampling.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Spread>
[[kernel]] void point_spread(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Spread& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Spread spread = record;
    const int2 at = int2(position) + int2(spread.block.left, spread.block.top);
    const bool inside = metal::all(at >= 0 && at < int2(spread.block.width, spread.block.height));
    output.write(inside ? spread(float2(at - spread_center(spread.block))) : float4(0.0F), position);
}

INSTANTIATE_KERNEL("eye_spread", point_spread, Eye_spread);
INSTANTIATE_KERNEL("defocus_spread", point_spread, Defocus_spread);
INSTANTIATE_KERNEL("diffraction_spread", point_spread, Diffraction_spread);

[[kernel]] void spread_resolve(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> full_input [[texture(1)]],
    metal::texture2d<float, metal::access::sample> coarse_input [[texture(2)]],
    metal::texture2d<float, metal::access::sample> coarse_convolved [[texture(3)]],
    metal::texture2d<float, metal::access::read> spread [[texture(4)]],
    metal::texture2d<float, metal::access::read> mean [[texture(5)]]) {
    const uint2 position = grid_position();
    const uint2 size = texture_extent(spread);
    const float4 total = mean.read(uint2(0U)) * (float(size.x) * float(size.y));
    const float4 impulse = metal::saturate(safe_div(spread.read(size / 2U), total));
    const uint2 target = texture_extent(output);
    const auto enlarged = [&](const metal::texture2d<float, metal::access::sample> image) {
        const uint2 extent = texture_extent(image);
        return cubic_bspline_pixel(image, (float2(position) + 0.5F) / float2(target) * float2(extent), extent != target);
    };
    const float4 blurred = enlarged(coarse_convolved);
    output.write(metal::any(impulse > 0.0F) ? metal::fma(impulse, full_input.read(position) - enlarged(coarse_input), blurred) : blurred, position);
}
