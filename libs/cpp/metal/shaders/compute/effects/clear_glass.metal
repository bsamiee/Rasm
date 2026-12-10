#include <metal_stdlib>

#include "compute_shader_types.h"
#include "metal/shaders/shared/msl/blend.h"
#include "metal/shaders/shared/msl/color.h"
#include "metal/shaders/shared/msl/math.h"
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
    const float2 position = float2(gid) + 0.5F;
    const float2 local = position - uniforms.bounds.xy;
    const float2 half_size = uniforms.bounds.zw;
    const float distance = sdf_shape_distance(local, half_size, uniforms.corner_radii, (uniforms.flags & rasm_clear_glass_flag_continuous) != 0U);
    const float feather = metal::max(uniforms.feather, 1.0F);
    const half4 base = backdrop.read(gid);
    const auto glazed = [&] {
        const float coverage = sdf_aa_fill(distance, feather);
        const float rim = metal::smoothstep(-metal::max(0.5F * metal::min(half_size.x, half_size.y), feather), 0.0F, distance);
        const float2 source = position + local * (uniforms.bend * metal::mix(-0.8F, 1.0F, rim));
        const float2 spread = float2(uniforms.frost, -uniforms.frost);
        const auto tap = [&](const float2 offset) { return backdrop.sample(linear_clamp, source + offset); };
        const half4 clear = backdrop.sample(linear_clamp, source);
        const auto fringed = [&](const float2 fringe) { return half4(tap(fringe).r, clear.g, tap(-fringe).b, clear.a); };
        const half4 refracted = rim > 0.0F && uniforms.dispersion != 0.0F ? fringed(safe_normalize(local) * (uniforms.dispersion * rim)) : clear;
        const half4 frosted =
            uniforms.frost > 0.0F ? metal::mix(refracted, 0.25H * (tap(spread.xx) + tap(spread.yy) + tap(spread.xy) + tap(spread.yx)), half(metal::saturate(0.32F * uniforms.frost))) : refracted;
        const half4 tint = premul_safe(half4(half3(uniforms.tint_color.rgb), half(uniforms.tint_color.a * coverage)));
        const half4 edge = premul_safe(half4(half3(uniforms.rim_color.rgb), half(uniforms.rim_color.a * sdf_aa_stroke(distance, uniforms.rim_width, 1.0F))));
        const half4 glass = blend_normal_premul(blend_normal_premul(frosted, tint), edge);
        const half3 lit = glass.rgb + half3(uniforms.rim_color.rgb) * half(rim * uniforms.specular_strength * coverage);
        return metal::mix(base, half4(metal::max(lit + dither_8bit_offset(float2(gid)) * glass.a, 0.0H), glass.a), half(coverage));
    };
    output.write(distance >= feather ? base : glazed(), gid);
}
