#include <metal_stdlib>

#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/primitives.h"
#include "overlay_frame.h"
#include "overlays.h"

#pragma METAL fp math_mode(relaxed)
#pragma METAL fp contract(on)

// --- [CONSTANTS] -----------------------------------------------------------------------

constant uint window_proxy_mode [[function_constant(0)]];

namespace {

constexpr metal::sampler linear_zero(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_zero);

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] auto window_control_window_proxy_vertex(const uint vertex_id [[vertex_id]],
    const uint instance_id [[instance_id]],
    constant overlay_window_proxy_uniforms& uniforms [[buffer(0)]],
    const device overlay_window_proxy_instance* const instances [[buffer(1)]]) -> Overlay_vertex_out {
    const float2 uv = overlay_quad_uv(vertex_id);
    const overlay_window_proxy_instance inst = instances[instance_id];
    const uint active_mode = is_function_constant_defined(window_proxy_mode) ? window_proxy_mode : uint(uniforms.mode);
    const bool use_union = active_mode == overlay_window_proxy_mode_genie;
    const float2 min_pt = metal::select(inst.bounds.xy, metal::min(inst.bounds.xy, inst.target_bounds.xy), use_union);
    const float2 max_pt = metal::select(inst.bounds.xy + inst.bounds.zw, metal::max(inst.bounds.xy + inst.bounds.zw, inst.target_bounds.xy + inst.target_bounds.zw), use_union);
    const float shadow_extent = metal::select(0.0F,
        metal::max(uniforms.shadow_feather, 0.5F) * overlay_glow_sigma_extent + metal::max(metal::abs(uniforms.shadow_offset.x), metal::abs(uniforms.shadow_offset.y)),
        uniforms.shadow_color.a > 0.0F);
    const float pad = metal::max(inst.shadow_pad, shadow_extent) + uniforms.rim_width + 2.0F;
    const float2 pixel = metal::mix(min_pt - pad, max_pt + pad, uv);
    return Overlay_vertex_out{
        overlay_to_ndc(pixel, uniforms.viewport.inv_size),
        pixel,
        instance_id,
        uniforms.viewport.inv_pixel_scale,
    };
}

