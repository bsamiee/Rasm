#include <metal_stdlib>

#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/primitives.h"
#include "overlay_frame.h"

#pragma METAL fp math_mode(relaxed)
#pragma METAL fp contract(on)

// --- [CONSTANTS] -----------------------------------------------------------------------

constant uint focus_border_style [[function_constant(0)]];
constant bool focus_border_glow_enabled [[function_constant(1)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto focus_border_reach(const float thickness, const overlay_border_alignment alignment) -> float { return 0.5F * thickness * float(alignment); }

static inline auto focus_border_glows(const float glow_radius) -> bool { return is_function_constant_defined(focus_border_glow_enabled) ? focus_border_glow_enabled : glow_radius > 0.0F; }

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] auto window_control_focus_border_vertex(const uint vertex_id [[vertex_id]],
    const uint instance_id [[instance_id]],
    constant overlay_focus_border_uniforms& uniforms [[buffer(0)]],
    const device overlay_focus_border_instance* const instances [[buffer(1)]]) -> Overlay_vertex_out {
    const overlay_focus_border_instance inst = instances[instance_id];
    const float2 half_size = 0.5F * inst.bounds.zw;
    const float reach = focus_border_reach(inst.thickness, inst.alignment);
    const float glow_pad = metal::select(0.0F, inst.glow_radius * overlay_glow_sigma_extent, focus_border_glows(inst.glow_radius));
    const float aa_pad = 2.0F * uniforms.viewport.inv_pixel_scale + 2.0F;
    const float max_corner = metal::max(metal::max(inst.corner_radii.x, inst.corner_radii.y), metal::max(inst.corner_radii.z, inst.corner_radii.w));
    const float has_rail = metal::select(0.0F, uniforms.rail_width, (inst.flags & (overlay_border_flags_tabbed_rail | overlay_border_flags_stacked_rail)) != 0U);
    const float corner_cutout = max_corner * (1.0F - M_SQRT1_2_F) + has_rail + aa_pad;

    const float2 outer_half = half_size + reach + glow_pad + aa_pad;
    const float2 inner_half = metal::max(half_size - (inst.thickness - reach) - corner_cutout - glow_pad, float2(0.0F));
    const uint2 corner = uint2((vertex_id >> 1U) ^ (vertex_id >> 2U), vertex_id >> 2U) & 1U;
    const float2 extent = metal::select(outer_half, inner_half, bool2(vertex_id & 1U));
    const float2 pixel = inst.bounds.xy + half_size + metal::select(-extent, extent, bool2(corner));
    return overlay_vertex(pixel, instance_id, uniforms.viewport);
}

[[fragment]] auto window_control_focus_border_fragment(
    const Overlay_vertex_out in [[stage_in]], constant overlay_focus_border_uniforms& uniforms [[buffer(0)]], const device overlay_focus_border_instance* const instances [[buffer(1)]]) -> half4 {
    const overlay_focus_border_instance inst = instances[in.instance_index];
    const float2 half_size = 0.5F * inst.bounds.zw;
    const float2 local = in.pixel - (inst.bounds.xy + half_size);

    const float d_center = sdf_shape_distance(local, half_size, inst.corner_radii, true) + (0.5F * inst.thickness - focus_border_reach(inst.thickness, inst.alignment));
    const float aa = overlay_aa_width(d_center, in.inv_pixel_scale);
    const half stroke = half(sdf_aa_stroke(d_center, inst.thickness, aa));
    const half glow = focus_border_glows(inst.glow_radius) ? overlay_compact_glow(metal::abs(d_center) - 0.5F * inst.thickness, inst.glow_radius) : 0.0H;

    const uint flags = inst.flags | uniforms.flags;
    const bool reduce_transparency = (flags & overlay_border_flags_reduce_transparency) != 0U;
    const uint active_style = is_function_constant_defined(focus_border_style) ? focus_border_style : uint(uniforms.style);
    const float time = metal::select(uniforms.time * inst.animation_speed, 0.0F, (flags & overlay_border_flags_reduce_motion) != 0U);
    const float2 inv_extent = 1.0F / metal::max(inst.bounds.zw, 1.0F);

    const half3 primary = half3(inst.primary_color.rgb);
    const half3 secondary = half3(inst.secondary_color.rgb);
    const float2 spoke = safe_normalize(local);
    const auto swing = [spoke](const auto turns) { return 0.5F - 0.5F * (spoke.x * metal::fast::cospi(2.0F * turns) + spoke.y * metal::fast::sinpi(2.0F * turns)); };
    const auto pulse = [&](const float speed) { return 0.5H + 0.5H * metal::cospi(2.0H * half(metal::fract(time * speed))); };
    const auto corner_mask = [&](const float fraction) {
        const float2 distance = metal::max(half_size - metal::abs(local), 0.0F);
        const float2 radii = metal::select(inst.corner_radii.xz, inst.corner_radii.yw, local.x > 0.0F);
        const float radius = metal::select(radii.x, radii.y, local.y > 0.0F);
        const float2 reach = metal::min(half_size, metal::max(half_size * fraction, radius + 4.0F * inst.thickness));
        return half(1.0F - metal::max(metal::smoothstep(reach.x - aa, reach.x + aa, distance.x), metal::smoothstep(reach.y - aa, reach.y + aa, distance.y)));
    };
    const auto aurora = [&] { return half3(swing(-(metal::fract(time * 0.25F) + float3(0.0F, 1.0F / 3.0F, 2.0F / 3.0F)))); };
    const auto dashed = [&] {
        const float2 scaled = local * inv_extent;
        const float2 edge = local / metal::max(2.0F * metal::max(metal::abs(scaled.x), metal::abs(scaled.y)), 1e-4F);
        const float arc = metal::abs(scaled.x) > metal::abs(scaled.y) ? (local.x > 0.0F ? 2.0F * half_size.x + half_size.y + edge.y : 4.0F * half_size.x + 3.0F * half_size.y - edge.y)
                                                                      : (local.y > 0.0F ? 3.0F * half_size.x + 2.0F * half_size.y - edge.x : half_size.x + edge.x);
        const float perimeter = metal::max(4.0F * (half_size.x + half_size.y), aa);
        const float spacing = perimeter / metal::max(metal::round(perimeter / (6.0F * metal::max(inst.thickness, aa))), 1.0F);
        const float dash = metal::abs(metal::fract(arc / spacing + 0.5F) - 0.5F) * spacing;
        return half4(primary, half(sdf_aa_fill(dash - spacing * 0.3F, aa)));
    };
    const auto throbbing = [&](const half3 peak, const half level, const half rest) { return half4(metal::mix(primary, peak, level), reduce_transparency ? 1.0H : metal::mix(rest, 1.0H, level)); };
    const auto neon = [&] {
        const half crest = half(metal::smoothstep(0.6F, 0.98F, swing(metal::fract(time))));
        return throbbing(secondary, crest, 0.7H) * half4(half3(1.0H + 0.25H * crest), 1.0H);
    };
    const auto shimmer = [&] {
        const float2 twice = rotation(spoke) * spoke;
        const float2 thrice = rotation(twice) * spoke;
        const float phase = math_tau * metal::fract(time * 0.4F);
        const float ripple = wedge(bearing(phase), rotation(thrice) * twice);
        return half(0.5F - 0.5F * metal::dot(thrice.yx, bearing(phase - 0.65F * M_PI_F * ripple)));
    };
    const auto chromatic = [&] { return metal::saturate(0.5H + half(d_center / metal::max(inst.thickness, aa)) + half3(-0.35H, 0.0H, 0.35H)); };
    const half4 style = active_style == overlay_border_style_rotating_gradient ? half4(metal::mix(primary, secondary, half(swing(metal::fract(time)))), 1.0H)
                        : active_style == overlay_border_style_aurora          ? half4(metal::mix(primary, aurora(), 0.55H), 1.0H)
                        : active_style == overlay_border_style_sheen
                            ? half4(metal::mix(primary, secondary, half(specular_sweep_band(local * inv_extent + 0.5F, float2(M_SQRT1_2_F), metal::fract(time * 0.5F), uniforms.sheen_width))), 1.0H)
                        : active_style == overlay_border_style_ring
                            ? half4(metal::mix(secondary, primary, half(1.0F - metal::smoothstep(0.0F, metal::max(0.25F * inst.thickness, aa), metal::abs(d_center)))), 1.0H)
                        : active_style == overlay_border_style_glow            ? half4(metal::mix(primary, half3(inst.glow_color.rgb), 0.35H), 1.0H)
                        : active_style == overlay_border_style_dashed          ? dashed()
                        : active_style == overlay_border_style_breathing_glow  ? throbbing(metal::mix(primary, half3(inst.glow_color.rgb), 0.65H), pulse(0.5F), 0.55H)
                        : active_style == overlay_border_style_corner_brackets ? half4(primary, corner_mask(0.2F))
                        : active_style == overlay_border_style_neon_pulse      ? neon()
                        : active_style == overlay_border_style_liquid_shimmer  ? half4(metal::mix(primary, secondary, shimmer()), 1.0H)
                        : active_style == overlay_border_style_chromatic_rim   ? half4(metal::mix(primary, secondary, chromatic()), 1.0H)
                        : active_style == overlay_border_style_magnetic_snap   ? throbbing(secondary, corner_mask(0.16F) * metal::mix(0.65H, 1.0H, pulse(1.0F)), 0.65H)
                                                                               : half4(primary, 1.0H);

    const auto rail_coverage = [&] {
        const float2 along = in.pixel - inst.bounds.xy;
        const float2 edge_distance = half_size - metal::abs(local);
        const bool2 on_edge = (local.yx < 0.0F) && (edge_distance.yx <= edge_distance);
        const bool2 rails = (uint2(inst.flags) & uint2(overlay_border_flags_tabbed_rail, overlay_border_flags_stacked_rail)) != 0U;
        const float2 span_distance = metal::max(inst.rail_offset * inst.bounds.zw - along, along - (inst.rail_offset + inst.rail_span) * inst.bounds.zw);
        const float2 clipped = metal::select(float2(aa), span_distance, rails && on_edge);
        return half(sdf_aa_fill(metal::min(clipped.x, clipped.y), aa) * sdf_aa_stroke(d_center + 0.5F * uniforms.rail_width, uniforms.rail_width, aa));
    };
    const half rail_mask = inst.rail_span > 0.0F ? rail_coverage() : 0.0H;

    const half hdr = half(1.0F + uniforms.hdr_boost);
    const half fade = half(metal::saturate(inst.progress));
    const half3 stroke_rgb = metal::max(metal::mix(style.rgb, secondary, rail_mask) * hdr + dither_8bit_offset(in.pixel), half3(0.0H));

    const half base_alpha = overlay_effective_alpha(half(inst.primary_color.a), reduce_transparency);
    const half4 stroke_premul = premultiply(half4(stroke_rgb, base_alpha), metal::saturate(stroke * style.a + rail_mask) * fade);
    const half4 glow_premul = premultiply(half4(half3(inst.glow_color.rgb) * hdr, half(inst.glow_color.a)), glow * (1.0H - stroke) * style.a * fade);
    return blend_normal_premul(glow_premul, stroke_premul);
}
