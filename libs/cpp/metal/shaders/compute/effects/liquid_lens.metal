#include <metal_stdlib>

#include "compute_shader_types.h"
#include "metal/shaders/shared/msl/blend.h"
#include "metal/shaders/shared/msl/color.h"
#include "metal/shaders/shared/msl/math.h"
#include "metal/shaders/shared/msl/optics.h"
#include "metal/shaders/shared/msl/sdf.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr metal::sampler linear_clamp(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void liquid_lens_effect(metal::texture2d<half, metal::access::write> output [[texture(0)]],
                                   metal::texture2d<half, metal::access::sample> backdrop [[texture(1)]],
                                   constant rasm_liquid_lens_uniforms& uniforms [[buffer(0)]],
                                   const uint2 gid [[thread_position_in_grid]]) {
    const float2 position = float2(gid) + 0.5F;
    const float2 local = position - uniforms.center;
    const auto field = [&](const float2 at) __attribute__((always_inline)) { return sdf_rounded_box(at, uniforms.extent, uniforms.corner_radius); };
    const float distance = field(local);
    const float coverage = sdf_aa_fill(distance, 1.0F);
    const half4 base = backdrop.read(gid);
    const auto lit = [&]() -> half4 {
        constexpr float2 eps = float2(0.75F, 0.0F);
        const float bezel = metal::max(uniforms.corner_radius, 0.25F * metal::min(uniforms.extent.x, uniforms.extent.y));
        const float4 edge = metal::smoothstep(-bezel, 0.0F, float4(field(local + eps.xy), field(local - eps.xy), field(local + eps.yx), field(local - eps.yx)));
        const float4 height = metal::sqrt(metal::max(1.0F - edge * edge, 0.0F));
        const float3 normal = safe_normalize(float3((height.yw - height.xz) * uniforms.thickness, 2.0F * eps.x));
        const float mismatch = (1.0F - uniforms.refractive_index) / (1.0F + uniforms.refractive_index);
        const float fresnel = fresnel_schlick(normal.z, mismatch * mismatch) * uniforms.fresnel_strength;

        const float2 reach = normal.xy * (uniforms.thickness * 12.0F);
        const float sin_sq = 1.0F - normal.z * normal.z;
        const auto spectrum = [&](const auto tap) {
            return [&](const auto... index) { return (... + (tap(index) * float4(optical_cie_d65_weights[index], 1.0F / float(sizeof...(index))))); }(0U, 1U, 2U, 3U, 4U);
        };
        const auto bent = [&](const uint index) {
            const float eta = 1.0F / cauchy_ior(uniforms.refractive_index, uniforms.dispersion, optical_cie_d65_lambdas[index]);
            return float4(backdrop.sample(linear_clamp, position + reach * (eta * normal.z - metal::fast::sqrt(1.0F - eta * eta * sin_sq))));
        };
        const float4 spectral = metal::any(reach != 0.0F) ? spectrum(bent) : spectrum([still = float4(backdrop.sample(linear_clamp, position))](uint) { return still; });
        const half4 refracted = half4(half3(spectral.rgb), half(metal::saturate(spectral.a)));

        const float2 sweep = float2(metal::cos(uniforms.band_angle), metal::sin(uniforms.band_angle));
        const float glow = specular_sweep_band(safe_div(local, uniforms.extent * 2.0F) + 0.5F, sweep, 0.5F, uniforms.band_width);
        const half4 rim = premul_safe(half4(half3(uniforms.rim_color.rgb), half(sdf_aa_stroke(distance, 1.5F, 1.0F) * fresnel * uniforms.rim_color.a)));
        const half4 glass = blend_normal_premul(blend_normal_premul(refracted, premul_safe(half4(uniforms.tint_color))), rim);
        return half4(metal::max(glass.rgb + half3(uniforms.rim_color.rgb) * half(glow * fresnel * 0.5F), 0.0H), glass.a);
    };
    output.write(coverage <= 0.0F ? base : metal::mix(base, lit(), half(coverage)), gid);
}
