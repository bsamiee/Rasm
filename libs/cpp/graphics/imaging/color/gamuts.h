#pragma once

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(color) Gamut_compression_parameters {
    packed_float3 threshold PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Distance of each channel below the greatest, as a share of it, from which it is compressed");
    packed_float3 scale PARAMETER(parameter_unit_one, 1e-6F, 16.0F, "Reach of the bend past that distance, which brings the farthest color of the camera to the edge");
    float power PARAMETER(parameter_unit_one, 1.0F, 16.0F, "Sharpness of the bend") USUAL(1.0F, 2.0F);
    uint32_t inverted MEANING("1 returns the color the compression took");
} Gamut_compression_parameters;

typedef struct SUBJECT(color) Imaging_gamut_fit {
    metal_working_gamut source MEANING("Primaries of the picture");
    metal_working_gamut target MEANING("Primaries it is converted to");
    float onset PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way from gray to the edge of the target that keeps its chroma. Beyond it, the edge of the source lands on that of the target")
        USUAL(0.6F, 0.95F);
    float peak MEANING("Brightest light a channel of the target holds");
    uint32_t inverted;
} Imaging_gamut_fit;

static_assert(sizeof(Gamut_compression_parameters) == 32U && alignof(Gamut_compression_parameters) == 4U);
static_assert(sizeof(Imaging_gamut_fit) == 156U && alignof(Imaging_gamut_fit) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto gamut_check_applied(const float3 color) -> float3 {
    const float least = metal::min3(color.r, color.g, color.b);
    const float peak = metal::max(metal::max3(color.r, color.g, color.b), -least);
    return least < 0.0F ? float3(peak, 0.0F, peak) : color;
}

inline auto gamut_compression_applied(const float3 color, const Gamut_compression_parameters parameters) -> float3 {
    const float achromatic = metal::max3(color.r, color.g, color.b);
    const float reach = metal::abs(achromatic);
    const auto mapped = [&] {
        const float3 threshold = float3(parameters.threshold);
        const float3 scale = float3(parameters.scale);
        const bool inverse = parameters.inverted != 0U;
        const float3 distance = metal::copysign(1.0F, achromatic) - color / reach;
        const float3 over = metal::max((distance - threshold) / scale, 0.0F);
        const bool3 active = distance > threshold && (!inverse || over < 1.0F);
        const auto bent = [&] {
            const float3 unit = metal::select(float3(0.0F), metal::min(over, 1.0F), active);
            const float3 argument = inverse ? unit : unit / metal::max(over, 1.0F);
            const float3 denominator = metal::fma(float3(inverse ? -1.0F : 1.0F), metal::powr(argument, parameters.power), float3(1.0F));
            const float3 shaped = unit * metal::powr(denominator, -1.0F / parameters.power);
            return metal::select(color, metal::fma(metal::fma(scale, shaped, threshold), float3(-reach), float3(achromatic)), active);
        };
        return metal::any(active) ? bent() : color;
    };
    return reach > 0.0F ? mapped() : float3(0.0F);
}

inline auto gamut_fit_applied(const float3 color, const Imaging_gamut_fit fit) -> float3 {
    constexpr uint halvings = 12U;
    constexpr float most_chroma = 0.6F;
    const bool inverse = fit.inverted != 0U;
    const float3 lab = rgb_to_oklab(color, inverse ? fit.target : fit.source);
    const float lightness = inverse ? lab.x : metal::clamp(lab.x, 0.0F, metal::precise::powr(fit.peak, 1.0F / 3.0F));
    const float chroma = metal::length(lab.yz);
    const float2 hue = lab.yz / metal::max(chroma, FLT_MIN);
    const auto edge = [&](const metal_working_gamut gamut) {
        const metal::float3x3 shown = gamut_conversion(rec709_gamut, gamut);
        const auto inside = [&](const float reach) {
            const float3 light = shown * oklab_to_rgb(float3(lightness, reach * hue));
            return metal::all(light >= 0.0F && light <= fit.peak);
        };
        return fold(Steps<halvings>(), 0.0F, [&](const uint step, const float held) {
            const float further = held + most_chroma * metal::ldexp(1.0F, -int(step) - 1);
            return inside(further) ? further : held;
        });
    };
    const auto fitted = [&] {
        const float inner = edge(fit.target);
        const float outer = metal::max(edge(fit.source), inner);
        const float kept = fit.onset * inner;
        const float bend = safe_div(1.0F, inner - kept) - safe_div(1.0F, outer - kept);
        const float excess = metal::max(chroma - kept, 0.0F);
        const float moved = excess / metal::max(1.0F + (inverse ? -bend : bend) * excess, FLT_EPSILON);
        return metal::min(chroma, kept) + (inverse ? moved : metal::min(moved, inner - kept));
    };
    const float reach = chroma > 0.0F ? fitted() : 0.0F;
    return oklab_to_rgb(float3(lightness, lab.yz * safe_div(reach, chroma)), inverse ? fit.source : fit.target);
}

inline auto negative_desaturation_applied(const float3 color) -> float3 {
    const float least = metal::min3(color.r, color.g, color.b);
    const auto neutralized = [&] {
        const float average = metal::max(metal::dot(color, float3(1.0F / 3.0F)), 0.0F);
        const float gain = linearstep(average, least, 0.0F);
        return metal::max(gain * color - gain * least, 0.0F);
    };
    return least < 0.0F ? neutralized() : color;
}
#endif