[[fragment]] auto window_control_window_proxy_fragment(const Overlay_vertex_out in [[stage_in]],
    metal::texture2d<half, metal::access::sample> proxy_texture [[texture(0)]],
    constant overlay_window_proxy_uniforms& uniforms [[buffer(0)]],
    const device overlay_window_proxy_instance* const instances [[buffer(1)]]) -> half4 {
    const overlay_window_proxy_instance inst = instances[in.instance_index];
    const bool reduce_motion = ((inst.flags | uniforms.flags) & overlay_window_proxy_flags_reduce_motion) != 0U;
    const bool reduce_transparency = ((inst.flags | uniforms.flags) & overlay_window_proxy_flags_reduce_transparency) != 0U;
    const bool continuous = ((inst.flags | uniforms.flags) & overlay_window_proxy_flags_continuous_corners) != 0U;
    const bool is_hovered_or_selected = (inst.flags & (overlay_window_proxy_flags_hovered | overlay_window_proxy_flags_selected)) != 0U;
    const uint requested_mode = is_function_constant_defined(window_proxy_mode) ? window_proxy_mode : uint(uniforms.mode);
    const uint active_mode = reduce_motion && requested_mode != overlay_window_proxy_mode_edge_peek ? uint(overlay_window_proxy_mode_card) : requested_mode;

    const float p = metal::saturate(inst.progress);
    const float2 bounds_size = metal::max(inst.bounds.zw, float2(1.0F));
    const float2 inv_size = 1.0F / bounds_size;
    const float2 half_size = 0.5F * bounds_size;
    const float2 offset = in.pixel - inst.bounds.xy;
    const float2 local = offset - half_size;
    const float2 uv = offset * inv_size;

    const bool horizontal = inst.edge == overlay_edge_direction_left || inst.edge == overlay_edge_direction_right;
    const bool mirrored = inst.edge == overlay_edge_direction_top || inst.edge == overlay_edge_direction_left;
    const auto oriented = [=](const float2 v) { return metal::select(v, v.yx, horizontal); };
    const auto mirror = [=](const float t) { return metal::select(t, 1.0F - t, mirrored); };
    const auto along = [&] { return mirror(oriented(uv).y); };
    const float2 sample_uv = [&] {
        switch (active_mode) {
        case overlay_window_proxy_mode_genie: {
            const float2 phases = metal::smoothstep(float2(0.0F, 0.35F), float2(0.55F, 1.0F), float2(p));
            const float4 target_uv = (float4(inst.target_bounds.xy, inst.target_bounds.xy + inst.target_bounds.zw) - inst.bounds.xyxy) * inv_size.xyxy;
            const float target_near = mirror(oriented(metal::select(target_uv.zw, target_uv.xy, mirrored)).y);
            const float2 ends = metal::mix(float2(1.0F, 0.0F), float2(target_near), phases);
            const float warped_along = (along() - ends.y) / metal::max(ends.x - ends.y, 1e-4F);
            const float funnel = 0.5F - 0.5F * metal::fast::cospi(metal::saturate(warped_along));
            const float center = oriented(0.5F * (target_uv.xy + target_uv.zw)).x;
            const float scale = oriented(metal::max(inst.target_bounds.zw, float2(1.0F)) * inv_size).x;
            const float warped_across = center + (oriented(uv).x - center) / metal::max(metal::mix(1.0F, scale, funnel * phases.x), 1e-3F);
            return oriented(float2(warped_across, mirror(warped_along)));
        }
        case overlay_window_proxy_mode_pixelate: {
            const float2 cell = metal::min(metal::max(inst.pixel_block_size * (1.0F + p * 8.0F), 1.0F) * inv_size, 1.0F);
            return (metal::floor(uv / cell) + 0.5F) * cell;
        }
        default:
            return uv;
        }
    }();
    const bool is_genie = active_mode == overlay_window_proxy_mode_genie;
    const float2 atlas_uv = inst.uv_bounds.xy + metal::saturate(sample_uv) * inst.uv_bounds.zw;
    const bool textured = !is_function_constant_defined(window_proxy_mode) || window_proxy_mode != overlay_window_proxy_mode_edge_peek;
    const half4 sampled = textured ? proxy_texture.sample(linear_zero, atlas_uv) : half4(0.0H);

    const float2 proxy_local = metal::select(local, (sample_uv - 0.5F) * bounds_size, is_genie);
    const auto distance = [&](const float2 at) __attribute__((always_inline)) { return sdf_shape_distance(at, half_size, inst.corner_radii, continuous); };
    const float d = distance(proxy_local);
    const float aa = overlay_aa_width(d, in.inv_pixel_scale);
    const half clip_mask = half(sdf_aa_fill(d, aa)) * half(p < 1.0F || !is_genie);
    const half rim_mask = is_hovered_or_selected ? half(sdf_aa_stroke(d + 0.5F * uniforms.rim_width, uniforms.rim_width, aa)) : 0.0H;

    const half simple_fade = half(1.0F - p);
    const auto [mode_mask, accent_mask] = [&] {
        const float soft = metal::max(inst.feather, 0.05F);
        const float thresh = metal::mix(-soft, 1.0F + soft, p);
        const auto reveal = [=](const float field) { return half(metal::smoothstep(thresh - soft, thresh + soft, field)); };
        switch (active_mode) {
        case overlay_window_proxy_mode_card:
        case overlay_window_proxy_mode_pixelate:
            return half2(simple_fade, 0.0H);
        case overlay_window_proxy_mode_genie:
            return half2(half(1.0F - metal::smoothstep(0.85F, 1.0F, p)), 0.0H);
        case overlay_window_proxy_mode_dissolve:
            return half2(reveal(ign_dither(in.position.xy)) * simple_fade, 0.0H);
        case overlay_window_proxy_mode_burn: {
            const float field = ign_dither(in.position.xy) * 0.65F + (1.0F - metal::saturate(along())) * 0.35F;
            const float ember_half_w = soft * metal::max(uniforms.burn_ember_width, 1e-3F);
            const float2 edges = metal::smoothstep(float2(thresh - ember_half_w, thresh), float2(thresh, thresh + ember_half_w), float2(field));
            return half2(reveal(field) * simple_fade, half(edges.x * (1.0F - edges.y)) * half(p > 0.0F && p < 1.0F));
        }
        case overlay_window_proxy_mode_wipe:
            return half2(reveal(metal::saturate(along())) * half(p < 1.0F), 0.0H);
        case overlay_window_proxy_mode_circle: {
            const float iris_dist = metal::fast::length(local) * inv_size.y;
            const float iris_max = metal::fast::length(half_size) * inv_size.y + soft;
            const float iris_r = metal::mix(iris_max, -soft, p);
            return half2(half(1.0F - metal::smoothstep(iris_r - soft, iris_r + soft, iris_dist)) * half(p < 1.0F), 0.0H);
        }
        case overlay_window_proxy_mode_edge_peek: {
            const float peek_band = metal::max(inst.edge_peek_extent, 1.0F);
            const float2 spans = oriented(bounds_size);
            const half vignette = half(metal::smoothstep(0.0F, peek_band, (1.0F - metal::saturate(along())) * spans.y));
            const half pill = half(sdf_aa_fill(metal::abs(oriented(uv).x - 0.5F) * spans.x - metal::min(spans.x * 0.15F, peek_band * 2.0F), aa));
            return half2(reduce_motion ? simple_fade : metal::mix(1.0H, vignette, 0.5H) * simple_fade, pill * (1.0H - vignette) * 0.45H * simple_fade);
        }
        default:
            return half2(simple_fade, 0.0H);
        }
    }();
    const half opacity = overlay_effective_alpha(half(metal::saturate(inst.opacity)), reduce_transparency);
    const half active_mask = mode_mask * opacity;
    const half4 base_proxy = sampled * clip_mask * active_mask;
    const half hdr = active_mode == overlay_window_proxy_mode_burn ? half(1.0F + uniforms.hdr_boost) : 1.0H;
    const half4 accent = accent_mask > 0.0H ? premultiply(half4(half3(uniforms.burn_color.rgb) * hdr, half(uniforms.burn_color.a)), accent_mask * clip_mask * opacity) : half4(0.0H);
    const half4 proxy_premul = blend_normal_premul(base_proxy, accent);

    const half4 rim_premul = premultiply(half4(uniforms.rim_color), rim_mask * active_mask);
    const bool shadowed = uniforms.shadow_color.a > 0.0F && clip_mask < 1.0H && active_mask > 0.0H;
    const half shadow_mask = shadowed ? half(sdf_analytic_shadow(distance(proxy_local - uniforms.shadow_offset), uniforms.shadow_feather)) * (1.0H - clip_mask) * active_mask : 0.0H;
    const half4 shadow_premul = premultiply(half4(uniforms.shadow_color), shadow_mask);
    return blend_normal_premul(blend_normal_premul(shadow_premul, proxy_premul), rim_premul);
}
