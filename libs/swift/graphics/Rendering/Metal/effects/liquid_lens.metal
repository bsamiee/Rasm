#include <metal_stdlib>

#include "effects.h"
#include "glass_optics.h"
#include "graphics/shading/fields.h"

#pragma METAL fp math_mode(fast)

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void liquid_lens_effect(metal::texture2d<half, metal::access::write> output [[texture(0)]],
                                   metal::texture2d<half, metal::access::sample> backdrop [[texture(1)]],
                                   constant rasm_liquid_lens_uniforms& uniforms [[buffer(0)]],
                                   const uint2 gid [[thread_position_in_grid]]) {
    const float2 position = float2(gid) + 0.5F;
    const bool placed = metal::all(uniforms.extent > 0.0F);
    const float2 half_size = placed ? uniforms.extent : 0.5F * uniforms.bounds.zw;
    const float2 center = placed ? uniforms.center : uniforms.bounds.xy + half_size;
    const float2 local = position - center;
    const auto field = [&](const float2 at)
                           __attribute__((always_inline)) { return sdf_shape_distance(at, half_size, float4(uniforms.corner_radius), (uniforms.flags & rasm_clear_glass_flags_continuous) != 0U); };
    const float distance = field(local);
    const float coverage = sdf_aa_fill(distance, 1.0F);
    const half4 base = backdrop.read(gid);
    const auto sample = [&](const float2 at) { return backdrop.sample(glass_sampler, at); };
    const auto glazed = [&] {
        constexpr float2 eps = float2(0.75F, 0.0F);
        const float bezel = metal::max(metal::max(uniforms.corner_radius, 0.25F * metal::min(half_size.x, half_size.y)), eps.x);
        const float4 edge = metal::smoothstep(-bezel, 0.0F, float4(field(local + eps.xy), field(local - eps.xy), field(local + eps.yx), field(local - eps.yx)));
        const float4 height = metal::sqrt(metal::max(1.0F - edge * edge, 0.0F));
        const float3 normal = safe_normalize(float3((height.yw - height.xz) * uniforms.thickness, 2.0F * eps.x));
        const Optical_refraction optics{packed_float3(normal), uniforms.thickness * 12.0F, uniforms.refractive_index, glass_dispersion(uniforms.dispersion), glass_optical_material()};
        const half4 refracted = glass_refraction(sample, position, optics).color;
        const float fresnel = glass_fresnel(normal.z, uniforms.refractive_index) * uniforms.fresnel_strength;
        const float glow = optical_diagonal_band(local, half_size, float3(uniforms.band_angle, uniforms.band_width, uniforms.corner_radius));
        const half4 rim = premultiply(half4(uniforms.rim_color), half(metal::saturate(sdf_aa_stroke(distance, 1.5F, 1.0F) * fresnel)));
        const half4 glass = glass_composite(refracted, premultiply(half4(uniforms.tint_color)), rim);
        return glass_light(glass, half3(uniforms.rim_color.rgb), glow * fresnel * 0.5F);
    };
    output.write(coverage > 0.0F ? metal::mix(base, glazed(), half(coverage)) : base, gid);
}
