#include <metal_stdlib>

#include "metal/shaders/shared/msl/blend.h"
#include "metal/shaders/shared/msl/color.h"
#include "metal/shaders/shared/msl/math.h"
#include "metal/shaders/shared/msl/overlay.h"
#include "metal/shaders/shared/msl/sdf.h"
#include "overlay_shader_types.h"

#pragma METAL fp math_mode(fast)
#pragma METAL fp contract(on)

// --- [CONSTANTS] -----------------------------------------------------------------------

constant uint zone_appearance_mode [[function_constant(0)]];
constant uint tiling_guide_kind [[function_constant(1)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto shade_zone_surface(const float2 local,
                               const float2 half_size,
                               const float d,
                               const float shadow_d,
                               const float border_width,
                               const float glow_radius,
                               const float sensitivity_halo,
                               const float halo_width,
                               const float progress,
                               const float4 fill_color,
                               const float4 accent_color,
                               const float4 border_color,
                               const bool is_active,
                               const bool reduce_transparency,
                               const float2 pixel,
                               const float inv_pixel_scale,
                               constant rasm_zone_pass_uniforms& uniforms) -> half4 {
    const float aa = overlay_aa_width(d, inv_pixel_scale);
    const half fill_mask = half(sdf_aa_fill(d, aa));
    const half hairline_mask = half(sdf_aa_stroke(d + 0.5F * border_width, border_width, aa));
    const half halo_mask = half(sdf_aa_stroke(d - 0.5F * sensitivity_halo, halo_width, aa)) * half(sensitivity_halo > 0.0F && is_active);
    const half glow_mask = overlay_compact_glow(d, glow_radius) * half(is_active);
    const half shadow_mask = half(sdf_analytic_shadow(shadow_d, uniforms.shadow_feather)) * half(uniforms.shadow_color.a > 0.0F);

    const half diag_t = half(metal::saturate(0.5F + 0.25F * safe_div(local.x, metal::max(half_size.x, 1.0F)) + 0.25F * safe_div(local.y, metal::max(half_size.y, 1.0F))));
    const half4 dual_fill = metal::mix(half4(fill_color), half4(accent_color), diag_t);
    const uint active_appearance = is_function_constant_defined(zone_appearance_mode) ? zone_appearance_mode : uint(uniforms.appearance);
    const bool is_glass = active_appearance == rasm_zone_appearance_glass;
    const bool is_custom = active_appearance == rasm_zone_appearance_custom;
    const half4 fill_base = metal::select(half4(fill_color), dual_fill, is_custom || is_active);
    const half glass_rim = half(metal::smoothstep(-border_width * 4.0F, 0.0F, d)) * half(0.35F + 0.65F * metal::abs(metal::dot(safe_normalize(local), float2(M_SQRT1_2_F, M_SQRT1_2_F))));

    const half fill_alpha = overlay_effective_alpha(fill_base.a, reduce_transparency);
    const half hdr = half(1.0F) + half(uniforms.hdr_boost) * half(is_active);
    const half fade = half(metal::saturate(progress));
    const half dither = dither_8bit_offset(pixel);

    const half4 fill_premul = premul_masked(
        half4(metal::max(fill_base.rgb * hdr + half3(border_color.rgb) * (glass_rim * half(uniforms.glass_rim_intensity) * half(is_glass)) + dither, half3(0.0H)), fill_alpha), fill_mask * fade);
    const half4 border_premul = premul_masked(half4(border_color), metal::saturate(hairline_mask + halo_mask * 0.5H) * fade);
    const half4 glow_premul = premul_masked(half4(half3(uniforms.glow_color.rgb) * hdr, half(uniforms.glow_color.a)), glow_mask * (1.0H - fill_mask) * fade);
    const half4 shadow_premul = premul_masked(half4(uniforms.shadow_color), shadow_mask * (1.0H - fill_mask) * fade);
    return blend_normal_premul(shadow_premul, blend_normal_premul(blend_normal_premul(glow_premul, fill_premul), border_premul));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] auto zone_quad_vertex(const uint vertex_id [[vertex_id]],
                                 const uint instance_id [[instance_id]],
                                 constant rasm_zone_pass_uniforms& uniforms [[buffer(0)]],
                                 const device rasm_zone_instance* const instances [[buffer(1)]]) -> Overlay_instance_vertex_out {
    const float2 uv = overlay_quad_uv(vertex_id);
    const rasm_zone_instance zone = instances[instance_id];
    const bool is_active = (zone.state_flags & (rasm_zone_flags_hovered | rasm_zone_flags_active | rasm_zone_flags_highlighted)) != 0U;
    const float glow_pad = metal::select(0.0F, zone.glow_radius * overlay_glow_sigma_extent, is_active);
    const float shadow_pad =
        metal::select(0.0F, uniforms.shadow_feather * overlay_glow_sigma_extent + metal::max(metal::abs(zone.shadow_offset.x), metal::abs(zone.shadow_offset.y)), uniforms.shadow_color.a > 0.0F);
    const float pad = zone.border_width + metal::max(glow_pad, shadow_pad) + zone.sensitivity_halo + 2.0F;
    const float2 pixel = (zone.bounds.xy - pad) + uv * (zone.bounds.zw + 2.0F * pad);
    return Overlay_instance_vertex_out{
        overlay_to_ndc(pixel, uniforms.viewport.inv_size),
        pixel,
        instance_id,
        uniforms.viewport.inv_pixel_scale,
    };
}

[[fragment]] auto zone_overlay_fragment(const Overlay_instance_vertex_out in [[stage_in]],
                                        constant rasm_zone_pass_uniforms& uniforms [[buffer(0)]],
                                        const device rasm_zone_instance* const instances [[buffer(1)]]) -> half4 {
    const rasm_zone_instance zone = instances[in.instance_index];
    const float2 center = zone.bounds.xy + 0.5F * zone.bounds.zw;
    const float2 half_size = 0.5F * zone.bounds.zw;
    const float2 local = in.pixel - center;
    const bool continuous = ((zone.state_flags | uniforms.flags) & rasm_zone_flags_continuous_corners) != 0U;
    const bool is_active = (zone.state_flags & (rasm_zone_flags_hovered | rasm_zone_flags_active | rasm_zone_flags_highlighted)) != 0U;
    const bool reduce_transparency = ((zone.state_flags | uniforms.flags) & rasm_zone_flags_reduce_transparency) != 0U;

    const float d = sdf_shape_distance(local, half_size, zone.corner_radii, continuous);
    const float shadow_d = sdf_shape_distance(local - zone.shadow_offset, half_size, zone.corner_radii, continuous);
    return shade_zone_surface(local,
                              half_size,
                              d,
                              shadow_d,
                              zone.border_width,
                              zone.glow_radius,
                              zone.sensitivity_halo,
                              zone.halo_width,
                              zone.progress,
                              zone.fill_color,
                              zone.accent_color,
                              zone.border_color,
                              is_active,
                              reduce_transparency,
                              in.pixel,
                              in.inv_pixel_scale,
                              uniforms);
}

[[vertex]] auto zone_field_vertex(const uint vertex_id [[vertex_id]], constant rasm_zone_pass_uniforms& uniforms [[buffer(0)]]) -> Overlay_quad_vertex_out {
    const float2 uv = overlay_quad_uv(vertex_id);
    const float2 pixel = safe_div(uv, uniforms.viewport.inv_size);
    return Overlay_quad_vertex_out{
        overlay_to_ndc(pixel, uniforms.viewport.inv_size),
        pixel,
        uv,
    };
}

[[fragment]] auto
zone_field_fragment(const Overlay_quad_vertex_out in [[stage_in]], constant rasm_zone_pass_uniforms& uniforms [[buffer(0)]], const device rasm_zone_instance* const instances [[buffer(1)]]) -> half4 {
    const uint count = uniforms.zone_count;
    const uint offset = uniforms.zone_offset;
    float morph_sdf = 1e6F;
    float shadow_sdf = 1e6F;
    float4 blended_fill = float4(0.0F);
    float4 blended_accent = float4(0.0F);
    float4 blended_border = float4(0.0F);
    float2 blended_center = in.pixel;
    float2 blended_half = float2(1.0F);
    float blended_border_w = 1.0F;
    float blended_glow_r = 0.0F;
    float blended_halo = 0.0F;
    float blended_halo_w = 1.0F;
    float blended_progress = 0.0F;
    float active_weight = 0.0F;

    for (uint i = 0U; i < count; ++i) {
        const rasm_zone_instance zone = instances[offset + i];
        const float2 center = zone.bounds.xy + 0.5F * zone.bounds.zw;
        const float2 half_size = 0.5F * zone.bounds.zw;
        const float2 local = in.pixel - center;
        const bool continuous = ((zone.state_flags | uniforms.flags) & rasm_zone_flags_continuous_corners) != 0U;
        const bool is_spanned = (zone.state_flags & rasm_zone_flags_spanned) != 0U;
        const bool is_active = (zone.state_flags & (rasm_zone_flags_hovered | rasm_zone_flags_active | rasm_zone_flags_highlighted)) != 0U;

        const float d = sdf_shape_distance(local, half_size, zone.corner_radii, continuous);
        const float sd = sdf_shape_distance(local - zone.shadow_offset, half_size, zone.corner_radii, continuous);
        const float k = metal::select(0.0F, uniforms.morph_k, is_spanned);
        const float2 blend = sdf_smin_cubic_blend(morph_sdf, d, k);
        const float w = metal::select(blend.y, 1.0F, i == 0U);

        morph_sdf = metal::select(blend.x, d, i == 0U);
        shadow_sdf = metal::select(sdf_smin_cubic_blend(shadow_sdf, sd, k).x, sd, i == 0U);
        blended_fill = metal::mix(blended_fill, zone.fill_color, w);
        blended_accent = metal::mix(blended_accent, zone.accent_color, w);
        blended_border = metal::mix(blended_border, zone.border_color, w);
        blended_center = metal::mix(blended_center, center, w);
        blended_half = metal::mix(blended_half, half_size, w);
        blended_border_w = metal::mix(blended_border_w, zone.border_width, w);
        blended_glow_r = metal::mix(blended_glow_r, zone.glow_radius, w);
        blended_halo = metal::mix(blended_halo, zone.sensitivity_halo, w);
        blended_halo_w = metal::mix(blended_halo_w, zone.halo_width, w);
        blended_progress = metal::mix(blended_progress, zone.progress, w);
        active_weight = metal::mix(active_weight, metal::select(0.0F, 1.0F, is_active), w);
    }

    const bool reduce_transparency = (uniforms.flags & rasm_zone_flags_reduce_transparency) != 0U;
    return shade_zone_surface(in.pixel - blended_center,
                              blended_half,
                              morph_sdf,
                              shadow_sdf,
                              blended_border_w,
                              blended_glow_r,
                              blended_halo,
                              blended_halo_w,
                              blended_progress,
                              blended_fill,
                              blended_accent,
                              blended_border,
                              active_weight > 0.5F,
                              reduce_transparency,
                              in.pixel,
                              uniforms.viewport.inv_pixel_scale,
                              uniforms);
}

[[vertex]] auto tiling_guide_vertex(const uint vertex_id [[vertex_id]],
                                    const uint instance_id [[instance_id]],
                                    constant rasm_zone_pass_uniforms& uniforms [[buffer(0)]],
                                    const device rasm_tiling_guide_instance* const guides [[buffer(1)]]) -> Overlay_instance_vertex_out {
    const float2 uv = overlay_quad_uv(vertex_id);
    const rasm_tiling_guide_instance guide = guides[instance_id];
    const float pad = guide.line_width * 3.0F + 4.0F;
    const float2 pixel = (guide.bounds.xy - pad) + uv * (guide.bounds.zw + 2.0F * pad);
    return Overlay_instance_vertex_out{
        overlay_to_ndc(pixel, uniforms.viewport.inv_size),
        pixel,
        instance_id,
        uniforms.viewport.inv_pixel_scale,
    };
}

[[fragment]] auto tiling_guide_fragment(const Overlay_instance_vertex_out in [[stage_in]], const device rasm_tiling_guide_instance* const guides [[buffer(1)]]) -> half4 {
    const rasm_tiling_guide_instance guide = guides[in.instance_index];
    const uint active_kind = is_function_constant_defined(tiling_guide_kind) ? tiling_guide_kind : uint(guide.kind);
    const float2 center = guide.bounds.xy + 0.5F * guide.bounds.zw;
    const float2 half_size = 0.5F * guide.bounds.zw;
    const float2 local = in.pixel - center;
    const float d_box = sdf_continuous_squircle(local, half_size, guide.corner_radius);
    const float aa = overlay_aa_width(d_box, in.inv_pixel_scale);
    const half box_mask = half(sdf_aa_fill(d_box, aa));
    const half box_stroke = half(sdf_aa_stroke(d_box + 0.5F * guide.line_width, guide.line_width, aa));

    const float min_side = metal::max(metal::min(half_size.x, half_size.y), 1.0F);
    const float center_r = min_side * metal::clamp(guide.center_ratio, 0.05F, 0.9F);
    const float d_center = metal::length(local) - center_r;
    const half center_fill = half(sdf_aa_fill(d_center, aa));
    const half center_ring = half(sdf_aa_stroke(d_center, guide.line_width, aa));

    const float2 safe_half = metal::max(half_size, float2(1.0F));
    const float2 norm = local / safe_half;
    const float diag_scale = 1.0F / metal::length(1.0F / safe_half);
    const float diag_a = (norm.x - norm.y) * diag_scale;
    const float diag_b = (norm.x + norm.y) * diag_scale;
    const half diag_lines = half(metal::max(sdf_aa_stroke(diag_a, guide.line_width, aa), sdf_aa_stroke(diag_b, guide.line_width, aa))) * (1.0H - center_fill);

    const uint tri_sector = metal::select(metal::select(1U, 3U, norm.y > 0.0F), metal::select(4U, 2U, norm.x > 0.0F), metal::abs(norm.x) > metal::abs(norm.y));
    const bool drop_active = metal::select(tri_sector == guide.active_sector && d_center > 0.0F, d_center <= 0.0F, guide.active_sector == 0U);
    const half drop_mask = metal::max(box_stroke, metal::max(center_ring, diag_lines));
    const half drop_highlight = half(drop_active) * 0.45H;

    const bool split_vertical = guide.active_sector != 0U;
    const float split_pos = metal::mix(-metal::select(half_size.y, half_size.x, split_vertical), metal::select(half_size.y, half_size.x, split_vertical), metal::saturate(guide.center_ratio));
    const float split_coord = metal::select(local.y, local.x, split_vertical);
    const half split_band = half(sdf_aa_stroke(split_coord - split_pos, guide.line_width * 2.0F, aa));

    const float strip_t = min_side * metal::clamp(guide.center_ratio, 0.02F, 0.45F);
    const bool in_left = (local.x + half_size.x) < strip_t;
    const bool in_right = (half_size.x - local.x) < strip_t;
    const bool in_top = (local.y + half_size.y) < strip_t;
    const bool in_bottom = (half_size.y - local.y) < strip_t;
    const half strip_active = half((in_left && (guide.active_sector & 1U) != 0U) || (in_right && (guide.active_sector & 2U) != 0U) || (in_top && (guide.active_sector & 4U) != 0U)
                                   || (in_bottom && (guide.active_sector & 8U) != 0U));
    const half strip_mask = metal::max(box_stroke, strip_active * 0.55H);

    const float seam_axis = metal::select(local.y, local.x, guide.active_sector == 0U);
    const float seam_line = sdf_aa_stroke(seam_axis, guide.line_width * 1.5F, aa);
    const float grip_d = sdf_continuous_squircle(in.pixel - guide.pointer, float2(guide.line_width * 3.0F), guide.line_width * 2.0F);
    const half seam_mask = half(metal::max(seam_line, sdf_aa_fill(grip_d, aa)));

    const half divider_mask = half(metal::max(sdf_aa_stroke(local.x, guide.line_width, aa), sdf_aa_stroke(local.y, guide.line_width, aa)));

    const half kind_mask =
        metal::select(metal::select(metal::select(metal::select(drop_mask, split_band, active_kind == rasm_guide_kind_dwindle_split), strip_mask, active_kind == rasm_guide_kind_snap_strip),
                                    seam_mask,
                                    active_kind == rasm_guide_kind_resize_seam),
                      divider_mask,
                      active_kind == rasm_guide_kind_zone_divider);
    const half kind_fill = metal::select(0.0H, drop_highlight, active_kind == rasm_guide_kind_drop_zone);

    const half4 line_premul = premul_masked(half4(guide.primary_color), kind_mask * box_mask * half(metal::saturate(guide.progress)));
    const half4 fill_premul = premul_masked(half4(guide.secondary_color), kind_fill * box_mask * half(metal::saturate(guide.progress)));
    return blend_normal_premul(fill_premul, line_premul);
}
