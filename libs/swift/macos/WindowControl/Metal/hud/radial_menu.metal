#include <metal_stdlib>

#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/primitives.h"
#include "overlay_frame.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto radial_menu_morph(const overlay_radial_menu_uniforms uniforms) -> float2 {
    const float entry_scale = metal::mix(metal::saturate(uniforms.entry_scale), 1.0F, metal::saturate(uniforms.progress));
    const float scale = metal::select(entry_scale, 1.0F, (uniforms.flags & overlay_radial_menu_flags_reduce_motion) != 0U);
    const float blend = uniforms.outer_radius > 0.0F ? metal::smoothstep(uniforms.outer_radius * 0.5F, uniforms.outer_radius, uniforms.corner_radius) : 1.0F;
    return float2(scale, blend);
}

static inline auto radial_menu_has_hole(const overlay_radial_menu_uniforms uniforms) -> bool { return uniforms.inner_radius > 0.0F && (uniforms.flags & overlay_radial_menu_flags_fill_ring) == 0U; }

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] auto window_control_radial_menu_vertex(const uint vertex_id [[vertex_id]], constant overlay_radial_menu_uniforms& uniforms [[buffer(0)]]) -> Overlay_vertex_out {
    const bool draws_center = (uniforms.flags & overlay_radial_menu_flags_center_selected) != 0U || uniforms.deadzone_radius > 0.0F;
    const auto [scale, circle_blend] = radial_menu_morph(uniforms);
    const float aa_pad = 2.0F * uniforms.viewport.inv_pixel_scale + uniforms.border_width;
    const float outer_r = uniforms.outer_radius;
    const float squircle_radius = M_SQRT2_F * (outer_r - overlay_corner_inset(uniforms.corner_radius, outer_r));
    const float outer_extent = circle_blend < 1.0F ? metal::max(outer_r, squircle_radius) : outer_r;
    const float center_extent = draws_center ? metal::max(uniforms.commit_radius, uniforms.deadzone_radius + 0.5F * uniforms.border_width) : 0.0F;
    const float outer_bound = metal::max(outer_extent, center_extent) * scale + aa_pad;
    const float inner_bound = radial_menu_has_hole(uniforms) && !draws_center ? metal::max(uniforms.inner_radius * scale - aa_pad, 0.0F) : 0.0F;
    const uint count = metal::max(uniforms.segment_count, 3U);
    const float half_turns = 2.0F * float((vertex_id >> 1U) % count) / float(count);
    const float radius = metal::select(outer_bound / metal::cospi(1.0F / float(count)), inner_bound, bool(vertex_id & 1U));
    const float2 point = uniforms.center + float2(metal::sinpi(half_turns), -metal::cospi(half_turns)) * radius;
    return overlay_vertex(point, 0U, uniforms.viewport);
}

