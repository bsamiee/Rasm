#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "spaces.h"
#include "spectra.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant metal::float3x3 rgb_to_lms(
    float3(0.4122214708F, 0.2119034982F, 0.0883024619F), float3(0.5363325363F, 0.6806995451F, 0.2817188376F), float3(0.0514459929F, 0.1073969566F, 0.6299787005F));
constexpr constant metal::float3x3 lms_to_lab(
    float3(0.2104542553F, 1.9779984951F, 0.0259040371F), float3(0.7936177850F, -2.4285922050F, 0.7827717662F), float3(-0.0040720468F, 0.4505937099F, -0.8086757660F));
constexpr constant metal::float3x3 lab_to_lms(float3(1.0F), float3(0.3963377774F, -0.1055613458F, -0.0894841775F), float3(0.2158037573F, -0.0638541728F, -1.2914855480F));
constexpr constant metal::float3x3 lms_to_rgb(
    float3(4.0767416621F, -1.2684380046F, -0.0041960863F), float3(-3.3077115913F, 2.6097574011F, -0.7034186147F), float3(0.2309699292F, -0.3413193965F, 1.7076147010F));

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto rgb_to_oklab(const float3 rgb) -> float3 {
    const auto root = [](const auto light) { return metal::copysign(metal::precise::powr(metal::abs(light), 1.0F / 3.0F), light); };
    return metal::all(rgb == rgb.r) ? float3(root(rgb.r), 0.0F, 0.0F) : lms_to_lab * root(rgb_to_lms * rgb);
}

static inline auto oklab_to_rgb(const float3 lab) -> float3 {
    const float3 lms = lab_to_lms * lab;
    return metal::all(lab.yz == 0.0F) ? float3(lab.x * lab.x * lab.x) : lms_to_rgb * (lms * lms * lms);
}

static inline auto rgb_to_oklab(const float3 rgb, const metal_working_gamut gamut) -> float3 { return rgb_to_oklab(gamut_conversion(gamut, rec709_gamut) * rgb); }

static inline auto oklab_to_rgb(const float3 lab, const metal_working_gamut gamut) -> float3 { return gamut_conversion(rec709_gamut, gamut) * oklab_to_rgb(lab); }

static inline auto gamut_of(const metal_display_encoding encoding) -> metal_working_gamut {
    return wide_gamut(encoding) ? display_p3_gamut : encoding == metal_display_encoding_linear_bt2020 ? rec2020_gamut : rec709_gamut;
}

static inline auto within_gamut(const float3 rgb, const metal_working_gamut source = rec709_gamut, const metal_working_gamut target = rec709_gamut, const float peak = INFINITY) -> float3 {
    const float3 held = gamut_conversion(source, target) * rgb;
    const float3 magnitude = metal::abs(held);
    const float rounding = float(CHAR_BIT) * FLT_EPSILON * metal::max3(magnitude.r, magnitude.g, magnitude.b);
    const auto desaturated = [&] {
        const metal::float3x3 shown = gamut_conversion(rec709_gamut, target) * lms_to_rgb;
        const float3 lab = rgb_to_oklab(rgb, source);
        const float lightness = metal::clamp(lab.x, 0.0F, metal::precise::powr(peak, 1.0F / 3.0F));
        const float3 chroma = lab_to_lms * float3(0.0F, lab.yz);
        const auto color = [&](const float share) {
            const float3 lms = lightness + share * chroma;
            return shown * (lms * lms * lms);
        };
        const float kept = fold(Steps<12U>(), 0.0F, [&](const uint step, const float share) {
            const float further = share + metal::ldexp(1.0F, -int(step) - 1);
            const float3 shifted = color(further);
            return metal::all(shifted >= 0.0F && shifted <= peak) ? further : share;
        });
        return color(kept);
    };
    return metal::clamp(metal::all(held >= -rounding && held <= peak + rounding) ? held : desaturated(), 0.0F, peak);
}

static inline auto polar_lab(const float3 lab, const float reference) -> float3 {
    const float chroma = metal::fast::length(lab.yz);
    const float delta = chroma > 0.0F ? metal::precise::atan2(lab.z, lab.y) - reference : 0.0F;
    return float3(lab.x, chroma, metal::fma(-math_tau, metal::round(delta / math_tau), delta));
}

static inline auto perceptual_mix(const float4 from, const float4 to, const float amount, const bool preserve_negatives = false) -> float4 {
    const auto mixed = [&] {
        const float3 start = rgb_to_oklab(from.rgb);
        const float3 end = rgb_to_oklab(to.rgb);
        const float2 chroma(metal::length(start.yz), metal::length(end.yz));
        const float reach = metal::mix(chroma.x, chroma.y, amount);
        const float2 first = safe_div(start.yz, float2(chroma.x));
        const float2 last = safe_div(end.yz, float2(chroma.y));
        const auto hue = [&] {
            const float sweep = metal::precise::atan2(metal::fma(first.x, last.y, -first.y * last.x), metal::dot(first, last));
            return rotation(sweep * safe_div(amount * chroma.y, reach)) * first;
        };
        const float2 axis = chroma.x == 0.0F ? last : chroma.y == 0.0F ? first : hue();
        const float3 rgb = oklab_to_rgb(float3(metal::mix(start.x, end.x, amount), reach * axis));
        return float4(preserve_negatives ? rgb : metal::max(rgb, 0.0F), metal::mix(from.a, to.a, amount));
    };
    return amount == 0.0F ? from : amount == 1.0F ? to : mixed();
}
#endif
