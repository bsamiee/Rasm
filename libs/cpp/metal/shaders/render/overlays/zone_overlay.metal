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
constexpr constant uint zone_active_flags = rasm_zone_flags_hovered | rasm_zone_flags_active | rasm_zone_flags_highlighted;

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto zone_distances(const rasm_zone_instance zone, const float2 pixel, constant rasm_zone_pass_uniforms& uniforms) -> float2 {
    const float2 half_size = 0.5F * zone.bounds.zw;
    const float2 local = pixel - (zone.bounds.xy + half_size);
    const bool continuous = ((zone.state_flags | uniforms.flags) & rasm_zone_flags_continuous_corners) != 0U;
    const float d = sdf_shape_distance(local, half_size, zone.corner_radii, continuous);
    const bool offset_shadow = uniforms.shadow_color.a > 0.0F && metal::any(zone.shadow_offset != 0.0F);
    return float2(d, offset_shadow ? sdf_shape_distance(local - zone.shadow_offset, half_size, zone.corner_radii, continuous) : d);
}

inline auto shade_zone_surface(const rasm_zone_instance zone, const float2 pixel, const float3 field, constant rasm_zone_pass_uniforms& uniforms) -> half4 {
    const auto [d, shadow_d, activity] = field;
    const float2 half_size = 0.5F * zone.bounds.zw;
    const float2 local = pixel - (zone.bounds.xy + half_size);
    const bool is_active = activity > 0.5F;
    const float aa = overlay_aa_width(d, uniforms.viewport.inv_pixel_scale);
    const half fill_mask = half(sdf_aa_fill(d, aa));
    const half hairline_mask = half(sdf_aa_stroke(d + 0.5F * zone.border_width, zone.border_width, aa));
    const half halo_mask = half(sdf_aa_stroke(d - 0.5F * zone.sensitivity_halo, zone.halo_width, aa)) * half(zone.sensitivity_halo > 0.0F && is_active);
    const half glow_mask = overlay_compact_glow(d, zone.glow_radius) * half(is_active);
    const half shadow_mask = uniforms.shadow_color.a > 0.0F ? half(sdf_analytic_shadow(shadow_d, uniforms.shadow_feather)) : 0.0H;

    const half diag_t = half(metal::saturate(0.5F + metal::dot(local / metal::max(half_size, 1.0F), float2(0.25F))));
    const half4 dual_fill = metal::mix(half4(zone.fill_color), half4(zone.accent_color), diag_t);
    const uint active_appearance = is_function_constant_defined(zone_appearance_mode) ? zone_appearance_mode : uint(uniforms.appearance);
    const bool is_glass = active_appearance == rasm_zone_appearance_glass;
    const bool is_custom = active_appearance == rasm_zone_appearance_custom;
    const half4 fill_base = metal::select(half4(zone.fill_color), dual_fill, is_custom || is_active);
    const half glass_rim = half(metal::smoothstep(-zone.border_width * 4.0F, 0.0F, d)) * half(0.35F + 0.65F * metal::abs(metal::dot(safe_normalize(local), float2(M_SQRT1_2_F, M_SQRT1_2_F))));

    const bool reduce_transparency = ((zone.state_flags | uniforms.flags) & rasm_zone_flags_reduce_transparency) != 0U;
    const half fill_alpha = overlay_effective_alpha(fill_base.a, reduce_transparency);
    const half hdr = 1.0H + half(uniforms.hdr_boost) * half(is_active);
    const half fade = half(metal::saturate(zone.progress));
    const half dither = dither_8bit_offset(pixel);

    const half4 fill_premul = premul_safe(
        half4(metal::max(fill_base.rgb * hdr + half3(zone.border_color.rgb) * (glass_rim * half(uniforms.glass_rim_intensity) * half(is_glass)) + dither, half3(0.0H)), fill_alpha), fill_mask * fade);
    const half4 border_premul = premul_safe(half4(zone.border_color), metal::saturate(hairline_mask + halo_mask * 0.5H) * fade);
    const half4 glow_premul = premul_safe(half4(half3(uniforms.glow_color.rgb) * hdr, half(uniforms.glow_color.a)), glow_mask * (1.0H - fill_mask) * fade);
    const half4 shadow_premul = premul_safe(half4(uniforms.shadow_color), shadow_mask * (1.0H - fill_mask) * fade);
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
    const float glow_pad = metal::select(0.0F, zone.glow_radius * overlay_glow_sigma_extent, (zone.state_flags & zone_active_flags) != 0U);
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
    return shade_zone_surface(zone, in.pixel, float3(zone_distances(zone, in.pixel, uniforms), float((zone.state_flags & zone_active_flags) != 0U)), uniforms);
}

[[vertex]] auto zone_field_vertex(const uint vertex_id [[vertex_id]], constant rasm_zone_pass_uniforms& uniforms [[buffer(0)]]) -> Overlay_quad_vertex_out {
    const float2 uv = overlay_quad_uv(vertex_id);
    const float2 pixel = safe_div(uv, uniforms.viewport.inv_size);
    return Overlay_quad_vertex_out{
        overlay_to_ndc(pixel, uniforms.viewport.inv_size),
        pixel,
    };
}

