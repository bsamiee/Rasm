#pragma once

#ifdef __METAL_VERSION__

#include "exposure.h"
#include "fronts.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/primitives.h"
#include "scene.h"
#include "solids.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Pictures>
[[gnu::always_inline]] static inline auto drawn(const effect_transition_scene& scene, const effect_transition_melt& settings, const Transition_location at, const Pictures pictures) -> float4 {
    const effect_transition_light& light = scene.light;
    const float thickness = scene.stock.thickness;
    const float runs = 1.0F / metal::max(settings.run, at.step().y);
    constexpr float contrast = 6.0F;
    constexpr float2 second_run(2.0F, 0.35F);
    const float2 whole = 2.0F * at.half_size();
    const float2 point = at.point() + 0.5F * whole + at.jitter * at.step();
    const float bead = metal::max(thickness, at.step().y);
    const float total = (whole.y + bead) / (1.0F - settings.stretch) * at.progress * at.progress;
    const auto level = [&](const float frequency, const uint stream) { return perlin_noise<float4>(float2(point.x * frequency, 0.5F), branch(scene.frame.seed, stream)).xw * float2(frequency, 1.0F); };
    const float2 noise = level(runs, 0U) + second_run.y * level(second_run.x * runs, 1U);
    const float share = 1.0F / (1.0F + metal::exp(-contrast * noise.y));
    const float fallen = total * (1.0F + settings.unevenness * share);
    const float lean = total * settings.unevenness * contrast * share * (1.0F - share) * noise.x * (1.0F - settings.stretch);
    const float thinning = 1.0F + fallen * settings.stretch / whole.y;
    const float under = point.y - fallen * (1.0F - settings.stretch);
    const float below = under * metal::rsqrt(1.0F + lean * lean);
    const float formed = metal::saturate(fallen / bead);
    const auto film = [&]() -> Sheet_layer {
        const float curve = formed * metal::saturate(1.0F - below / bead);
        const float2 inward = metal::normalize(float2(-lean, 1.0F));
        const float swelling = metal::clamp(thickness * runs * lean / metal::max(fallen, bead), -1.0F, 1.0F);
        const float3 normal = metal::normalize(float3(-inward * curve - float2(swelling, 0.0F), metal::sqrt(1.0F - curve * curve) + FLT_EPSILON));
        const metal::float2x2 steps(float2(1.0F, -lean / thinning) * at.pixel.x / at.extent, float2(0.0F, at.pixel.y / (thinning * at.extent.y)));
        return sheet_layer(scene, at, float2(point.x, under / thinning) / whole - steps * at.jitter, steps, {.normal = normal, .opacity = 1.0F - left(scene.camera.dissolve, at.progress)}, pictures);
    };
    const Sheet_layer sheet = below >= 0.0F ? film() : Sheet_layer{};
    const auto behind = [&] {
        const Lamp lamp = Lamp::leaving(light, at.progress);
        const float contact = safe_div(thickness * thickness, below * below + thickness * thickness);
        const float cast = lamp.shaded(lamp.slide(thickness).y + below, lamp.travel(thickness), at.step().y);
        return bared(scene, at, pictures.second(at.uv + sheet.beyond), sheet.left * metal::max(0.5F * lamp.depth * light.ambient * contact, cast));
    };
    return sheet.open() ? sheet.over(behind()) : sheet.color;
}

#endif
