#include <metal_stdlib>

#include "compute_shader_types.h"
#include "metal/shaders/shared/msl/blend.h"
#include "metal/shaders/shared/msl/color.h"
#include "metal/shaders/shared/msl/sdf.h"

#pragma METAL fp math_mode(fast)

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void layer_effects_sdf(metal::texture2d<half, metal::access::write> output [[texture(0)]],
                                  metal::texture2d<half, metal::access::read> source [[texture(1)]],
                                  constant rasm_clear_glass_uniforms& uniforms [[buffer(0)]],
                                  const uint2 gid [[thread_position_in_grid]]) {
    const float2 position = float2(gid) + 0.5F;
    const float2 local = position - uniforms.bounds.xy;
    const float distance = sdf_shape_distance(local, uniforms.bounds.zw, uniforms.corner_radii, (uniforms.flags & rasm_clear_glass_flag_continuous) != 0U);
    const float shape_alpha = sdf_aa_fill(distance, 1.0F);
    const float shadow_alpha = shape_alpha < 1.0F ? sdf_analytic_shadow(distance, uniforms.feather) * uniforms.tint_color.a * (1.0F - shape_alpha) : 0.0F;
    const float stroke = uniforms.rim_width > 0.0F ? sdf_aa_stroke(distance, uniforms.rim_width, 1.0F) : 0.0F;

    const half4 base = source.read(gid);
    const half4 shadowed = blend_normal_premul(base, half4(half3(0.0H), half(shadow_alpha)));
    const half4 filled = blend_normal_premul(shadowed, premul_safe(half4(uniforms.tint_color), half(shape_alpha)));
    const half4 rimmed = blend_normal_premul(filled, premul_safe(half4(uniforms.rim_color), half(stroke)));
    output.write(rimmed, gid);
}
