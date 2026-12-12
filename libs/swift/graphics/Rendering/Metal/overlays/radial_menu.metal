#include <metal_stdlib>

#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/primitives.h"
#include "overlay_frame.h"
#include "overlays.h"

#pragma METAL fp math_mode(fast)
#pragma METAL fp contract(on)

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto radial_menu_morph(const thread shader_radial_menu_uniforms& uniforms) -> float2 {
    const float entry_scale = metal::mix(metal::saturate(uniforms.entry_scale), 1.0F, metal::saturate(uniforms.progress));
    const float scale = metal::select(entry_scale, 1.0F, (uniforms.flags & shader_radial_menu_flags_reduce_motion) != 0U);
    return float2(scale, metal::smoothstep(uniforms.outer_radius * 0.5F, uniforms.outer_radius, uniforms.corner_radius));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] auto radial_menu_vertex(const uint vertex_id [[vertex_id]], constant shader_radial_menu_uniforms& uniforms [[buffer(0)]]) -> Overlay_vertex_out {
    const bool fill_center = (uniforms.flags & (shader_radial_menu_flags_fill_ring | shader_radial_menu_flags_center_selected)) != 0U;
    const shader_radial_menu_uniforms pass = uniforms;
    const auto [scale, circle_blend] = radial_menu_morph(pass);
    const float aa_pad = 2.0F * uniforms.viewport.inv_pixel_scale + uniforms.border_width;
    const float outer_r = uniforms.outer_radius;
    const float squircle_radial = outer_r + (outer_r - metal::min(uniforms.corner_radius, outer_r)) * (M_SQRT2_F - 1.0F);
    const float outer_extent = metal::mix(squircle_radial, outer_r, circle_blend);
    const float outer_bound = outer_extent * scale + aa_pad;
    const float inner_bound = metal::select(metal::max(uniforms.inner_radius * scale - aa_pad, 0.0F), 0.0F, fill_center || (uniforms.deadzone_radius > 0.0F));
    const uint count = metal::max(uniforms.segment_count, 3U);
    const float half_turns = 2.0F * float((vertex_id >> 1U) % count) / float(count);
    const float radius = metal::select(outer_bound / metal::cospi(1.0F / float(count)), inner_bound, bool(vertex_id & 1U));
    const float2 pixel = uniforms.center + float2(metal::sinpi(half_turns), -metal::cospi(half_turns)) * radius;
    return Overlay_vertex_out{
        overlay_to_ndc(pixel, uniforms.viewport.inv_size),
        pixel,
        0U,
        uniforms.viewport.inv_pixel_scale,
    };
}

