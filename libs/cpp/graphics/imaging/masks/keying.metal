#include <metal_stdlib>

#include "graphics/imaging/color/luminance.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "keying.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_peak_key(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    metal::texture2d<float, metal::access::read> finest [[texture(2)]],
    metal::texture2d<float, metal::access::read> fine [[texture(3)]],
    metal::texture2d<float, metal::access::read> coarse [[texture(4)]],
    metal::texture2d<float, metal::access::read> coarsest [[texture(5)]],
    metal::texture2d<float, metal::access::read> brightest [[texture(6)]],
    constant Peak_key& key [[buffer(0)]]) {
    constexpr float margin = 0.35F;
    const uint2 position = grid_position();
    const auto stops = [&](const float4 sample) {
        const float light = Light_weights(key.light)(sample.rgb);
        return present(light_stops(light), metal::isfinite(light));
    };
    const float4 sample = frame.read(position);
    const float4 peak = brightest.read(uint2(0U));
    const float center = stops(sample);
    const float below = light_stops(peak.r) - center;
    const float near = key.within > 0.0F ? 1.0F - smootherstep(margin * key.within, key.within, below) : float(below <= 0.0F);
    const auto prominent = [&] {
        const float4 around(stops(finest.read(position)), stops(fine.read(position)), stops(coarse.read(position)), stops(coarsest.read(position)));
        const float4 raised = float4(center, around.xyz) - around;
        const float rise = metal::max(metal::max3(raised.x, raised.y, raised.z), raised.w);
        return present(around) ? near * smootherstep(key.stops - margin, key.stops + margin, rise) : 0.0F;
    };
    const bool candidate = sample.a > 0.0F && peak.a > 0.0F && near > 0.0F && present(float4(center, sample.a, peak.a, peak.r));
    output.write(float4(float3(candidate ? prominent() : 0.0F), 1.0F), position);
}
