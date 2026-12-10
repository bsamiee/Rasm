#include <metal_stdlib>

#include "compute_shader_types.h"
#include "metal/shaders/shared/msl/blend.h"
#include "metal/shaders/shared/msl/color.h"
#include "metal/shaders/shared/msl/optics.h"
#include "metal/shaders/shared/msl/sdf.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr metal::sampler linear_clamp(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto lens_profile(const float2 local, const float2 half_size, const float corner_radius) -> float {
    const float distance = sdf_rounded_box(local, half_size, corner_radius);
    const float bezel = metal::max(corner_radius, 0.25F * metal::min(half_size.x, half_size.y));
    const float u = metal::smoothstep(-bezel, 0.0F, distance);
    return metal::sqrt(metal::max(1.0F - u * u, 0.0F));
}

inline auto lens_normal(const float2 local, const float2 half_size, const float corner_radius, const float thickness) -> float3 {
    constexpr float eps = 0.75F;
    const float dx = lens_profile(local + float2(eps, 0.0F), half_size, corner_radius) - lens_profile(local - float2(eps, 0.0F), half_size, corner_radius);
    const float dy = lens_profile(local + float2(0.0F, eps), half_size, corner_radius) - lens_profile(local - float2(0.0F, eps), half_size, corner_radius);
    return safe_normalize(float3(-dx * thickness, -dy * thickness, 2.0F * eps));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void liquid_lens_effect(metal::texture2d<half, metal::access::write> output [[texture(0)]],
                                   metal::texture2d<half, metal::access::sample> backdrop [[texture(1)]],
                                   constant rasm_liquid_lens_uniforms& uniforms [[buffer(0)]],
                                   const uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) {
        return;
    }
    const float2 position = float2(gid) + 0.5F;
    const float2 local = position - uniforms.center;
    const float distance = sdf_rounded_box(local, uniforms.extent, uniforms.corner_radius);
    const float coverage = sdf_aa_fill(distance, 1.0F);
    const half4 base = backdrop.read(gid);
    if (coverage <= 0.0F) {
        output.write(base, gid);
        return;
    }

    const float3 normal = lens_normal(local, uniforms.extent, uniforms.corner_radius, uniforms.thickness);
    const float3 incident = float3(0.0F, 0.0F, -1.0F);
    const float cos_theta = metal::saturate(metal::dot(-incident, normal));
    const float f0 = metal::pow((1.0F - uniforms.refractive_index) / (1.0F + uniforms.refractive_index), 2.0F);
    const float fresnel = fresnel_schlick(cos_theta, f0) * uniforms.fresnel_strength;

    float3 spectral = float3(0.0F);
    float sampled_alpha = 0.0F;
    const float n_dot_i = metal::dot(normal, incident);
    for (uint band = 0U; band < 5U; ++band) {
        const float ior = cauchy_ior(uniforms.refractive_index, uniforms.dispersion, optical_cie_d65_lambdas[band]);
        const float eta = 1.0F / ior;
        const float k = 1.0F - eta * eta * (1.0F - n_dot_i * n_dot_i);
        const float3 ray = k < 0.0F ? metal::reflect(incident, normal) : metal::refract(incident, normal, eta);
        const float2 offset = ray.xy * uniforms.thickness * 12.0F;
        const float4 sample = float4(backdrop.sample(linear_clamp, position + offset));
        spectral += sample.rgb * optical_cie_d65_weights[band];
        sampled_alpha += sample.a * 0.2F;
    }

    const float2 normalized_uv = safe_div(local, uniforms.extent * 2.0F) + 0.5F;
    float cosine = 0.0F;
    const float sine = metal::sincos(uniforms.band_angle, cosine);
    const float band_glow = specular_sweep_band(normalized_uv, float2(cosine, sine), 0.5F, uniforms.band_width);

    const half4 refracted = half4(half3(spectral), half(metal::saturate(sampled_alpha)));
    const half4 tint_premul = premul_safe(half4(half3(uniforms.tint_color.rgb), half(uniforms.tint_color.a)));
    const half4 tinted = blend_normal_premul(refracted, tint_premul);
    const float rim = sdf_aa_stroke(distance, 1.5F, 1.0F) * fresnel;
    const half4 rim_premul = premul_safe(half4(half3(uniforms.rim_color.rgb), half(rim * uniforms.rim_color.a)));
    half4 lit = blend_normal_premul(tinted, rim_premul);
    lit.rgb = metal::max(lit.rgb + half3(uniforms.rim_color.rgb) * half(band_glow * fresnel * 0.5F), half3(0.0H));

    output.write(metal::mix(base, lit, half(coverage)), gid);
}
