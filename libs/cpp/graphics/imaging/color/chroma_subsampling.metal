#include "chroma_subsampling.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_color_planes_joined(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> luma [[texture(1)]],
    metal::texture2d<float, metal::access::sample> chroma [[texture(2)]],
    constant imaging_color_planes& settings [[buffer(0)]]) {
    const imaging_color_planes planes = settings;
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position();
    const float2 samples = float2(texture_extent(chroma));
    const float2 place = float2(position) - float2(planes.site) * (float2(texture_extent(luma)) / samples - 1.0F);
    output.write(float4(planes.joined(luma.read(position).r, chroma.sample(smooth, place / float2(texture_extent(luma)) + 0.5F / samples).rg), 1.0F), position);
}

[[kernel]] void imaging_color_planes_split(metal::texture2d<float, metal::access::write> luma [[texture(0)]],
    metal::texture2d<float, metal::access::write> chroma [[texture(1)]],
    metal::texture2d<float, metal::access::read> picture [[texture(2)]],
    constant imaging_color_planes& settings [[buffer(0)]]) {
    const imaging_color_planes planes = settings;
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    constexpr uint most = 2U * imaging_color_planes_limit_ratio;
    const uint2 position = grid_position();
    const uint2 ratio = metal::clamp(texture_extent(picture) / texture_extent(chroma), 1U, uint(imaging_color_planes_limit_ratio));
    const auto stored = [&](const int2 at) { return planes.split(unpremultiply(picture.read(edge, at)).rgb); };
    luma.write(float4(stored(int2(position)).x), position);
    each(Steps<1U>(uint(metal::all(position % ratio == 0U))), [&](const uint) {
        const float2 center = float2(position) + float2(planes.site) * float2(ratio - 1U);
        const int2 first = int2(metal::floor(center)) - int2(ratio) + 1;
        const uint2 taps = 2U * ratio;
        const float3 sum = fold(Steps<most * most>(taps.x * taps.y), float3(0.0F), [&](const uint tap, const float3 held) {
            const int2 at = first + int2(uint2(tap % taps.x, tap / taps.x));
            const float2 near = metal::max(1.0F - metal::abs(float2(at) - center) / float2(ratio), 0.0F);
            return held + near.x * near.y * float3(stored(at).yz, 1.0F);
        });
        chroma.write(float4(sum.xy / sum.z, 0.0F, 1.0F), position / ratio);
    });
}
