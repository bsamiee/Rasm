#include <metal_stdlib>

#include "effects.h"
#include "glass_optics.h"
#include "graphics/shading/fields.h"

#pragma METAL fp math_mode(fast)

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void clear_glass_effect(metal::texture2d<half, metal::access::write> output [[texture(0)]],
                                   metal::texture2d<half, metal::access::sample> backdrop [[texture(1)]],
                                   constant rasm_clear_glass_uniforms& uniforms [[buffer(0)]],
                                   const uint2 gid [[thread_position_in_grid]]) {
    const float2 position = float2(gid) + 0.5F;
    const float2 half_size = 0.5F * uniforms.bounds.zw;
    const float2 local = position - uniforms.bounds.xy - half_size;
    const float distance = sdf_shape_distance(local, half_size, uniforms.corner_radii, (uniforms.flags & rasm_clear_glass_flags_continuous) != 0U);
    const float feather = metal::max(uniforms.feather, 1.0F);
    const float coverage = sdf_aa_fill(distance, feather);
    const half4 base = backdrop.read(gid);
    const auto sample = [&](const float2 at) { return backdrop.sample(glass_sampler, at); };
    const auto glazed = [&] {
        const float rim = metal::smoothstep(-metal::max(0.5F * metal::min(half_size.x, half_size.y), feather), 0.0F, distance);
        const float2 tilt = local / metal::max(half_size, 1.0F);
        const float3 normal = safe_normalize(float3(-tilt, 1.0F));
        const float dispersion = glass_dispersion(uniforms.dispersion * rim);
        const float depth = metal::max(half_size.x, half_size.y) * uniforms.bend * metal::mix(-0.8F, 1.0F, rim) + metal::abs(dispersion);
        const Optical_refraction optics{packed_float3(normal), depth, uniforms.refractive_index, dispersion, glass_optical_material()};
        const auto [source, refracted] = glass_refraction(sample, position, optics);
        const bool frosted = (!is_function_constant_defined(glass_frost_enabled) || glass_frost_enabled) && uniforms.frost > 0.0F;
        const half4 scattered = frosted ? metal::mix(refracted, glass_frost(backdrop, source, uniforms.frost), half(metal::saturate(0.32F * uniforms.frost))) : refracted;
        const half4 tint = premultiply(half4(uniforms.tint_color));
        const half4 edge = premultiply(half4(uniforms.rim_color), half(sdf_aa_stroke(distance, uniforms.rim_width, 1.0F)));
        const half4 glass = glass_composite(scattered, tint, edge);
        const half4 lit = glass_light(glass, half3(uniforms.rim_color.rgb), glass_fresnel(normal.z, uniforms.refractive_index) * rim * uniforms.specular_strength);
        return half4(metal::clamp(lit.rgb + dither_8bit_offset(position) * lit.a, 0.0H, metal::max(lit.rgb, lit.a)), lit.a);
    };
    output.write(coverage > 0.0F ? metal::mix(base, glazed(), half(coverage)) : base, gid);
}
