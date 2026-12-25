#include <metal_stdlib>

#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"
#include "overlay_frame.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint window_proxy_mode [[function_constant(0)]];
constant bool window_proxy_uses_texture [[function_constant(1)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto proxy_mode(const overlay_window_proxy_uniforms uniforms, const overlay_window_proxy_flags flags) -> uint {
    const uint requested = is_function_constant_defined(window_proxy_mode) ? window_proxy_mode : uint(uniforms.mode);
    const bool reduced = ((uniforms.flags | flags) & overlay_window_proxy_flags_reduce_motion) != 0U;
    return metal::select(requested, uint(overlay_window_proxy_mode_card), reduced && requested != overlay_window_proxy_mode_edge_peek);
}

static inline auto proxy_phase(const float progress, const float2 interval) -> float {
    return interval.x < interval.y ? metal::smoothstep(interval.x, interval.y, progress) : metal::step(interval.x, progress);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[vertex]] auto window_control_window_proxy_vertex(const uint vertex_id [[vertex_id]],
    const uint instance_id [[instance_id]],
    constant overlay_window_proxy_uniforms& uniforms [[buffer(0)]],
    const device overlay_window_proxy_instance* const instances [[buffer(1)]]) -> Overlay_vertex_out {
    const overlay_window_proxy_instance inst = instances[instance_id];
    const bool use_union = proxy_mode(uniforms, inst.flags) == overlay_window_proxy_mode_genie;
    const float2 min_pt = metal::select(inst.bounds.xy, metal::min(inst.bounds.xy, inst.target_bounds.xy), use_union);
    const float2 max_pt = metal::select(inst.bounds.xy + inst.bounds.zw, metal::max(inst.bounds.xy + inst.bounds.zw, inst.target_bounds.xy + inst.target_bounds.zw), use_union);
    const float extent = overlay_shadow_extent(uniforms.shadow_feather);
    const float2 lower = metal::select(float2(inst.shadow_pad), metal::max(extent - uniforms.shadow_offset, inst.shadow_pad), uniforms.shadow_color.a > 0.0F);
    const float2 upper = metal::select(float2(inst.shadow_pad), metal::max(extent + uniforms.shadow_offset, inst.shadow_pad), uniforms.shadow_color.a > 0.0F);
    const float bleed = 2.0F * uniforms.viewport.inv_pixel_scale;
    return overlay_rect_vertex(vertex_id, min_pt - lower - bleed, max_pt + upper + bleed, instance_id, uniforms.viewport);
}

[[fragment]] auto window_control_window_proxy_fragment(const Overlay_vertex_out in [[stage_in]],
    metal::texture2d<half, metal::access::sample> proxy_texture [[texture(0), function_constant(window_proxy_uses_texture)]],
    constant overlay_window_proxy_uniforms& uniforms [[buffer(0)]],
    const device overlay_window_proxy_instance* const instances [[buffer(1)]]) -> half4 {
    const overlay_window_proxy_instance inst = instances[in.instance_index];
    const bool reduce_motion = ((inst.flags | uniforms.flags) & overlay_window_proxy_flags_reduce_motion) != 0U;
    const bool reduce_transparency = ((inst.flags | uniforms.flags) & overlay_window_proxy_flags_reduce_transparency) != 0U;
    const bool continuous = ((inst.flags | uniforms.flags) & overlay_window_proxy_flags_continuous_corners) != 0U;
    const bool is_hovered_or_selected = (inst.flags & (overlay_window_proxy_flags_hovered | overlay_window_proxy_flags_selected)) != 0U;
    const uint active_mode = proxy_mode(uniforms, inst.flags);

    const float p = metal::saturate(inst.progress);
    const float2 bounds_size = metal::max(inst.bounds.zw, float2(1.0F));
    const float2 inv_size = 1.0F / bounds_size;
    const float2 half_size = 0.5F * bounds_size;
    const float2 offset = in.point - inst.bounds.xy;
    const float2 local = offset - half_size;
    const float2 uv = offset * inv_size;

    const bool horizontal = inst.edge == overlay_edge_direction_left || inst.edge == overlay_edge_direction_right;
    const bool mirrored = inst.edge == overlay_edge_direction_top || inst.edge == overlay_edge_direction_left;
    const auto oriented = [=](const float2 v) { return metal::select(v, v.yx, horizontal); };
    const auto mirror = [=](const float t) { return metal::select(t, 1.0F - t, mirrored); };
    const auto along = [=](const float2 at) { return mirror(oriented(at).y); };
    const auto funneled = [&](const float2 at) __attribute__((always_inline)) {
        const float2 phases = float2(proxy_phase(p, uniforms.genie_near), proxy_phase(p, uniforms.genie_far));
        const float4 target_uv = (float4(inst.target_bounds.xy, inst.target_bounds.xy + inst.target_bounds.zw) - inst.bounds.xyxy) * inv_size.xyxy;
        const float target_near = mirror(oriented(metal::select(target_uv.zw, target_uv.xy, mirrored)).y);
        const float2 ends = metal::mix(float2(1.0F, 0.0F), float2(target_near), phases).yx;
        const float center = oriented(0.5F * (target_uv.xy + target_uv.zw)).x;
        const float scale = oriented(metal::max(inst.target_bounds.zw, float2(1.0F)) * inv_size).x;
        const Funnel_sample warped = funnel_source(float2(oriented(at).x, along(at)), ends, 0.5F, [&](const float y) -> Funnel_section {
            const float share = phases.x * (0.5F - 0.5F * metal::fast::cospi(metal::saturate(y)));
            return {metal::mix(0.5F, center, share), metal::mix(1.0F, scale, share)};
        });
        return oriented(float2(warped.point.x, mirror(warped.point.y)));
    };
    const auto blocked = [&] {
        const float2 cell = metal::min(metal::max(inst.pixel_block_size * (1.0F + p * uniforms.pixel_block_growth), in.points_per_pixel) * inv_size, 1.0F);
        return (metal::floor(uv / cell) + 0.5F) * cell;
    };
    const bool is_genie = active_mode == overlay_window_proxy_mode_genie;
    const bool warped = is_genie && p > 0.0F;
    const float2 sample_uv = warped ? funneled(uv) : active_mode == overlay_window_proxy_mode_pixelate && p > 0.0F ? blocked() : uv;
    const float2 sample_dx = warped ? metal::dfdx(sample_uv) : float2(0.0F);
    const float2 sample_dy = warped ? metal::dfdy(sample_uv) : float2(0.0F);
    const float2 proxy_local = metal::select(local, (sample_uv - 0.5F) * bounds_size, is_genie);
    const auto distance = [&](const float2 at) __attribute__((always_inline)) { return sdf_shape_distance(at, half_size, inst.corner_radii, continuous); };
    const float d = distance(proxy_local);
    const float aa = overlay_aa_width(d, in.points_per_pixel);
    const float2 gradient(metal::dfdx(d), metal::dfdy(d));
    const float screen_distance_scale = warped ? safe_div(in.points_per_pixel, metal::fast::length(gradient), 1.0F) : 1.0F;
    const half clip_mask = half(sdf_aa_fill(d, aa)) * half(p < 1.0F || !is_genie);
    const half rim_mask = is_hovered_or_selected ? half(sdf_aa_stroke(d + 0.5F * uniforms.rim_width, uniforms.rim_width, aa)) : 0.0H;

    const half simple_fade = half(1.0F - p);
    const auto threshold = [=](const float feather) { return metal::mix(-feather, 1.0F + feather, p); };
    const auto reveal = [=](const float field, const float feather) {
        const float at = threshold(feather);
        return feather > 0.0F ? half(metal::smoothstep(at - feather, at + feather, field)) : half(metal::step(at, field));
    };
    const auto grain = [&] { return sample_sequence(as_type<uint2>(int2(metal::floor(offset / metal::max(uniforms.grain_size, in.points_per_pixel)))), 0U, 0U)(0U).scalar(); };
    const auto burned = [&] {
        const float field = metal::mix(grain(), 1.0F - metal::saturate(along(uv)), uniforms.burn_directional_share);
        const float ember_width = inst.feather * uniforms.burn_ember_width;
        const half ember = ember_width > 0.0F && p > 0.0F && p < 1.0F ? half(1.0F - metal::smoothstep(0.0F, ember_width, metal::abs(field - threshold(inst.feather)))) : 0.0H;
        return half2(reveal(field, inst.feather) * simple_fade, ember);
    };
    const auto irised = [&] {
        const float soft = metal::max(inst.feather, 0.5F * in.points_per_pixel * inv_size.y);
        const float iris_max = metal::fast::length(half_size) * inv_size.y + soft;
        const float iris_r = metal::mix(iris_max, -soft, p);
        return half(1.0F - metal::smoothstep(iris_r - soft, iris_r + soft, metal::fast::length(local) * inv_size.y)) * half(p < 1.0F);
    };
    const auto peeked = [&] {
        const float peek_band = metal::max(inst.edge_peek_extent, in.points_per_pixel);
        const float2 spans = oriented(bounds_size);
        const half vignette = half(metal::smoothstep(0.0F, peek_band, (1.0F - metal::saturate(along(uv))) * spans.y));
        const half pill = half(sdf_aa_fill(metal::abs(oriented(uv).x - 0.5F) * spans.x - metal::min(spans.x * 0.15F, peek_band * 2.0F), aa));
        return half2(metal::select(metal::mix(1.0H, vignette, 0.5H), 1.0H, reduce_motion), pill * (1.0H - vignette) * 0.45H) * simple_fade;
    };
    const auto [mode_mask, accent_mask] = [&]() -> half2 {
        switch (overlay_window_proxy_mode(active_mode)) {
        case overlay_window_proxy_mode_card:
        case overlay_window_proxy_mode_pixelate:
            return half2(simple_fade, 0.0H);
        case overlay_window_proxy_mode_genie:
            return half2(half(1.0F - proxy_phase(p, float2(uniforms.genie_fade_start, 1.0F))), 0.0H);
        case overlay_window_proxy_mode_dissolve:
            return half2(reveal(grain(), inst.feather) * simple_fade, 0.0H);
        case overlay_window_proxy_mode_burn:
            return burned();
        case overlay_window_proxy_mode_wipe:
            return half2(reveal(metal::saturate(along(uv)), metal::max(inst.feather, 0.5F * in.points_per_pixel / oriented(bounds_size).y)) * half(p < 1.0F), 0.0H);
        case overlay_window_proxy_mode_circle:
            return half2(irised(), 0.0H);
        case overlay_window_proxy_mode_edge_peek:
            return peeked();
        }
    }();
    const half opacity = overlay_effective_alpha(half(metal::saturate(inst.opacity)), reduce_transparency);
    const bool visible = mode_mask > 0.0H && opacity > 0.0H;
    const auto proxy_fill = [&] {
        constexpr metal::sampler linear(metal::filter::linear, metal::address::clamp_to_edge);
        const float2 extent = float2(texture_extent(proxy_texture));
        const float2 inset = metal::min(0.5F / extent, 0.5F * inst.uv_bounds.zw);
        const auto captured = [&](const float2 at) {
            const float2 atlas_uv = inst.uv_bounds.xy + metal::clamp(at * inst.uv_bounds.zw, inset, inst.uv_bounds.zw - inset);
            return proxy_texture.sample(linear, atlas_uv, metal::level(0.0F));
        };
        const half blend = half(p * (2.0F - p));
        const auto pixelated = [&] { return blend == 0.0H ? captured(uv) : blend == 1.0H ? captured(sample_uv) : metal::mix(captured(uv), captured(sample_uv), blend); };
        const auto antialiased = [&] {
            const float2 texels = inst.uv_bounds.zw * extent;
            const float2 width(metal::fast::length(sample_dx * texels), metal::fast::length(sample_dy * texels));
            const float2 share = 0.25F * (1.0F - 1.0F / metal::max(width, 1.0F));
            const float2 dx = sample_dx * share.x;
            const float2 dy = sample_dy * share.y;
            const auto row = [&](const float2 at) { return width.x > 1.0F ? metal::mix(captured(at - dx), captured(at + dx), 0.5H) : captured(at); };
            return width.y > 1.0F ? metal::mix(row(sample_uv - dy), row(sample_uv + dy), 0.5H) : row(sample_uv);
        };
        return active_mode == overlay_window_proxy_mode_pixelate ? pixelated() : warped ? antialiased() : captured(sample_uv);
    };
    const half hdr = metal::select(1.0H, half(1.0F + uniforms.hdr_boost), active_mode == overlay_window_proxy_mode_burn);
    const half4 accent = premultiply(half4(uniforms.burn_color) * half4(half3(hdr), 1.0H), accent_mask);
    const half4 proxy_premul = clip_mask * blend_normal_premul(window_proxy_uses_texture && clip_mask > 0.0H && visible ? proxy_fill() * mode_mask : half4(0.0H), accent);

    const half4 rim_premul = premultiply(half4(uniforms.rim_color), rim_mask * mode_mask);
    const bool shadowed = uniforms.shadow_color.a > 0.0F && clip_mask < 1.0H && visible;
    const auto shadow = [&] {
        const float2 shifted = uv - uniforms.shadow_offset * inv_size;
        const float2 sample = warped ? funneled(shifted) : shifted;
        return overlay_shadow(distance((sample - 0.5F) * bounds_size) * screen_distance_scale, uniforms.shadow_feather);
    };
    const half shadow_mask = shadowed ? shadow() * (1.0H - clip_mask) * mode_mask : 0.0H;
    const half4 shadow_premul = premultiply(half4(uniforms.shadow_color), shadow_mask);
    return opacity * blend_normal_premul(blend_normal_premul(shadow_premul, proxy_premul), rim_premul);
}
