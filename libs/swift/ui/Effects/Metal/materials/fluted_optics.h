#pragma once

#include "graphics/shading/optics.h"
#include "materials/surface_words.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto rib_height(const float phase, const uint profile) -> float {
    const float rib = 2.0F * metal::fract(phase) - 1.0F;
    return profile == 1U ? 1.0F - rib * rib : profile == 2U ? metal::smoothstep(0.0F, 0.19F, 1.0F - metal::abs(rib)) : 0.5F + 0.5F * metal::fast::cospi(rib);
}

template <typename Tap>
static inline auto fluted_glass(const Tap tap, const Surface_location at, const Surface_words words) -> float4 {
    const float4 lens = words[0];
    const float4 control = words[1];
    const float2 across = bearing(control.x);
    const float2 along = float2(-across.y, across.x);
    const float phase = metal::dot(at.point.xy, across) / lens.y;
    const float band = metal::max(at.footprint() / lens.y, 0.002F);
    const uint profile = uint(lens.x);
    const float slope = (rib_height(phase + band * 0.5F, profile) - rib_height(phase - band * 0.5F, profile)) / band;
    const float resolved = 1.0F - metal::smoothstep(0.26F, 0.57F, band);
    const float3 normal = safe_normalize(float3(-across * slope * resolved, 1.0F));
    const float2 p = at.point.xy;
    const float4 center = float4(tap(p));
    const auto lettered = [&]() -> float {
        const float4 first = float4(tap(p + across * at.footprint()));
        const float4 last = float4(tap(p - across * at.footprint()));
        const float edge = metal::fast::length(unpremultiply(first).rgb - unpremultiply(last).rgb) + metal::abs(first.a - last.a);
        return metal::smoothstep(0.06F, 0.44F, edge);
    };
    const float legibility = control.w > 0.0F ? 1.0F - control.w * lettered() : 1.0F;
    const float2 displaced = optical_refraction_position(p, {normal, lens.z * legibility, control.z, 0.0F, Optical_material::crown}, control.z);
    const float2 smear = along * lens.w * legibility;
    const float4 blurred = (2.0F * float4(tap(displaced)) + float4(tap(displaced + smear)) + float4(tap(displaced - smear))) * 0.25F;
    const float ridge = metal::fast::powr(metal::saturate(1.0F - metal::abs(slope) * 1.3F), 3.0F) * resolved;
    const float rim = control.y * ridge * fresnel_schlick(normal.z, 0.09F);
    const float4 result = float4(blurred.rgb + metal::max(blurred.a - blurred.rgb, 0.0F) * rim, blurred.a);
    return metal::mix(center, result, words[2].x);
}
