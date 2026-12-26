#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/transitions/planes.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Pictures>
[[gnu::always_inline]] inline auto shader_melt_transition::operator()(const Transition_location at, const Pictures pictures) const -> float4 {
    constexpr float contrast = 6.0F;
    constexpr float2 second_run(2.0F, 0.35F);
    const float2 whole = 2.0F * at.half_size();
    const float2 point = at.point() + 0.5F * whole + at.jitter * at.step();
    const float bead = metal::max(thickness, at.step().y);
    const float total = (whole.y + bead) / (1.0F - stretch) * at.progress * at.progress;
    const auto level = [&](const float frequency, const uint stream) { return gradient_noise_slope(float2(point.x * frequency, 0.5F), branch(frame.seed, stream)).xw * float2(frequency, 1.0F); };
    const float2 noise = level(runs, 0U) + second_run.y * level(second_run.x * runs, 1U);
    const float share = 1.0F / (1.0F + metal::exp(-contrast * noise.y));
    const float fallen = total * (1.0F + unevenness * share);
    const float lean = total * unevenness * contrast * share * (1.0F - share) * noise.x * (1.0F - stretch);
    const float thinning = 1.0F + fallen * stretch / whole.y;
    const float under = point.y - fallen * (1.0F - stretch);
    const float below = under * metal::rsqrt(1.0F + lean * lean);
    const float formed = metal::saturate(fallen / bead);
    const auto film = [&] {
        const float curve = formed * metal::saturate(1.0F - below / bead);
        const float2 inward = metal::normalize(float2(-lean, 1.0F));
        const float swelling = metal::clamp(thickness * runs * lean / metal::max(fallen, bead), -1.0F, 1.0F);
        const float3 normal = metal::normalize(float3(-inward * curve - float2(swelling, 0.0F), metal::sqrt(1.0F - curve * curve) + FLT_EPSILON));
        const metal::float2x2 steps(float2(1.0F, -lean / thinning) * at.pixel.x / at.extent, float2(0.0F, at.pixel.y / (thinning * at.extent.y)));
        return lit(light, pictures.first(float2(point.x, under / thinning) / whole - steps * at.jitter, steps), normal, float3(0.0F, 0.0F, 1.0F), 1.0F, 1.0F);
    };
    const auto bared = [&] {
        const Lamp lamp = Lamp::leaving(light, at.progress);
        const float contact = safe_div(thickness * thickness, below * below + thickness * thickness);
        const float cast = lamp.shaded(lamp.slide(thickness).y + below, lamp.travel(thickness), at.step().y);
        return dimmed(pictures.second(at.uv), metal::max(0.5F * lamp.depth * light.ambient * contact, cast));
    };
    return below >= 0.0F ? film() : bared();
}

#endif
