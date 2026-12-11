#pragma once

#include <metal_stdlib>

#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/primitives.h"

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constant uint glass_material [[function_constant(0)]];
constant bool glass_refraction_enabled [[function_constant(1)]];
constant bool glass_dispersion_enabled [[function_constant(2)]];
constant bool glass_frost_enabled [[function_constant(3)]];
constant bool glass_tint_enabled [[function_constant(4)]];
constant bool glass_rim_enabled [[function_constant(5)]];
constant bool glass_specular_enabled [[function_constant(6)]];

constexpr metal::sampler glass_sampler(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);

// --- [MODELS] --------------------------------------------------------------------------

struct Refracted_glass {
    float2 source;
    half4 color;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto glass_optical_material() -> Optical_material {
    const uint requested = is_function_constant_defined(glass_material) ? glass_material : uint(Optical_material::bk7);
    return static_cast<Optical_material>(requested < sizeof(optical_sellmeier) / sizeof(optical_sellmeier[0]) ? requested : uint(Optical_material::bk7));
}

static inline auto glass_dispersion(const float dispersion) -> float { return (!is_function_constant_defined(glass_dispersion_enabled) || glass_dispersion_enabled) ? dispersion : 0.0F; }

template <typename Sampler>
static inline auto glass_refraction(const Sampler sample, const float2 position, const Optical_refraction optics) -> Refracted_glass {
    const bool enabled = !is_function_constant_defined(glass_refraction_enabled) || glass_refraction_enabled;
    const bool bent = enabled && optics.depth != 0.0F && metal::any(float3(optics.normal).xy != 0.0F);
    const float2 source = bent ? optical_refraction_position(position, optics, optics.base_ior) : position;
    return {source, bent && optics.dispersion != 0.0F ? half4(spectral_refraction(sample, position, optics)) : sample(source)};
}

static inline auto glass_composite(const half4 refracted, const half4 tint, const half4 rim) -> half4 {
    const bool tinted = is_function_constant_defined(glass_tint_enabled) ? glass_tint_enabled : tint.a > 0.0H;
    const bool edged = is_function_constant_defined(glass_rim_enabled) ? glass_rim_enabled : rim.a > 0.0H;
    const half4 glass = tinted ? blend_normal_premul(refracted, tint) : refracted;
    return edged ? blend_normal_premul(glass, rim) : glass;
}

static inline auto glass_fresnel(const float cos_theta, const float ior) -> float {
    const float index = metal::max(1.0F, ior);
    const float mismatch = (index - 1.0F) / (index + 1.0F);
    return fresnel_schlick(cos_theta, mismatch * mismatch);
}

static inline auto glass_frost(const metal::texture2d<half> backdrop, const float2 position, const float radius) -> half4 {
    constexpr metal::sampler pyramid(metal::coord::normalized, metal::filter::linear, metal::mip_filter::linear, metal::address::clamp_to_edge);
    const float lod = metal::min(metal::log2(metal::max(radius, 1.0F)), float(backdrop.get_num_mip_levels() - 1U));
    const float scale = metal::exp2(lod);
    const float2 inv_extent = scale / float2(backdrop.get_width(), backdrop.get_height());
    const auto sample = [&](const float2 at) { return backdrop.sample(pyramid, at * inv_extent, metal::level(lod)); };
    return half4(optical_frost(sample, position / scale, radius / scale));
}

static inline auto glass_light(const half4 glass, const half3 light, const float strength) -> half4 {
    const bool enabled = is_function_constant_defined(glass_specular_enabled) ? glass_specular_enabled : strength > 0.0F;
    const half3 headroom = metal::max(glass.a - glass.rgb, 0.0H);
    const half3 emission = enabled ? metal::clamp(light * half(metal::max(strength, 0.0F)) * glass.a, 0.0H, headroom) : half3(0.0H);
    return half4(metal::max(glass.rgb, 0.0H) + emission, glass.a);
}

}
