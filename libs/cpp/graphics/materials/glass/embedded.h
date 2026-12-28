#pragma once

#ifdef __METAL_VERSION__

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/light/optics.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Embedded_body {
    float4 light = float4(0.0F);
    float depth = 0.0F;

    auto behind(const float3 color, const float share, const float at) const -> Embedded_body {
        const float seen = (1.0F - light.a) * metal::saturate(share);
        return {metal::fma(float4(seen), float4(color, 1.0F), light), metal::fma(seen, at, depth)};
    }

    auto over(const Embedded_body next, const float seen) const -> Embedded_body {
        const float left = (1.0F - light.a) * seen;
        return {metal::fma(float4(left), next.light, light), metal::fma(left, next.depth, depth)};
    }

    auto seen_in(const Surface_state held, const uint kind) const -> Surface_state;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto air_gap_reflectance(const float slope, const float index) -> float {
    const float face = dielectric_fresnel(metal::rsqrt(1.0F + slope * slope), 1.0F / metal::max(index, 1.0F));
    return 2.0F * face / (1.0F + face);
}

inline auto Embedded_body::seen_in(const Surface_state held, const uint kind) const -> Surface_state {
    const auto submerged_body = [&] {
        const material_medium host = material_medium::of(held.surface);
        const float below = depth / light.a;
        const float4 passed = host.transmitted(2.0F * below);
        const float share = light.a * passed.a;
        const auto body = overlaid(beneath(held.surface, light.rgb / light.a), passed.rgb, host.ior, held.surface.roughness, below);
        return held.replaced(body, share, kind).with<&Surface_state::height>(select(held.height, held.coat - below, share > 0.5F));
    };
    return light.a > 0.0F ? submerged_body() : held;
}

#endif
