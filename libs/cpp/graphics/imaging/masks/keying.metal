#include <metal_stdlib>

#include "graphics/imaging/color/measures.h"
#include "graphics/imaging/filters/blur.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#include "keying.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[host_name("imaging_peak_key")]] [[kernel]] void peak_key(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float> levels [[texture(2)]],
    metal::texture2d<float, metal::access::read> brightest [[texture(3)]],
    constant imaging_peak_key& settings [[buffer(0)]]) {
    constexpr float margin = 0.35F;
    constexpr uint reads = 16U;
    const imaging_peak_key key = settings;
    const uint2 position = grid_position();
    const float4 sample = picture.read(position);
    const auto lit = [&] {
        const float light = key.light(sample);
        return sample.a > 0.0F && present(light) ? sample.a * float2(metal::clamp(light, 0.0F, float(HALF_MAX)), 1.0F) : float2(0.0F);
    };
    const auto keyed = [&] {
        const graphics::imaging::Overlapping_levels seen{levels, float2(texture_extent(output)), imaging_blur_edge_clamp};
        const float2 point = graphics::shading::sample_position(position);
        const float unit = key.size / (4.0F * M_SQRT2_F);
        const auto around = [&](const float share) {
            const float deviation = share * unit;
            const float variance = deviation * deviation;
            const float4 held = graphics::imaging::softened(seen, point, float3(variance, variance, 0.0F), reads, imaging_blur_edge_clamp);
            return present(light_stops(held.r / held.g), held.g > 0.0F);
        };
        const float center = around(0.3F);
        const float4 surroundings(around(1.0F), around(2.0F), around(4.0F), around(8.0F));
        const float below = light_stops(brightest.read(uint2(0U)).r) - center;
        const float near = key.within > 0.0F ? 1.0F - smootherstep(margin * key.within, key.within, below) : float(below <= 0.0F);
        const float4 raised = float4(center, surroundings.xyz) - surroundings;
        const float rise = metal::max(metal::max3(raised.x, raised.y, raised.z), raised.w);
        return present(raised) ? near * smootherstep(key.stops - margin, key.stops + margin, rise) : 0.0F;
    };
    output.write(metal::is_null_texture(levels) ? float4(lit(), 0.0F, 1.0F) : float4(float3(sample.g > 0.0F ? keyed() : 0.0F), 1.0F), position);
}
