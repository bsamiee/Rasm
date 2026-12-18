#pragma once

#include "effect.h"
#include "graphics/effects/glass.h"
#include "graphics/shading/optics.h"

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto glass_sampler(const Layer_site at) {
    const float2 inset = metal::min(0.5F * at.site.pixel, 0.5F * at.site.bounds.zw);
    const float2 first = at.site.bounds.xy + inset;
    const float2 last = at.site.bounds.xy + at.site.bounds.zw - inset;
    return [at, first, last](const float2 point) { return at.site.linear(at.clamped(metal::clamp(point, first, last))); };
}

static inline auto glass_reflected(const float4 through, const float3 normal, const float4 lobe, const float3 light, const float reflectance) -> float4 {
    const float cosine = metal::saturate(metal::dot(normal, lobe.xyz));
    const float3 environment = metal::saturate(light * metal::fast::powr(cosine, metal::max(lobe.w, 1.0F)));
    return float4(metal::mix(through.rgb, through.a * environment, lobe.w > 0.0F ? metal::saturate(reflectance) : 0.0F), through.a);
}

static inline auto glass_dome(const float2 local, const float2 half_size, const float height) -> Optical_surface {
    const float2 r = local / half_size;
    return {safe_normalize(float3(2.0F * height * r / half_size, 1.0F)), height * metal::saturate(1.0F - metal::length_squared(r))};
}
