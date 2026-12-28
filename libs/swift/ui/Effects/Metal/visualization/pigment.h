#pragma once

#include <metal_stdlib>

#include "graphics/effects/visualization.h"
#include "graphics/shading/fields/noise.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool has_dry_substrate [[function_constant(0)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Dry_page {
    shader_dry_media medium;
    shader_dry_substrate substrate;
    metal::texture2d<float> height;

    auto threshold(const float2 page, const float2 tilt) const -> float {
        constexpr metal::sampler lookup(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const float2 at = page / medium.grain_size;
        const float2 grain(gradient_noise(at, medium.seed), gradient_noise(at * medium.grain_ratio, branch(medium.seed, 1U)));
        const float grit = metal::mix(grain.x, grain.y, medium.coarse_grain);
        const auto toothed = [&] {
            const float tooth = metal::saturate((height.sample(lookup, (page - substrate.origin) / substrate.size).r - substrate.lowest) / substrate.span);
            return 1.0F - tooth - medium.tooth_grain * grit;
        };
        return metal::saturate((has_dry_substrate ? toothed() : 0.5F - 0.5F * grit) - medium.tilt_response * metal::dot(tilt, grain));
    }

    auto deposit(const float2 at, const float2 tilt, const float pressure) const -> float {
        const float force = metal::powr(metal::saturate(pressure), medium.pressure_curve);
        const auto contact = [&] {
            const float edge = threshold(at + medium.page_origin, tilt);
            return smootherstep(metal::max(0.0F, edge - medium.softness), metal::min(1.0F, edge + medium.softness), force);
        };
        return force > 0.0F ? medium.opacity * contact() : 0.0F;
    }
};