[[fragment]] auto
zone_field_fragment(const Overlay_quad_vertex_out in [[stage_in]], constant rasm_zone_pass_uniforms& uniforms [[buffer(0)]], const device rasm_zone_instance* const instances [[buffer(1)]]) -> half4 {
    const auto folded = [&](const auto& self, const rasm_zone_instance held, const float3 field, const uint index) -> half4 {
        const rasm_zone_instance zone = instances[uniforms.zone_offset + index];
        const float2 own = zone_distances(zone, in.pixel, uniforms);
        const float k = metal::select(0.0F, uniforms.morph_k, (zone.state_flags & rasm_zone_flags_spanned) != 0U);
        const auto [morphed, w] = sdf_smin_cubic_blend(field.x, own.x, k);
        const rasm_zone_instance look{
            metal::mix(held.bounds, zone.bounds, w),
            metal::mix(held.corner_radii, zone.corner_radii, w),
            metal::mix(held.fill_color, zone.fill_color, w),
            metal::mix(held.accent_color, zone.accent_color, w),
            metal::mix(held.border_color, zone.border_color, w),
            metal::mix(held.border_width, zone.border_width, w),
            metal::mix(held.glow_radius, zone.glow_radius, w),
            metal::mix(held.sensitivity_halo, zone.sensitivity_halo, w),
            metal::mix(held.halo_width, zone.halo_width, w),
            metal::mix(held.progress, zone.progress, w),
            rasm_zone_flags_none,
            metal::mix(held.shadow_offset, zone.shadow_offset, w),
        };
        const float3 next = float3(morphed, sdf_smin_cubic_blend(field.y, own.y, k).x, metal::mix(field.z, float((zone.state_flags & zone_active_flags) != 0U), w));
        return index + 1U < uniforms.zone_count ? self(self, look, next, index + 1U) : shade_zone_surface(look, in.pixel, next, uniforms);
    };
    return uniforms.zone_count > 0U ? folded(folded, rasm_zone_instance{}, float3(FLT_MAX, FLT_MAX, 0.0F), 0U) : half4(0.0H);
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
    const float2 half_size = 0.5F * guide.bounds.zw;
    const float2 local = in.pixel - (guide.bounds.xy + half_size);
    const float d_box = sdf_continuous_squircle(local, half_size, guide.corner_radius);
    const float aa = overlay_aa_width(d_box, in.inv_pixel_scale);
    const float min_side = metal::max(metal::min(half_size.x, half_size.y), 1.0F);
    const half box_stroke = half(sdf_aa_stroke(d_box + 0.5F * guide.line_width, guide.line_width, aa));

    const auto dropped = [&] {
        const float d_center = metal::fast::length(local) - min_side * metal::clamp(guide.center_ratio, 0.05F, 0.9F);
        const float2 inv_half = 1.0F / metal::max(half_size, float2(1.0F));
        const float2 norm = local * inv_half;
        const float2 diagonals = float2(norm.x - norm.y, norm.x + norm.y) * metal::fast::rsqrt(metal::length_squared(inv_half));
        const half diag_lines = half(metal::max(sdf_aa_stroke(diagonals.x, guide.line_width, aa), sdf_aa_stroke(diagonals.y, guide.line_width, aa))) * (1.0H - half(sdf_aa_fill(d_center, aa)));
        const uint tri_sector = metal::select(metal::select(1U, 3U, norm.y > 0.0F), metal::select(4U, 2U, norm.x > 0.0F), metal::abs(norm.x) > metal::abs(norm.y));
        const bool drop_active = metal::select(tri_sector == guide.active_sector && d_center > 0.0F, d_center <= 0.0F, guide.active_sector == 0U);
        return half2(metal::max(box_stroke, metal::max(half(sdf_aa_stroke(d_center, guide.line_width, aa)), diag_lines)), half(drop_active) * 0.45H);
    };
    const auto split = [&] {
        const float2 axis = metal::select(float2(local.y, half_size.y), float2(local.x, half_size.x), guide.active_sector != 0U);
        return half2(half(sdf_aa_stroke(axis.x - metal::mix(-axis.y, axis.y, metal::saturate(guide.center_ratio)), guide.line_width * 2.0F, aa)), 0.0H);
    };
    const auto strip = [&] {
        const bool4 armed = bool4((uint4(guide.active_sector) >> uint4(0U, 1U, 2U, 3U)) & 1U);
        const bool4 near = half_size.xxyy + float4(local.x, -local.x, local.y, -local.y) < min_side * metal::clamp(guide.center_ratio, 0.02F, 0.45F);
        return half2(metal::max(box_stroke, half(metal::any(armed && near)) * 0.55H), 0.0H);
    };
    const auto seam = [&] {
        const float seam_line = sdf_aa_stroke(metal::select(local.y, local.x, guide.active_sector == 0U), guide.line_width * 1.5F, aa);
        const float grip_d = sdf_continuous_squircle(in.pixel - guide.pointer, float2(guide.line_width * 3.0F), guide.line_width * 2.0F);
        return half2(half(metal::max(seam_line, sdf_aa_fill(grip_d, aa))), 0.0H);
    };
    const auto divided = [&] { return half2(half(metal::max(sdf_aa_stroke(local.x, guide.line_width, aa), sdf_aa_stroke(local.y, guide.line_width, aa))), 0.0H); };

    const half2 ink = active_kind == rasm_guide_kind_dwindle_split  ? split()
                      : active_kind == rasm_guide_kind_snap_strip   ? strip()
                      : active_kind == rasm_guide_kind_resize_seam  ? seam()
                      : active_kind == rasm_guide_kind_zone_divider ? divided()
                                                                    : dropped();
    const half box_mask = half(sdf_aa_fill(d_box, aa));
    const half fade = half(metal::saturate(guide.progress));
    return blend_normal_premul(premul_safe(half4(guide.secondary_color), ink.y * box_mask * fade), premul_safe(half4(guide.primary_color), ink.x * box_mask * fade));
}