[[fragment]] auto window_control_radial_menu_fragment(const Overlay_vertex_out in [[stage_in]], constant overlay_radial_menu_uniforms& uniforms [[buffer(0)]]) -> half4 {
    const bool reduce_motion = (uniforms.flags & overlay_radial_menu_flags_reduce_motion) != 0U;
    const bool reduce_transparency = (uniforms.flags & overlay_radial_menu_flags_reduce_transparency) != 0U;
    const bool has_selection = (uniforms.flags & overlay_radial_menu_flags_has_selection) != 0U;
    const bool center_selected = (uniforms.flags & overlay_radial_menu_flags_center_selected) != 0U;

    const auto [scale, circle_blend] = radial_menu_morph(uniforms);
    const float inv_scale = safe_div(1.0F, scale);
    const float pixel_width = in.points_per_pixel * inv_scale;
    const float2 offset = (in.point - uniforms.center) * inv_scale;
    const float radial_dist = metal::fast::length(offset);

    const float outer_r = uniforms.outer_radius;
    const float inner_r = uniforms.inner_radius;
    const auto edge = [&, blend = circle_blend](const float radius, const float corner) __attribute__((always_inline)) {
        return blend < 1.0F ? metal::mix(sdf_continuous_squircle(offset, float2(radius), corner), radial_dist - radius, blend) : radial_dist - radius;
    };
    const float d_outer = edge(outer_r, uniforms.corner_radius);
    const float ring_sdf = radial_menu_has_hole(uniforms) ? metal::max(d_outer, -edge(inner_r, uniforms.corner_radius * safe_div(inner_r, outer_r))) : d_outer;
    const float aa = overlay_aa_width(ring_sdf, pixel_width);
    const float radial_aa = overlay_aa_width(radial_dist, pixel_width);
    const half ring_alpha = half(sdf_aa_fill(ring_sdf, aa));

    const half center_fill = center_selected ? half(sdf_aa_fill(radial_dist - uniforms.commit_radius, radial_aa)) : 0.0H;
    const half center_ring = uniforms.deadzone_radius > 0.0F ? half(sdf_aa_stroke(radial_dist - uniforms.deadzone_radius, uniforms.border_width, radial_aa)) : 0.0H;

    const auto selection = [&] {
        const float cosine = uniforms.sector_cosine;
        const auto sector_coverage = [&] {
            const float2 sector_point(metal::dot(offset, uniforms.sector_axis), metal::abs(wedge(uniforms.sector_axis, offset)));
            const float sine = metal::sqrt(metal::max(1.0F - cosine * cosine, 0.0F));
            const float lateral = metal::dot(sector_point, float2(-sine, cosine));
            const float distance = metal::dot(sector_point, float2(cosine, sine)) >= 0.0F ? lateral : metal::copysign(radial_dist, lateral);
            return half(field_coverage(distance, overlay_aa_width(distance, pixel_width)));
        };
        const half angular = cosine > -1.0F ? sector_coverage() : 1.0H;
        const half sector = angular * half(sdf_aa_fill(uniforms.commit_radius - radial_dist, radial_aa));
        const float step_w = uniforms.ring_step_width;
        const bool show_rings = step_w > 0.0F && uniforms.max_visited_ring > 0U;
        const float ring_local = safe_div(radial_dist - uniforms.ring_origin, step_w);
        const float current_ring = metal::floor(ring_local);
        const float boundary_dist = metal::abs(metal::fract(ring_local + 0.5F) - 0.5F) * step_w;
        const half step_tick =
            half(sdf_aa_stroke(boundary_dist, metal::min(pixel_width, step_w), radial_aa)) * half(show_rings && ring_local >= 0.5F && ring_local <= float(uniforms.max_visited_ring) + 0.5F);
        const half active_ring_boost = half(show_rings && current_ring == float(uniforms.ring_index)) * 0.25H;
        const float ripple_phase = metal::fract(ring_local - uniforms.time);
        const float ripple_width = 0.35F;
        const float ripple_wave = 1.0F - metal::smoothstep(0.0F, ripple_width, metal::abs(ripple_phase - 0.5F));
        const float ripple_filtered = metal::mix(ripple_wave, ripple_width, metal::saturate(safe_div(radial_aa, step_w)));
        const half ripple = reduce_motion || step_w <= 0.0F ? 0.0H : half(ripple_filtered * uniforms.ripple_amplitude);
        const auto pointer_coverage = [&] {
            const float distance = metal::fast::distance(offset, (uniforms.pointer - uniforms.center) * inv_scale);
            return half(sdf_aa_fill(distance - uniforms.border_width * 2.0F, overlay_aa_width(distance, pixel_width)));
        };
        const half pointer_cue = uniforms.border_width > 0.0F ? pointer_coverage() : 0.0H;
        return half2(sector, metal::saturate((ripple + step_tick * 0.35H + active_ring_boost) * sector + pointer_cue * 0.5H));
    };
    const auto [sector_mask, glow_strength] = has_selection ? selection() : half2(0.0H);

    const half diag_t = half(metal::saturate(0.5F + safe_div(0.5F * metal::dot(offset, overlay_light_direction(uniforms.lighting)), outer_r)));
    const half4 body_color = metal::mix(half4(uniforms.secondary_color), half4(uniforms.primary_color), metal::mix(diag_t, 1.0H, sector_mask));
    const half hdr_scale = half(1.0F) + half(uniforms.hdr_boost) * sector_mask;

    const half fresnel_dir = half(overlay_rim_light(uniforms.lighting, ring_sdf));
    const half rim_mask = half(sdf_aa_stroke(ring_sdf + 0.5F * uniforms.border_width, uniforms.border_width, aa));
    const half rim_factor = rim_mask * fresnel_dir * half(uniforms.rim_intensity);

    const half base_alpha = overlay_effective_alpha(body_color.a, reduce_transparency);
    const half dither = dither_8bit_offset(in.position.xy);
    const half4 ring_body_premul = premultiply(half4(metal::max(body_color.rgb * hdr_scale + dither, half3(0.0H)), base_alpha));
    const half4 glow_premul = premultiply(half4(half3(uniforms.glow_color.rgb) * hdr_scale, half(uniforms.glow_color.a)), glow_strength);
    const half4 rim_premul = premultiply(half4(uniforms.border_color), rim_factor);
    const half4 ring_premul = ring_alpha * blend_normal_premul(blend_normal_premul(ring_body_premul, glow_premul), rim_premul);

    const half4 center_fill_premul = premultiply(half4(half3(uniforms.primary_color.rgb), overlay_effective_alpha(half(uniforms.primary_color.a), reduce_transparency)), center_fill);
    const half4 center_ring_premul = premultiply(half4(uniforms.border_color), center_ring);
    const half4 center_premul = blend_normal_premul(center_fill_premul, center_ring_premul);

    return blend_normal_premul(ring_premul, center_premul) * half(metal::saturate(uniforms.progress));
}
