#include <metal_stdlib>

#include "metal/shaders/shared/msl/color.h"
#include "metal/shaders/shared/msl/math.h"
#include "metal/shaders/shared/msl/overlay.h"
#include "metal/shaders/shared/msl/sdf.h"
#include "overlay_shader_types.h"

#pragma METAL fp math_mode(fast)
#pragma METAL fp contract(on)

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] auto radial_menu_vertex(const uint vertex_id [[vertex_id]], constant rasm_radial_menu_uniforms& uniforms [[buffer(0)]]) -> Overlay_quad_vertex_out {
    const bool reduce_motion = (uniforms.flags & rasm_radial_menu_flags_reduce_motion) != 0U;
    const bool fill_ring = (uniforms.flags & rasm_radial_menu_flags_fill_ring) != 0U;
    const float progress = metal::saturate(uniforms.progress);
    const float entry_scale = metal::clamp(uniforms.entry_scale, 0.0F, 1.0F);
    const float scale = metal::select(metal::mix(entry_scale, 1.0F, progress), 1.0F, reduce_motion);
    const float aa_pad = 2.0F * uniforms.viewport.inv_pixel_scale + uniforms.border_width + 2.0F;
    const float outer_r = uniforms.outer_radius;
    const float circle_blend = metal::smoothstep(outer_r * 0.5F, outer_r, uniforms.corner_radius);
    const float squircle_radial = outer_r + (outer_r - metal::min(uniforms.corner_radius, outer_r)) * (M_SQRT2_F - 1.0F);
    const float outer_extent = metal::mix(squircle_radial, outer_r, circle_blend);
    const float outer_bound = outer_extent * scale + aa_pad;
    const float inner_bound = metal::select(metal::max(uniforms.inner_radius * scale - aa_pad, 0.0F), 0.0F, fill_ring || (uniforms.deadzone_radius > 0.0F));
    const float2 pixel = overlay_annular_point(vertex_id, uniforms.center, inner_bound, outer_bound, uniforms.segment_count);
    const float2 uv = safe_div(pixel - uniforms.center, float2(outer_bound)) * 0.5F + 0.5F;
    return Overlay_quad_vertex_out{
        overlay_to_ndc(pixel, uniforms.viewport.inv_size),
        pixel,
        uv,
    };
}

