#include <metal_stdlib>

#include "metal/shaders/shared/msl/color.h"
#include "metal/shaders/shared/msl/math.h"
#include "metal/shaders/shared/msl/optics.h"
#include "metal/shaders/shared/msl/overlay.h"
#include "metal/shaders/shared/msl/sdf.h"
#include "overlay_shader_types.h"

#pragma METAL fp math_mode(fast)
#pragma METAL fp contract(on)

// --- [CONSTANTS] -----------------------------------------------------------------------

constant uint focus_border_style [[function_constant(0)]];
constant bool focus_border_glow_enabled [[function_constant(1)]];

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] auto focus_border_vertex(const uint vertex_id [[vertex_id]],
                                    const uint instance_id [[instance_id]],
                                    constant rasm_focus_border_uniforms& uniforms [[buffer(0)]],
                                    const device rasm_focus_border_instance* const instances [[buffer(1)]]) -> Overlay_instance_vertex_out {
    const rasm_focus_border_instance inst = instances[instance_id];
    const float2 center = inst.bounds.xy + 0.5F * inst.bounds.zw;
    const float2 half_size = 0.5F * inst.bounds.zw;
    const bool glow_enabled = is_function_constant_defined(focus_border_glow_enabled) ? focus_border_glow_enabled : (inst.glow_radius > 0.0F);

    const float outer_expand =
        metal::select(metal::select(0.0F, 0.5F * inst.thickness, inst.alignment == rasm_border_alignment_center), inst.thickness, inst.alignment == rasm_border_alignment_outside);
    const float inner_inset =
        metal::select(metal::select(inst.thickness, 0.5F * inst.thickness, inst.alignment == rasm_border_alignment_center), 0.0F, inst.alignment == rasm_border_alignment_outside);
    const float glow_pad = metal::select(0.0F, inst.glow_radius * overlay_glow_sigma_extent, glow_enabled);
    const float aa_pad = 2.0F * uniforms.viewport.inv_pixel_scale + 2.0F;
    const float max_corner = metal::max(metal::max(inst.corner_radii.x, inst.corner_radii.y), metal::max(inst.corner_radii.z, inst.corner_radii.w));
    const float has_rail = metal::select(0.0F, uniforms.rail_width, (inst.flags & (rasm_border_flags_tabbed_rail | rasm_border_flags_stacked_rail)) != 0U);
    const float corner_cutout = max_corner * (1.0F - M_SQRT1_2_F) + has_rail + aa_pad;

    const float2 outer_half = half_size + outer_expand + glow_pad + aa_pad;
    const float2 inner_half = metal::max(half_size - inner_inset - corner_cutout - glow_pad, float2(0.0F));
    const float2 pixel = overlay_hollow_frame_point(vertex_id, center, outer_half, inner_half);
    return Overlay_instance_vertex_out{
        overlay_to_ndc(pixel, uniforms.viewport.inv_size),
        pixel,
        instance_id,
        uniforms.viewport.inv_pixel_scale,
    };
}

