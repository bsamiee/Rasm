#include <metal_stdlib>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void excited_probe(device packed_float4* output [[buffer(0)]],
    const device metal_light* lamps [[buffer(1)]],
    constant fluorescence& body [[buffer(2)]],
    constant uint& count [[buffer(3)]],
    const uint index [[thread_position_in_grid]]) {
    constexpr float3 normal(0.0F, 0.0F, 1.0F);
    const shading::Lamps<2U, const device metal_light*> lit{lamps, count};
    output[index] = packed_float4(float4(lit.received(float3(0.0F), shading::Mirror_lobe::lambertian(normal), shading::Cosine_response{}, body).glow, luminance(lit.irradiance(float3(0.0F), normal))));
}

[[kernel]] void masked_probe(device packed_float2* output [[buffer(0)]],
    constant metal_light& lamp [[buffer(1)]],
    device light_mask* masks [[buffer(2)]],
    constant uint& draws [[buffer(3)]],
    metal::texture2d<float> picture [[texture(0)]],
    const uint index [[thread_position_in_grid]]) {
    constexpr float3 normal(0.0F, 0.0F, 1.0F);
    device light_mask* const before = masks + index * lamp.mask_count;
    each(Steps<light_most_masks>(lamp.mask_count), [&](const uint mask) { before[mask].picture = picture; });
    const shading::Light lit{with<&metal_light::masks>(metal_light(lamp), static_cast<const device light_mask*>(before))};
    const shading::Light open{with<&metal_light::mask_count>(lit.held, 0U)};
    const auto gathered = [&](const shading::Light light) {
        return fold(Steps<1024U>(draws), 0.0F, [&](const uint draw, const float sum) {
            const shading::Light_sample seen = light.sample(float3(0.0F), fibonacci_point(draw, draws).square);
            return sum + seen.radiance.x * seen.direction.z / seen.density;
        });
    };
    output[index] = {lit.irradiance(float3(0.0F), normal).x / open.irradiance(float3(0.0F), normal).x, gathered(lit) / gathered(open)};
}
