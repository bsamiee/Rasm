#include <metal_stdlib>

#include "differences.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_difference_seen(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    const constant imaging_difference& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const float2 extent = float2(texture_extent(output));
    const float2 size = float2(texture_extent(picture));
    const float2 place = transform(settings.alignment) * float3(shading::sample_position(pixel) / extent, 1.0F);
    const float2 footprint = size / extent;
    const auto read = [&] {
        const float4 color = metal::any(footprint > 1.0F) ? area_average(picture, place * size, metal::max(footprint, 1.0F)) : bilinear(picture, place * size);
        return float4(rgb_to_oklab(display_decoded(unpremultiply(color).rgb, settings.encoding)) * color.a, color.a);
    };
    output.write(metal::all(place >= 0.0F && place <= 1.0F) ? read() : float4(0.0F), pixel);
}

[[host_name("imaging_difference")]] [[kernel]] void difference(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> first [[texture(1)]],
    const metal::texture2d<float, metal::access::read> second [[texture(2)]],
    const constant imaging_difference& settings [[buffer(0)]]) {
    constexpr uint widest = 2U * imaging_difference_most_reach + 1U;
    constexpr float unseen = 0x1p-16F;
    const uint2 pixel = grid_position();
    const int reach = int(metal::min(settings.reach, uint(imaging_difference_most_reach)));
    const uint side = uint(2 * reach + 1);
    const float4 own_first = first.read(pixel);
    const float4 own_second = second.read(pixel);
    const auto matched = [&](const float4 own, const metal::texture2d<float, metal::access::read> other, const float4 start) {
        const auto nearer = [&](const uint index, const float4 held) {
            const int2 shift = int2(int(index % side), int(index / side)) - reach;
            const float4 found = clamped(other, int2(pixel) + shift) - own;
            return shift.x * shift.x + shift.y * shift.y <= reach * reach && metal::length_squared(found) < metal::length_squared(held) ? found : held;
        };
        return fold(Steps<widest * widest>(side * side), start, nearer, [&](const float4 held) { return metal::length_squared(held) > unseen; });
    };
    const float4 forward = matched(own_first, second, own_second - own_first);
    const float4 backward = -matched(own_second, first, own_first - own_second);
    const float4 worst = metal::length_squared(backward) > metal::length_squared(forward) ? backward : forward;
    output.write(float4(metal::length(worst), worst.x, 0.0F, metal::max(own_first.a, own_second.a)), pixel);
}
