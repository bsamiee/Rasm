#include <metal_stdlib>

#include "compute_shader_types.h"
#include "metal/shaders/shared/msl/blend.h"
#include "metal/shaders/shared/msl/color.h"
#include "metal/shaders/shared/msl/sdf.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr metal::sampler linear_clamp(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void clear_glass_effect(metal::texture2d<half, metal::access::write> output [[texture(0)]],
                                   metal::texture2d<half, metal::access::sample> backdrop [[texture(1)]],
                                   constant rasm_clear_glass_uniforms& uniforms [[buffer(0)]],
                                   const uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) {
        return;
    }
    const float2 position = float2(gid) + 0.5F;
    const float2 center = uniforms.bounds.xy;
    const float2 half_size = uniforms.bounds.zw;
    const float2 local = position - center;
    const float min_side = metal::min(half_size.x, half_size.y);
    const float distance = sdf_shape_distance(local, half_size, uniforms.corner_radii, (uniforms.flags & rasm_clear_glass_flag_continuous) != 0U);
    const float feather = metal::max(uniforms.feather, 1.0F);
    const half4 base = backdrop.read(gid);
    if (distance >= feather) {
        output.write(base, gid);
        return;
    }

    const float coverage = sdf_aa_fill(distance, feather);
    const float rim_width = metal::max(0.5F * min_side, feather);
    const float rim = metal::smoothstep(-rim_width, 0.0F, distance);
    const float2 source = position + local * (uniforms.bend * metal::mix(-0.8F, 1.0F, rim));

    half4 refracted = backdrop.sample(linear_clamp, source);
    if (rim > 0.0F && uniforms.dispersion != 0.0F) {
        const float2 fringe = safe_normalize(local) * (uniforms.dispersion * rim);
        const half red = backdrop.sample(linear_clamp, source + fringe).r;
        const half blue = backdrop.sample(linear_clamp, source - fringe).b;
        refracted.rb = half2(red, blue);
    }

    if (uniforms.frost > 0.0F) {
        const float2 d0 = float2(uniforms.frost, uniforms.frost);
        const float2 d1 = float2(uniforms.frost, -uniforms.frost);
        const half4 scattered =
            half(0.25F)
            * (backdrop.sample(linear_clamp, source + d0) + backdrop.sample(linear_clamp, source - d0) + backdrop.sample(linear_clamp, source + d1) + backdrop.sample(linear_clamp, source - d1));
        const half frost_mix = half(metal::saturate(0.32F * uniforms.frost));
        refracted = metal::mix(refracted, scattered, frost_mix);
    }

    const float stroke = sdf_aa_stroke(distance, uniforms.rim_width, 1.0F);
    const half4 tint_premul = premul_safe(half4(half3(uniforms.tint_color.rgb), half(uniforms.tint_color.a * coverage)));
    const half4 rim_premul = premul_safe(half4(half3(uniforms.rim_color.rgb), half(uniforms.rim_color.a * stroke)));
    half4 glass = blend_normal_premul(refracted, tint_premul);
    glass = blend_normal_premul(glass, rim_premul);
    glass.rgb += half3(uniforms.rim_color.rgb) * half(rim * uniforms.specular_strength * coverage);

    const float dither = triangular_ign_dither(float2(gid)) * (0.5F / 255.0F);
    glass.rgb = metal::max(glass.rgb + half(dither) * glass.a, half(0.0H));

    output.write(metal::mix(base, glass, half(coverage)), gid);
}
