#pragma once

#ifdef __METAL_VERSION__
#include "primitives.h"

// --- [CONSTANTS] -------------------------------------------------------------------------

constexpr constant metal::float3x3 rgb_to_lms(
    float3(0.4122214708F, 0.2119034982F, 0.0883024619F), float3(0.5363325363F, 0.6806995451F, 0.2817188376F), float3(0.0514459929F, 0.1073969566F, 0.6299787005F));
constexpr constant metal::float3x3 lms_to_lab(
    float3(0.2104542553F, 1.9779984951F, 0.0259040371F), float3(0.7936177850F, -2.4285922050F, 0.7827717662F), float3(-0.0040720468F, 0.4505937099F, -0.8086757660F));
constexpr constant metal::float3x3 lab_to_lms(float3(1.0F), float3(0.3963377774F, -0.1055613458F, -0.0894841775F), float3(0.2158037573F, -0.0638541728F, -1.2914855480F));
constexpr constant metal::float3x3 lms_to_rgb(
    float3(4.0767416621F, -1.2684380046F, -0.0041960863F), float3(-3.3077115913F, 2.6097574011F, -0.7034186147F), float3(0.2309699292F, -0.3413193965F, 1.7076147010F));

// --- [OPERATIONS] ------------------------------------------------------------------------

static inline auto rgb_to_oklab(const float3 rgb) -> float3 {
    const float3 lms = rgb_to_lms * rgb;
    return lms_to_lab * (metal::sign(lms) * metal::fast::powr(metal::abs(lms), float3(1.0F / 3.0F)));
}

static inline auto oklab_to_rgb(const float3 lab) -> float3 {
    const float3 lms = lab_to_lms * lab;
    return lms_to_rgb * (lms * lms * lms);
}

static inline auto polar_lab(const float3 lab, const float reference) -> float3 {
    const float anchor = metal::precise::atan2(lab.z, lab.y);
    const float delta = anchor - reference;
    return float3(lab.x, metal::fast::length(lab.yz), delta - math_tau * metal::round(delta / math_tau));
}

static inline auto perceptual_mix(const float4 from, const float4 to, const float amount) -> float4 {
    const float3 start = rgb_to_oklab(from.rgb);
    const float3 end = rgb_to_oklab(to.rgb);
    const float2 chroma = metal::fast::sqrt(float2(metal::length_squared(start.yz), metal::length_squared(end.yz)));
    const bool hued = chroma.x > 1e-3F;
    const float reach = metal::mix(chroma.x, chroma.y, amount);
    const float sweep = hued ? metal::precise::atan2(start.y * end.z - start.z * end.y, metal::dot(start.yz, end.yz)) : 0.0F;
    const float2 heading = (hued ? start.yz : end.yz) / metal::max(hued ? chroma.x : chroma.y, 1e-6F);
    const float2 hue = rotation(sweep * (amount * chroma.y / metal::max(reach, 1e-6F))) * heading;
    return float4(metal::max(oklab_to_rgb(float3(metal::mix(start.x, end.x, amount), reach * hue)), 0.0F), metal::mix(from.a, to.a, amount));
}
#endif