[[fragment]] auto focus_border_fragment(const Overlay_instance_vertex_out in [[stage_in]],
                                        constant rasm_focus_border_uniforms& uniforms [[buffer(0)]],
                                        const device rasm_focus_border_instance* const instances [[buffer(1)]]) -> half4 {
    const rasm_focus_border_instance inst = instances[in.instance_index];
    const float2 center = inst.bounds.xy + 0.5F * inst.bounds.zw;
    const float2 half_size = 0.5F * inst.bounds.zw;
    const float2 local = in.pixel - center;

    const float raw_d = sdf_continuous_squircle(local, half_size, sdf_corner_radius(local, inst.corner_radii));
    const float d_center = metal::select(
        metal::select(raw_d + 0.5F * inst.thickness, raw_d, inst.alignment == rasm_border_alignment_center), raw_d - 0.5F * inst.thickness, inst.alignment == rasm_border_alignment_outside);
    const float aa = overlay_aa_width(d_center, in.inv_pixel_scale);
    const half stroke = half(sdf_aa_stroke(d_center, inst.thickness, aa));

    const bool glow_enabled = is_function_constant_defined(focus_border_glow_enabled) ? focus_border_glow_enabled : (inst.glow_radius > 0.0F);
    const half glow = metal::select(0.0H, overlay_compact_glow(metal::abs(d_center) - 0.5F * inst.thickness, inst.glow_radius), glow_enabled);

    const bool reduce_motion = ((inst.flags | uniforms.flags) & rasm_border_flags_reduce_motion) != 0U;
    const bool reduce_transparency = ((inst.flags | uniforms.flags) & rasm_border_flags_reduce_transparency) != 0U;
    const uint active_style = is_function_constant_defined(focus_border_style) ? focus_border_style : uint(uniforms.style);
    const float effective_time = metal::select(uniforms.time * inst.animation_speed, 0.0F, reduce_motion);

    const half3 primary = half3(inst.primary_color.rgb);
    const half3 secondary = half3(inst.secondary_color.rgb);
    const half angle_turn = half(metal::atan2(local.y, local.x) / math_tau + 0.5F);
    const half rot_mix = 0.5H + 0.5H * metal::cospi(2.0H * (angle_turn - half(effective_time)));
    const half3 rotating_rgb = metal::mix(primary, secondary, rot_mix);
    const half3 aurora_rgb = metal::mix(primary, foil_interference(angle_turn, half(effective_time * 0.25F)), 0.55H);

    const float2 uv = safe_div(local, metal::max(half_size * 2.0F, float2(1.0F))) + 0.5F;
    const half sheen_band = half(specular_sweep_band(uv, float2(M_SQRT1_2_F, M_SQRT1_2_F), metal::fract(effective_time * 0.5F), uniforms.sheen_width));
    const half3 sheen_rgb = metal::mix(primary, secondary, sheen_band);

    const half ring_wave = half(1.0F - metal::smoothstep(0.0F, metal::max(0.25F * inst.thickness, aa), metal::abs(d_center)));
    const half3 ring_rgb = metal::mix(secondary, primary, ring_wave);
    const half3 glow_rgb = metal::mix(primary, half3(inst.glow_color.rgb), 0.35H);

    const half3 style_rgb = metal::select(
        metal::select(metal::select(metal::select(metal::select(primary, rotating_rgb, active_style == rasm_border_style_rotating_gradient), aurora_rgb, active_style == rasm_border_style_aurora),
                                    sheen_rgb,
                                    active_style == rasm_border_style_sheen),
                      ring_rgb,
                      active_style == rasm_border_style_ring),
        glow_rgb,
        active_style == rasm_border_style_glow);

    const bool tabbed_rail = (inst.flags & rasm_border_flags_tabbed_rail) != 0U;
    const bool stacked_rail = (inst.flags & rasm_border_flags_stacked_rail) != 0U;
    const float u_top = safe_div(local.x + half_size.x, metal::max(inst.bounds.z, 1.0F));
    const float u_left = safe_div(local.y + half_size.y, metal::max(inst.bounds.w, 1.0F));
    const bool in_tab_span = (inst.rail_span > 0.0F) && (u_top >= inst.rail_offset) && (u_top <= (inst.rail_offset + inst.rail_span)) && (local.y < 0.0F);
    const bool in_stack_span = (inst.rail_span > 0.0F) && (u_left >= inst.rail_offset) && (u_left <= (inst.rail_offset + inst.rail_span)) && (local.x < 0.0F);
    const half rail_stroke = half(sdf_aa_stroke(d_center + 0.5F * uniforms.rail_width, uniforms.rail_width, aa));
    const half rail_mask = rail_stroke * half((tabbed_rail && in_tab_span) || (stacked_rail && in_stack_span));

    const half hdr = half(1.0F + uniforms.hdr_boost);
    const half fade = half(metal::saturate(inst.progress));
    const half dither = dither_8bit_offset(in.pixel);
    const half3 stroke_rgb = metal::max(metal::mix(style_rgb * hdr, secondary * hdr, rail_mask) + dither, half3(0.0H));

    const half base_alpha = overlay_effective_alpha(half(inst.primary_color.a), reduce_transparency);
    const half4 stroke_premul = premul_masked(half4(stroke_rgb, base_alpha), metal::saturate(stroke + rail_mask) * fade);
    const half4 glow_premul = premul_masked(half4(half3(inst.glow_color.rgb) * hdr, half(inst.glow_color.a)), glow * (1.0H - stroke) * fade);
    return blend_normal_premul(glow_premul, stroke_premul);
}