[[fragment]] auto radial_menu_fragment(const Overlay_vertex_out in [[stage_in]], constant shader_radial_menu_uniforms& uniforms [[buffer(0)]]) -> half4 {
    const bool reduce_motion = (uniforms.flags & shader_radial_menu_flags_reduce_motion) != 0U;
    const bool reduce_transparency = (uniforms.flags & shader_radial_menu_flags_reduce_transparency) != 0U;
    const bool has_selection = (uniforms.flags & shader_radial_menu_flags_has_selection) != 0U;
    const bool fill_ring = (uniforms.flags & shader_radial_menu_flags_fill_ring) != 0U;
    const bool center_selected = (uniforms.flags & shader_radial_menu_flags_center_selected) != 0U;

    const shader_radial_menu_uniforms pass = uniforms;
    const auto [scale, circle_blend] = radial_menu_morph(pass);
    const float inv_scale = 1.0F / metal::max(scale, 1e-4F);
    const float2 offset = (in.pixel - uniforms.center) * inv_scale;
    const float radial_dist = metal::fast::length(offset);

    const float outer_r = uniforms.outer_radius;
    const float inner_r = uniforms.inner_radius;
    const auto edge = [&, blend = circle_blend](const float radius, const float corner) { return metal::mix(sdf_continuous_squircle(offset, float2(radius), corner), radial_dist - radius, blend); };
    const float d_outer = edge(outer_r, uniforms.corner_radius);
    const float d_inner = fill_ring ? -1e6F : -edge(inner_r, uniforms.corner_radius * safe_div(inner_r, outer_r));
    const float ring_sdf = metal::max(d_outer, d_inner);
    const float aa = overlay_aa_width(ring_sdf, in.inv_pixel_scale);
    const half ring_alpha = half(sdf_aa_fill(ring_sdf, aa));

    const float deadzone_d = radial_dist - uniforms.deadzone_radius;
    const half center_fill = half(sdf_aa_fill(radial_dist - uniforms.commit_radius, aa)) * half(center_selected);
    const half center_ring = half(sdf_aa_stroke(deadzone_d, uniforms.border_width, aa)) * half(uniforms.deadzone_radius > 0.0F);

    const float2 dir = safe_normalize(offset);
    const float cos_delta = metal::dot(dir, uniforms.sector_axis);
    const float sector_edge = cos_delta - uniforms.sector_cosine;
    const float sector_aa = metal::max(0.5F * metal::fwidth(cos_delta), FLT_EPSILON);
    const auto selection = [&] {
        const half angular = uniforms.sector_cosine <= -1.0F ? 1.0H : half(metal::smoothstep(-sector_aa, sector_aa, sector_edge));
        const half sector = angular * half(radial_dist >= uniforms.commit_radius);
        const bool show_rings = uniforms.ring_step_width > 0.0F && uniforms.max_visited_ring > 0U;
        const float step_w = metal::max(uniforms.ring_step_width, 1.0F);
        const float ring_local = (radial_dist - uniforms.ring_origin) / step_w;
        const float current_ring = metal::floor(metal::max(ring_local, 0.0F));
        const float boundary_dist = metal::abs(metal::fract(ring_local + 0.5F) - 0.5F) * step_w;
        const half step_tick = half(sdf_aa_stroke(boundary_dist, in.inv_pixel_scale, aa)) * half(show_rings && ring_local >= 0.5F && ring_local <= float(uniforms.max_visited_ring) + 0.5F);
        const half active_ring_boost = half(show_rings && current_ring == float(uniforms.ring_index)) * 0.25H;
        const float ripple_phase = metal::fract(ring_local - uniforms.time);
        const half ripple = reduce_motion ? 0.0H : half(1.0F - metal::smoothstep(0.0F, 0.35F, metal::abs(ripple_phase - 0.5F))) * half(uniforms.ripple_amplitude);
        const float pointer_dist = metal::fast::distance(offset, (uniforms.pointer - uniforms.center) * inv_scale);
        const half pointer_cue = half(sdf_aa_fill(pointer_dist - uniforms.border_width * 2.0F, aa));
        return half2(sector, metal::saturate((ripple + step_tick * 0.35H + active_ring_boost) * sector + pointer_cue * 0.5H));
    };
    const auto [sector_mask, glow_strength] = has_selection ? selection() : half2(0.0H);

    const half diag_t = half(metal::saturate(0.5F + (offset.x + offset.y) * safe_div(0.5F * M_SQRT1_2_F, outer_r)));
    const half4 body_color = metal::mix(half4(uniforms.secondary_color), half4(uniforms.primary_color), metal::mix(diag_t, 1.0H, sector_mask));
    const half hdr_scale = half(1.0F) + half(uniforms.hdr_boost) * sector_mask;

    const half fresnel_dir = half(0.5F + 0.5F * metal::abs(metal::dot(dir, float2(M_SQRT1_2_F, M_SQRT1_2_F))));
    const half rim_mask = half(sdf_aa_stroke(ring_sdf + 0.5F * uniforms.border_width, uniforms.border_width, aa));
    const half rim_factor = rim_mask * fresnel_dir * half(uniforms.rim_intensity);

    const half base_alpha = overlay_effective_alpha(body_color.a, reduce_transparency);
    const half dither = dither_8bit_offset(in.pixel);
    const half4 ring_body_premul = premultiply(half4(metal::max(body_color.rgb * hdr_scale + dither, half3(0.0H)), base_alpha), ring_alpha);
    const half4 glow_premul = premultiply(half4(half3(uniforms.glow_color.rgb) * hdr_scale, half(uniforms.glow_color.a)), glow_strength * ring_alpha);
    const half4 rim_premul = premultiply(half4(uniforms.border_color), rim_factor * ring_alpha);
    const half4 ring_premul = blend_normal_premul(blend_normal_premul(ring_body_premul, glow_premul), rim_premul);

    const half4 center_fill_premul = premultiply(half4(half3(uniforms.primary_color.rgb), overlay_effective_alpha(half(uniforms.primary_color.a), reduce_transparency)), center_fill);
    const half4 center_ring_premul = premultiply(half4(uniforms.border_color), center_ring);
    const half4 center_premul = blend_normal_premul(center_fill_premul, center_ring_premul);

    return blend_normal_premul(ring_premul, center_premul) * half(metal::saturate(uniforms.progress));
}
