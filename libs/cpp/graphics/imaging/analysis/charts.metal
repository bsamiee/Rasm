#include "charts.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void chart_patches(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]], constant Chart_patches& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint2 grid(uint(parameters.columns), output.get_width() / uint(parameters.columns));
    const uint2 taps = uint2(metal::clamp(int2(parameters.taps_across, parameters.taps_down), int2(1), int2(chart_patch_taps)));
    const float2 center = shading::sample_position(uint2(position.x % grid.x, position.x / grid.x)) / float2(grid);
    const float2 footprint = float2(int2(parameters.taps_across, parameters.taps_down)) / float2(parameters.sides);
    const float2 extent = float2(texture_extent(source));
    const metal::float4x4 homography = transform(parameters.homography);
    const float4 sum = fold(Steps<uint(chart_patch_taps * chart_patch_taps)>(taps.x * taps.y), float4(0.0F), [&](const uint index, const float4 held) {
        const float2 share = shading::sample_position(uint2(index % taps.x, index / taps.x)) / float2(taps) - 0.5F;
        const float4 mapped = homography * float4(center + share * footprint, 0.0F, 1.0F);
        const float2 point = mapped.xy / mapped.w;
        const float4 color = metal::all(point >= 0.0F && point < extent) ? source.read(uint2(point)) : float4(0.0F);
        return color.a > 0.0F && present(color) ? held + float4(color.rgb, 1.0F) : held;
    });
    output.write(float4(sum.rgb / metal::max(sum.a, 1.0F), sum.a), position);
}