[[fragment]] auto radial_menu_fragment(const Overlay_quad_vertex_out in [[stage_in]], constant rasm_radial_menu_uniforms& uniforms [[buffer(0)]]) -> half4 {
    const bool reduce_motion = (uniforms.flags & rasm_radial_menu_flags_reduce_motion) != 0U;
    const bool reduce_transparency = (uniforms.flags & rasm_radial_menu_flags_reduce_transparency) != 0U;
    const bool has_selection = (uniforms.flags & rasm_radial_menu_flags_has_selection) != 0U;
    const bool fill_ring = (uniforms.flags & rasm_radial_menu_flags_fill_ring) != 0U;
    const bool center_selected = (uniforms.flags & rasm_radial_menu_flags_center_selected) != 0U;

    const float progress = metal::saturate(uniforms.progress);
    const float entry_scale = metal::clamp(uniforms.entry_scale, 0.0F, 1.0F);
    const float scale = metal::select(metal::mix(entry_scale, 1.0F, progress), 1.0F, reduce_motion);
    const float2 offset = (in.pixel - uniforms.center) / metal::max(scale, 1e-4F);
    const float radial_dist = metal::length(offset);

    const float outer_r = uniforms.outer_radius;
    const float inner_r = uniforms.inner_radius;
    const float circle_blend = metal::smoothstep(outer_r * 0.5F, outer_r, uniforms.corner_radius);
    const float d_outer = metal::mix(sdf_continuous_squircle(offset, float2(outer_r), uniforms.corner_radius), radial_dist - outer_r, circle_blend);
    const float inner_corner = uniforms.corner_radius * safe_div(inner_r, outer_r);
    const float d_inner_raw = -metal::mix(sdf_continuous_squircle(offset, float2(inner_r), inner_corner), radial_dist - inner_r, circle_blend);
    const float d_inner = metal::select(d_inner_raw, -1e6F, fill_ring);
    const float ring_sdf = metal::max(d_outer, d_inner);
    const float aa = overlay_aa_width(ring_sdf, uniforms.viewport.inv_pixel_scale);
    const half ring_alpha = half(sdf_aa_fill(ring_sdf, aa));

    const float deadzone_d = radial_dist - uniforms.deadzone_radius;
    const half center_fill = half(sdf_aa_fill(deadzone_d, aa)) * half(center_selected);
    const half center_ring = half(sdf_aa_stroke(deadzone_d, uniforms.border_width, aa)) * half(uniforms.deadzone_radius > 0.0F);

    const float2 dir = safe_normalize(offset);
    const float cos_delta = metal::dot(dir, uniforms.sector_axis);
    const half sector_mask = half(metal::smoothstep(uniforms.sector_arc.x, uniforms.sector_arc.y, cos_delta)) * half(has_selection && radial_dist >= uniforms.deadzone_radius);

    const half diag_t = half(metal::saturate(0.5F + M_SQRT1_2_F * 0.5F * safe_div(offset.x + offset.y, outer_r)));
    const half4 gradient_color = metal::mix(half4(uniforms.secondary_color), half4(uniforms.primary_color), diag_t);
    const half4 body_color = metal::mix(gradient_color, half4(uniforms.primary_color), sector_mask);
    const half hdr_scale = half(1.0F) + half(uniforms.hdr_boost) * sector_mask;

    const half fresnel_dir = half(0.5F + 0.5F * metal::abs(metal::dot(dir, float2(M_SQRT1_2_F, M_SQRT1_2_F))));
    const half rim_mask = half(sdf_aa_stroke(ring_sdf + 0.5F * uniforms.border_width, uniforms.border_width, aa));
    const half rim_factor = rim_mask * fresnel_dir * half(uniforms.rim_intensity);

    const float effective_time = metal::select(uniforms.time, 0.0F, reduce_motion);
    const bool show_rings = uniforms.ring_step_width > 0.0F && uniforms.max_visited_ring > 0U;
    const float step_w = metal::max(uniforms.ring_step_width, 1.0F);
    const float ring_local = metal::max(radial_dist - inner_r, 0.0F) / step_w;
    const uint current_ring = uint(metal::floor(ring_local));
    const float boundary_dist = metal::abs(metal::fract(ring_local + 0.5F) - 0.5F) * step_w;
    const half step_tick = half(sdf_aa_stroke(boundary_dist, 1.0F, aa)) * half(show_rings && ring_local <= float(uniforms.max_visited_ring) + 0.5F);
    const half active_ring_boost = half(show_rings && current_ring == uniforms.ring_index && radial_dist >= inner_r) * 0.25H;
    const float ripple_phase = metal::fract(ring_local - effective_time);
    const half ripple = half(1.0F - metal::smoothstep(0.0F, 0.35F, metal::abs(ripple_phase - 0.5F))) * half(uniforms.ripple_amplitude) * half(!reduce_motion);

    const float pointer_dist = metal::length(offset - (uniforms.pointer - uniforms.center) / metal::max(scale, 1e-4F));
    const half pointer_cue = half(sdf_aa_fill(pointer_dist - uniforms.border_width * 2.0F, aa)) * half(has_selection);

    const half base_alpha = overlay_effective_alpha(body_color.a, reduce_transparency);
    const half glow_strength = metal::saturate((ripple + step_tick * 0.35H + active_ring_boost) * sector_mask + pointer_cue * 0.5H);
    const half dither = dither_8bit_offset(in.pixel);
    const half4 ring_body_premul = premul_masked(half4(metal::max(body_color.rgb * hdr_scale + dither, half3(0.0H)), base_alpha), ring_alpha);
    const half4 glow_premul = premul_masked(half4(half3(uniforms.glow_color.rgb) * hdr_scale, half(uniforms.glow_color.a)), glow_strength * ring_alpha);
    const half4 rim_premul = premul_masked(half4(uniforms.border_color), rim_factor * ring_alpha);
    const half4 ring_premul = blend_normal_premul(blend_normal_premul(ring_body_premul, glow_premul), rim_premul);

    const half4 center_fill_premul = premul_masked(half4(half3(uniforms.primary_color.rgb), overlay_effective_alpha(half(uniforms.primary_color.a), reduce_transparency)), center_fill);
    const half4 center_ring_premul = premul_masked(half4(uniforms.border_color), center_ring);
    const half4 center_premul = blend_normal_premul(center_fill_premul, center_ring_premul);

    return blend_normal_premul(ring_premul, center_premul) * half(progress);
}
