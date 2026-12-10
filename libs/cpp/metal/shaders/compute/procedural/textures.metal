#include "metal/shaders/compute/procedural/textures.h"
#include "metal/shaders/shared/fields.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/msl/math.h"
#include "metal/shaders/shared/noise.h"
#include "metal/shaders/shared/sampling.h"
#include "metal/shaders/shared/shader_types.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void noise_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                            metal::texture2d<float, metal::access::read> colors [[texture(1)]],
                            constant Noise_layer& parameters [[buffer(0)]],
                            const uint2 position [[thread_position_in_grid]]) {
    const uint field = seeded(parameters.seed);
    const float2 point = transform(parameters.frame) * float3(float2(position), 1.0F);
    const auto vortex = [&]() -> float4 {
        const float radius = metal::length(point);
        const float angular = period_product(metal::atan2(point.y, point.x), float(parameters.arms) / math_tau);
        const float twist = period_product(parameters.twist, 1.0F - radius / parameters.radius);
        const float turn = 2.0F * (angular + twist + parameters.turns);
        return float4(metal::min(radius, parameters.radius) * float3(metal::cospi(turn), metal::sinpi(turn), parameters.tunnel), 0.0F);
    };
    const auto warped = [&](const float4 at) -> float4 {
        const float2 drawn = [&](const auto... lane) { return float2(noise_sample(parameters.warp_basis, at, branch(field, lane)).value...); }(1U, 2U);
        return at + float4(2.0F * parameters.warp * (drawn - 0.5F), 0.0F, 0.0F);
    };
    const auto rim = [&]() -> float {
        const float edge = metal::max(1.0F - metal::length(point * float2(parameters.envelope_reciprocal)), 0.0F);
        return 1.0F - edge * edge;
    };
    const float4 shaped = parameters.has_vortex_shape != 0U ? vortex() : float4(point, 0.0F, 0.0F);
    const float level = noise_sample(parameters.noise, parameters.warp == 0.0F ? shaped : warped(shaped), branch(field, 0U)).value;
    const float4 color = ramp_sample(colors, 0U, parameters.colors, 0.0F, level - (metal::any(float2(parameters.envelope_reciprocal) != 0.0F) ? rim() : 0.0F));
    const uint glow = colors.get_width() - parameters.colors;
    const float3 light = glow > 0U ? ramp_sample(colors, parameters.colors, glow, 0.0F, color.a).rgb : color.rgb;
    const float opacity = parameters.has_extinction != 0U ? optical_coverage(parameters.extinction * color.a) : color.a;
    output.write(float4(light * opacity, opacity), position);
}
