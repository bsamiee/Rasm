#pragma once

#include "data/parameters/parameter.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/light/transport.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(quality) effect_froxels {
    float reach PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance from the eye to the far face of the last slice");
    float growth PARAMETER(parameter_unit_one, 0.125F, 8.0F, "Exponent of distance over the slices. 1 keeps them even, 2 lengthens each by the same amount") USUAL(1.0F, 3.0F);
#ifdef __METAL_VERSION__
    auto edge(const float share) const -> float { return reach * graphics::shading::step_edge(share, growth); }

    auto share(const float distance) const -> float { return graphics::shading::step_edge(metal::saturate(distance / reach), 1.0F / growth); }
#endif
} effect_froxels;

static_assert(sizeof(effect_froxels) == 8U && alignof(effect_froxels) == 4U);

#ifdef __METAL_VERSION__

struct Froxels {
    metal::texture3d<float> light;
    metal::texture3d<float> transmission;
    effect_froxels record;

    auto operator()(const float2 screen, const float distance) const -> graphics::shading::Transported<> {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const float slices(light.get_depth());
        const float passed = slices * record.share(distance);
        const float3 at(screen, (passed - 0.5F) / slices);
        const float4 lit = light.sample(linear, at, metal::level(0.0F));
        const float4 left = transmission.sample(linear, at, metal::level(0.0F));
        const float entered = metal::saturate(passed);
        return {entered * lit.rgb, metal::mix(float3(1.0F), left.rgb, entered), entered * float2(lit.a, left.a)};
    }

    auto fitted(const graphics::shading::Transported<> whole, const float2 screen, const float distance, const float end) const -> graphics::shading::Transported<> {
        const graphics::shading::Transported<> near = (*this)(screen, distance);
        const graphics::shading::Transported<> all = (*this)(screen, end);
        const auto depth = [](const float3 left) { return -metal::log(metal::max(left, FLT_MIN)); };
        const float3 lit = metal::saturate(safe_div(near.radiance, all.radiance, float3(1.0F)));
        const float3 buried = metal::saturate(safe_div(depth(near.transmission), depth(all.transmission), float3(1.0F)));
        return {whole.radiance * lit, metal::powr(whole.transmission, buried), near.moments};
    }
};

struct Froxel_light {
    metal::texture3d<float> fluence;
    effect_froxels record;

    auto operator()(const float2 screen, const float distance) const -> float4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        return fluence.sample(linear, float3(screen, record.share(distance)), metal::level(0.0F));
    }
};

#endif
