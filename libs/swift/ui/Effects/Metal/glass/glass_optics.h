#pragma once

#include <metal_stdlib>

#include "graphics/effects/effects.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Glass_site {
    float4 frame;
    half4 base;
    half4 tint;
    half4 rim;
    float2 position;
    float pixel_width;
    Optical_material material;
    bool dispersed;

    auto local() const -> float2 { return position - frame.xy; }

    auto half_size() const -> float2 { return frame.zw; }

    auto edged(const half4 glass, const float edge) const -> half4 { return blend_normal_premul(blend_normal_premul(glass, tint), rim * half(edge)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Sample, typename Scatter>
[[gnu::always_inline]] static inline auto clear_glass(const Glass_site site, const shader_clear_glass_uniforms uniforms, const Sample sample, const Scatter scatter) -> half4 {
    const float2 half_size = site.half_size();
    const float distance = sdf_shape_distance(site.local(), half_size, uniforms.corner_radii, (uniforms.flags & shader_clear_glass_flags_continuous) != 0U);
    const float feather = metal::max(uniforms.feather, site.pixel_width);
    const float coverage = sdf_aa_fill(distance, feather);
    const auto glazed = [&]() -> half4 {
        const float rim = metal::smoothstep(-metal::max(0.5F * metal::min(half_size.x, half_size.y), feather), 0.0F, distance);
        const float3 normal = safe_normalize(float3(-site.local() / metal::max(half_size, 1.0F), 1.0F));
        const float dispersion = site.dispersed ? uniforms.dispersion * rim : 0.0F;
        const float depth = metal::max(half_size.x, half_size.y) * uniforms.bend * metal::mix(-0.8F, 1.0F, rim) + metal::abs(dispersion);
        const Optical_refraction optics{packed_float3(normal), depth, optical_reference_ior(site.material, uniforms.refractive_index), dispersion, site.material};
        const float2 source = optical_refraction_position(site.position, optics, optics.base_ior);
        const half4 refracted = depth != 0.0F && dispersion != 0.0F ? half4(spectral_refraction(sample, site.position, optics)) : sample(source);
        const half4 glass = site.edged(scatter(refracted, source), sdf_aa_stroke(distance, uniforms.rim_width, site.pixel_width));
        const half4 lit = optical_highlight(glass, site.rim.rgb, dielectric_fresnel(normal.z, optics.base_ior) * rim * uniforms.specular_strength);
        return optical_dither(lit, site.position);
    };
    return coverage > 0.0F ? metal::mix(site.base, glazed(), half(coverage)) : site.base;
}

template <typename Sample>
[[gnu::always_inline]] static inline auto liquid_lens(const Glass_site site, const shader_liquid_lens_uniforms uniforms, const Sample sample) -> half4 {
    const Rounded_lens lens{site.half_size(), uniforms.corner_radius, uniforms.thickness, (uniforms.flags & shader_clear_glass_flags_continuous) != 0U};
    const float distance = lens.distance(site.local());
    const float coverage = sdf_aa_fill(distance, site.pixel_width);
    const auto glazed = [&]() -> half4 {
        const Optical_surface surface = convex_lens_surface(lens, site.local(), float2(distance, site.pixel_width));
        const float index = optical_reference_ior(site.material, uniforms.refractive_index);
        const half4 refracted = planar_lens_refraction(sample, site.position, site.base, surface, {site.material, index, site.dispersed ? uniforms.dispersion : 0.0F});
        const float fresnel = dielectric_fresnel(surface.normal.z, index) * uniforms.fresnel_strength;
        const float glow = optical_diagonal_band(site.local(), lens.half_size, float3(uniforms.band_angle, uniforms.band_width, uniforms.corner_radius));
        const half4 glass = site.edged(refracted, metal::saturate(sdf_aa_stroke(distance, 1.5F * site.pixel_width, site.pixel_width) * fresnel));
        return optical_highlight(glass, site.rim.rgb, glow * fresnel * 0.5F);
    };
    return coverage > 0.0F ? metal::mix(site.base, glazed(), half(coverage)) : site.base;
}
