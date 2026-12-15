#include <metal_stdlib>

#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/primitives.h"
#include "overlay_frame.h"

#pragma METAL fp math_mode(relaxed)
#pragma METAL fp contract(on)

// --- [CONSTANTS] -----------------------------------------------------------------------

constant uint zone_appearance_mode [[function_constant(0)]];
constant uint tiling_guide_kind [[function_constant(1)]];
constexpr constant uint zone_active_flags = overlay_zone_flags_hovered | overlay_zone_flags_active | overlay_zone_flags_highlighted;

// --- [MODELS] --------------------------------------------------------------------------

struct Zone_sample {
    overlay_zone_instance look;
    float3 field;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto zone_active(const overlay_zone_flags flags) -> bool { return (flags & zone_active_flags) != 0U; }

static inline auto zone_sample(const overlay_zone_instance zone, const float2 pixel, constant overlay_zone_pass_uniforms& uniforms) -> Zone_sample {
    const float2 half_size = 0.5F * zone.bounds.zw;
    const float2 local = pixel - (zone.bounds.xy + half_size);
    const bool continuous = ((zone.state_flags | uniforms.flags) & overlay_zone_flags_continuous_corners) != 0U;
    const float d = sdf_shape_distance(local, half_size, zone.corner_radii, continuous);
    const bool offset_shadow = uniforms.shadow_color.a > 0.0F && metal::any(zone.shadow_offset != 0.0F);
    return Zone_sample{zone, float3(d, offset_shadow ? sdf_shape_distance(local - zone.shadow_offset, half_size, zone.corner_radii, continuous) : d, float(zone_active(zone.state_flags)))};
}

static inline auto zone_reach(const device overlay_zone_instance& zone, constant overlay_zone_pass_uniforms& uniforms) -> float {
    const float glow = zone_active(zone.state_flags) ? zone.glow_radius * overlay_glow_sigma_extent : 0.0F;
    const float shadow = uniforms.shadow_color.a > 0.0F ? uniforms.shadow_feather * overlay_glow_sigma_extent + metal::max(metal::abs(zone.shadow_offset.x), metal::abs(zone.shadow_offset.y)) : 0.0F;
    return zone.border_width + metal::max(glow, shadow) + zone.sensitivity_halo + 2.0F;
}

static inline auto zone_morph(const overlay_zone_flags flags, constant overlay_zone_pass_uniforms& uniforms) -> float { return (flags & overlay_zone_flags_spanned) != 0U ? uniforms.morph_k : 0.0F; }

static inline auto zone_surface(const Zone_sample sampled, const float2 pixel, constant overlay_zone_pass_uniforms& uniforms) -> half4 {
    const overlay_zone_instance zone = sampled.look;
    const auto [d, shadow_d, activity] = sampled.field;
    const float2 half_size = 0.5F * zone.bounds.zw;
    const float2 local = pixel - (zone.bounds.xy + half_size);
    const bool is_active = activity > 0.5F;
    const float aa = overlay_aa_width(d, uniforms.viewport.inv_pixel_scale);
    const half fill_mask = half(sdf_aa_fill(d, aa));
    const half hairline_mask = half(sdf_aa_stroke(d + 0.5F * zone.border_width, zone.border_width, aa));
    const half halo_mask = zone.sensitivity_halo > 0.0F && is_active ? half(sdf_aa_stroke(d - 0.5F * zone.sensitivity_halo, zone.halo_width, aa)) : 0.0H;
    const half glow_mask = is_active ? overlay_compact_glow(d, zone.glow_radius) : 0.0H;
    const half shadow_mask = uniforms.shadow_color.a > 0.0F && fill_mask < 1.0H ? half(sdf_analytic_shadow(shadow_d, uniforms.shadow_feather)) : 0.0H;

    const uint active_mode = is_function_constant_defined(zone_appearance_mode) ? zone_appearance_mode : uint(uniforms.appearance);
    const bool reduce_transparency = ((zone.state_flags | uniforms.flags) & overlay_zone_flags_reduce_transparency) != 0U;
    const half hdr = 1.0H + half(uniforms.hdr_boost) * half(is_active);
    const half fade = half(metal::saturate(zone.progress));
    const auto dual_fill = [&] {
        const half diagonal = half(metal::saturate(0.5F + metal::dot(local / metal::max(half_size, 1.0F), float2(0.25F))));
        return metal::mix(half4(zone.fill_color), half4(zone.accent_color), diagonal);
    };
    const half4 fill_base = is_active || active_mode == overlay_zone_appearance_custom ? dual_fill() : half4(zone.fill_color);
    const auto glass_rim = [&, distance = d] {
        const float lit = 0.35F + 0.65F * metal::abs(metal::dot(safe_normalize(local), float2(M_SQRT1_2_F)));
        return half(metal::smoothstep(-zone.border_width * 4.0F, 0.0F, distance) * lit * uniforms.glass_rim_intensity);
    };
    const half rim = active_mode == overlay_zone_appearance_glass && zone.border_width > 0.0F ? glass_rim() : 0.0H;
    const half3 fill_rgb = metal::max(fill_base.rgb * hdr + half3(zone.border_color.rgb) * rim + dither_8bit_offset(pixel), half3(0.0H));
    const half4 fill_premul = premultiply(half4(fill_rgb, overlay_effective_alpha(fill_base.a, reduce_transparency)), fill_mask * fade);
    const half4 border_premul = premultiply(half4(zone.border_color), metal::saturate(hairline_mask + halo_mask * 0.5H) * fade);
    const half4 glow_premul = premultiply(half4(half3(uniforms.glow_color.rgb) * hdr, half(uniforms.glow_color.a)), glow_mask * (1.0H - fill_mask) * fade);
    const half4 shadow_premul = premultiply(half4(uniforms.shadow_color), shadow_mask * (1.0H - fill_mask) * fade);
    return blend_normal_premul(shadow_premul, blend_normal_premul(blend_normal_premul(glow_premul, fill_premul), border_premul));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] auto window_control_zone_quad_vertex(const uint vertex_id [[vertex_id]],
    const uint instance_id [[instance_id]],
    constant overlay_zone_pass_uniforms& uniforms [[buffer(0)]],
    const device overlay_zone_instance* const instances [[buffer(1)]]) -> Overlay_vertex_out {
    const device overlay_zone_instance& zone = instances[instance_id];
    const float pad = zone_reach(zone, uniforms);
    return overlay_vertex((zone.bounds.xy - pad) + overlay_quad_uv(vertex_id) * (zone.bounds.zw + 2.0F * pad), instance_id, uniforms.viewport);
}

[[fragment]] auto window_control_zone_overlay_fragment(
    const Overlay_vertex_out in [[stage_in]], constant overlay_zone_pass_uniforms& uniforms [[buffer(0)]], const device overlay_zone_instance* const instances [[buffer(1)]]) -> half4 {
    return zone_surface(zone_sample(instances[in.instance_index], in.pixel, uniforms), in.pixel, uniforms);
}

[[vertex]] auto window_control_zone_field_vertex(
    const uint vertex_id [[vertex_id]], constant overlay_zone_pass_uniforms& uniforms [[buffer(0)]], const device overlay_zone_instance* const instances [[buffer(1)]]) -> Overlay_vertex_out {
    const auto united = [&](const auto& self, const uint index, const float4 box, const float reach) -> float4 {
        const device overlay_zone_instance& zone = instances[uniforms.zone_offset + index];
        const float4 grown = float4(metal::min(box.xy, zone.bounds.xy), metal::max(box.zw, zone.bounds.xy + zone.bounds.zw));
        const float widest = metal::max(reach, zone_reach(zone, uniforms) + zone_morph(zone.state_flags, uniforms));
        return index + 1U < uniforms.zone_count ? self(self, index + 1U, grown, widest) : grown + float4(float2(-widest), float2(widest));
    };
    const float4 box = uniforms.zone_count > 0U ? united(united, 0U, float4(float2(FLT_MAX), float2(-FLT_MAX)), 0.0F) : float4(0.0F);
    return overlay_vertex(metal::mix(box.xy, box.zw, overlay_quad_uv(vertex_id)), uniforms.zone_offset, uniforms.viewport);
}

[[fragment]] auto window_control_zone_field_fragment(
    const Overlay_vertex_out in [[stage_in]], constant overlay_zone_pass_uniforms& uniforms [[buffer(0)]], const device overlay_zone_instance* const instances [[buffer(1)]]) -> half4 {
    const auto merged = [&](const Zone_sample held, const overlay_zone_instance zone, const float k) __attribute__((always_inline)) {
        const float3 own = zone_sample(zone, in.pixel, uniforms).field;
        const auto [morphed, w] = sdf_smin_cubic_blend(held.field.x, own.x, k);
        const overlay_zone_flags flags = overlay_zone_flags(metal::select(0U, uint(held.look.state_flags), w < 1.0F) | metal::select(0U, uint(zone.state_flags), w > 0.0F));
        return Zone_sample{{metal::mix(held.look.bounds, zone.bounds, w),
                               metal::mix(held.look.corner_radii, zone.corner_radii, w),
                               metal::mix(held.look.fill_color, zone.fill_color, w),
                               metal::mix(held.look.accent_color, zone.accent_color, w),
                               metal::mix(held.look.border_color, zone.border_color, w),
                               metal::mix(held.look.border_width, zone.border_width, w),
                               metal::mix(held.look.glow_radius, zone.glow_radius, w),
                               metal::mix(held.look.sensitivity_halo, zone.sensitivity_halo, w),
                               metal::mix(held.look.halo_width, zone.halo_width, w),
                               metal::mix(held.look.progress, zone.progress, w),
                               flags,
                               metal::mix(held.look.shadow_offset, zone.shadow_offset, w)},
            float3(morphed, sdf_smin_cubic_blend(held.field.y, own.y, k).x, metal::mix(held.field.z, own.z, w))};
    };
    const auto folded = [&](const auto& self, const uint index, const Zone_sample held) -> half4 {
        const device overlay_zone_instance& zone = instances[in.instance_index + index];
        const float2 half_size = 0.5F * zone.bounds.zw;
        const float2 local = in.pixel - (zone.bounds.xy + half_size);
        const auto nearest = [&](const float2 at) {
            const float outer = rounded_box(at, half_size, 0.0F);
            return outer - 0.05F * metal::abs(outer);
        };
        const float k = zone_morph(zone.state_flags, uniforms);
        const bool reached = metal::any(float2(nearest(local), nearest(local - zone.shadow_offset)) < held.field.xy + k);
        const Zone_sample next = reached ? merged(held, zone, k) : held;
        return index + 1U < uniforms.zone_count ? self(self, index + 1U, next) : zone_surface(next, in.pixel, uniforms);
    };
    const Zone_sample first = zone_sample(instances[in.instance_index], in.pixel, uniforms);
    return uniforms.zone_count > 1U ? folded(folded, 1U, first) : zone_surface(first, in.pixel, uniforms);
}

[[vertex]] auto window_control_tiling_guide_vertex(const uint vertex_id [[vertex_id]],
    const uint instance_id [[instance_id]],
    constant overlay_zone_pass_uniforms& uniforms [[buffer(0)]],
    const device overlay_tiling_guide_instance* const guides [[buffer(1)]]) -> Overlay_vertex_out {
    const device overlay_tiling_guide_instance& guide = guides[instance_id];
    const float pad = guide.line_width * 3.0F + 4.0F;
    return overlay_vertex((guide.bounds.xy - pad) + overlay_quad_uv(vertex_id) * (guide.bounds.zw + 2.0F * pad), instance_id, uniforms.viewport);
}

[[fragment]] auto window_control_tiling_guide_fragment(const Overlay_vertex_out in [[stage_in]], const device overlay_tiling_guide_instance* const guides [[buffer(1)]]) -> half4 {
    const overlay_tiling_guide_instance guide = guides[in.instance_index];
    const uint active_kind = is_function_constant_defined(tiling_guide_kind) ? tiling_guide_kind : uint(guide.kind);
    const float2 half_size = 0.5F * guide.bounds.zw;
    const float2 local = in.pixel - (guide.bounds.xy + half_size);
    const float d_box = sdf_continuous_squircle(local, half_size, guide.corner_radius);
    const float aa = overlay_aa_width(d_box, in.inv_pixel_scale);
    const float min_side = metal::max(metal::min(half_size.x, half_size.y), 1.0F);
    const auto box_stroke = [&] { return half(sdf_aa_stroke(d_box + 0.5F * guide.line_width, guide.line_width, aa)); };
    const auto line = [&](const float distance, const float width) { return half(sdf_aa_stroke(distance, width, aa)); };
    const auto split = [&] {
        const float2 axis = guide.active_sector != 0U ? float2(local.x, half_size.x) : float2(local.y, half_size.y);
        return line(axis.x - metal::mix(-axis.y, axis.y, metal::saturate(guide.center_ratio)), guide.line_width * 2.0F);
    };
    const auto strip = [&] {
        const bool4 armed = bool4((uint4(guide.active_sector) >> uint4(0U, 1U, 2U, 3U)) & 1U);
        const bool4 near = half_size.xxyy + float4(local.x, -local.x, local.y, -local.y) < min_side * metal::clamp(guide.center_ratio, 0.02F, 0.45F);
        return metal::max(box_stroke(), half(metal::any(armed && near)) * 0.55H);
    };
    const auto seam = [&] {
        const float grip = sdf_continuous_squircle(in.pixel - guide.pointer, float2(guide.line_width * 3.0F), guide.line_width * 2.0F);
        return metal::max(line(guide.active_sector == 0U ? local.x : local.y, guide.line_width * 1.5F), half(sdf_aa_fill(grip, aa)));
    };
    const auto drop = [&] {
        const float d_center = sdf_rounded_box(local, half_size * (2.0F * metal::clamp(guide.center_ratio, 0.0F, 0.5F)), 0.0F);
        const float2 inv_half = 1.0F / metal::max(half_size, float2(1.0F));
        const float2 norm = local * inv_half;
        const float2 diagonals = float2(norm.x - norm.y, norm.x + norm.y) * metal::fast::rsqrt(metal::length_squared(inv_half));
        const half diag_lines = metal::max(line(diagonals.x, guide.line_width), line(diagonals.y, guide.line_width)) * (1.0H - half(sdf_aa_fill(d_center, aa)));
        const uint side = norm.y < norm.x ? (norm.y < -norm.x ? 1U : 2U) : (norm.y < -norm.x ? 4U : 3U);
        const uint sector = d_center <= 0.0F ? 0U : side;
        return half2(metal::max3(box_stroke(), line(d_center, guide.line_width), diag_lines), half(sector == guide.active_sector) * 0.45H);
    };
    const half2 ink = [&]() -> half2 {
        switch (overlay_guide_kind(active_kind)) {
        case overlay_guide_kind_drop_zone:
            return drop();
        case overlay_guide_kind_dwindle_split:
            return half2(split(), 0.0H);
        case overlay_guide_kind_snap_strip:
            return half2(strip(), 0.0H);
        case overlay_guide_kind_resize_seam:
            return half2(seam(), 0.0H);
        case overlay_guide_kind_zone_divider:
            return half2(metal::max(line(local.x, guide.line_width), line(local.y, guide.line_width)), 0.0H);
        }
    }();
    const half box_mask = half(sdf_aa_fill(d_box, aa));
    const half fade = half(metal::saturate(guide.progress));
    return blend_normal_premul(premultiply(half4(guide.secondary_color), ink.y * box_mask * fade), premultiply(half4(guide.primary_color), ink.x * box_mask * fade));
}
