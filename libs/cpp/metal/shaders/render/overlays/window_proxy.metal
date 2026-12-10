#include <metal_stdlib>

#include "metal/shaders/shared/msl/blend.h"
#include "metal/shaders/shared/msl/color.h"
#include "metal/shaders/shared/msl/overlay.h"
#include "metal/shaders/shared/msl/sdf.h"
#include "overlay_shader_types.h"

#pragma METAL fp math_mode(fast)
#pragma METAL fp contract(on)

// --- [CONSTANTS] -----------------------------------------------------------------------

constant uint window_proxy_mode [[function_constant(0)]];

namespace {

constexpr metal::sampler linear_zero(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_zero);

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] auto window_proxy_vertex(const uint vertex_id [[vertex_id]],
                                    const uint instance_id [[instance_id]],
                                    constant rasm_window_proxy_uniforms& uniforms [[buffer(0)]],
                                    const device rasm_window_proxy_instance* const instances [[buffer(1)]]) -> Overlay_instance_vertex_out {
    const float2 uv = overlay_quad_uv(vertex_id);
    const rasm_window_proxy_instance inst = instances[instance_id];
    const uint active_mode = is_function_constant_defined(window_proxy_mode) ? window_proxy_mode : uint(uniforms.mode);
    const bool use_union = active_mode == rasm_window_proxy_mode_genie;
    const float2 min_pt = metal::select(inst.bounds.xy, metal::min(inst.bounds.xy, inst.target_bounds.xy), use_union);
    const float2 max_pt = metal::select(inst.bounds.xy + inst.bounds.zw, metal::max(inst.bounds.xy + inst.bounds.zw, inst.target_bounds.xy + inst.target_bounds.zw), use_union);
    const float shadow_extent =
        metal::select(0.0F,
                      metal::max(uniforms.shadow_feather, 0.5F) * overlay_glow_sigma_extent + metal::max(metal::abs(uniforms.shadow_offset.x), metal::abs(uniforms.shadow_offset.y)),
                      uniforms.shadow_color.a > 0.0F);
    const float pad = metal::max(inst.shadow_pad, shadow_extent) + uniforms.rim_width + 2.0F;
    const float2 pixel = metal::mix(min_pt - pad, max_pt + pad, uv);
    return Overlay_instance_vertex_out{
        overlay_to_ndc(pixel, uniforms.viewport.inv_size),
        pixel,
        instance_id,
        uniforms.viewport.inv_pixel_scale,
    };
}

[[fragment]] auto window_proxy_fragment(const Overlay_instance_vertex_out in [[stage_in]],
                                        metal::texture2d<half, metal::access::sample> proxy_texture [[texture(0)]],
                                        constant rasm_window_proxy_uniforms& uniforms [[buffer(0)]],
                                        const device rasm_window_proxy_instance* const instances [[buffer(1)]]) -> half4 {
    const rasm_window_proxy_instance inst = instances[in.instance_index];
    const bool reduce_motion = ((inst.flags | uniforms.flags) & rasm_window_proxy_flags_reduce_motion) != 0U;
    const bool reduce_transparency = ((inst.flags | uniforms.flags) & rasm_window_proxy_flags_reduce_transparency) != 0U;
    const bool continuous = ((inst.flags | uniforms.flags) & rasm_window_proxy_flags_continuous_corners) != 0U;
    const bool is_hovered_or_selected = (inst.flags & (rasm_window_proxy_flags_hovered | rasm_window_proxy_flags_selected)) != 0U;
    const uint active_mode = is_function_constant_defined(window_proxy_mode) ? window_proxy_mode : uint(uniforms.mode);

    const float p = metal::saturate(inst.progress);
    const float2 bounds_size = metal::max(inst.bounds.zw, float2(1.0F));
    const float2 inv_size = 1.0F / bounds_size;
    const float2 half_size = 0.5F * bounds_size;
    const float2 offset = in.pixel - inst.bounds.xy;
    const float2 local = offset - half_size;
    const float2 uv = offset * inv_size;

    const bool horizontal = inst.edge == rasm_edge_direction_left || inst.edge == rasm_edge_direction_right;
    const bool mirrored = inst.edge == rasm_edge_direction_top || inst.edge == rasm_edge_direction_left;
    const auto oriented = [=](const float2 v) { return metal::select(v, v.yx, horizontal); };
    const auto mirror = [=](const float t) { return metal::select(t, 1.0F - t, mirrored); };
    const float across = oriented(uv).x;
    const float along = mirror(oriented(uv).y);

    const float3 genie_phase = metal::smoothstep(float3(0.0F, 0.35F, 0.85F), float3(0.55F, 1.0F, 1.0F), float3(p));
    const auto genie = [=] {
        const float4 target_uv = (float4(inst.target_bounds.xy, inst.target_bounds.xy + inst.target_bounds.zw) - inst.bounds.xyxy) * inv_size.xyxy;
        const float target_near = mirror(oriented(metal::select(target_uv.zw, target_uv.xy, mirrored)).y);
        const float2 ends = metal::mix(float2(1.0F, 0.0F), float2(target_near), genie_phase.xy);
        const float warped_along = (along - ends.y) / metal::max(ends.x - ends.y, 1e-4F);
        const float funnel = 0.5F - 0.5F * metal::fast::cospi(metal::saturate(warped_along));
        const float center = oriented(0.5F * (target_uv.xy + target_uv.zw)).x;
        const float scale = oriented(metal::max(inst.target_bounds.zw, float2(1.0F)) * inv_size).x;
        const float warped_across = center + (across - center) / metal::max(metal::mix(1.0F, scale, funnel * genie_phase.x), 1e-3F);
        return oriented(float2(warped_across, mirror(warped_along)));
    };

    const float2 cell = metal::min(metal::max(inst.pixel_block_size * (1.0F + p * 8.0F), 1.0F) * inv_size, 1.0F);
    const float2 pixel_uv = (metal::floor(uv / cell) + 0.5F) * cell;

    const bool is_genie = active_mode == rasm_window_proxy_mode_genie && !reduce_motion;
    const bool is_pixelate = active_mode == rasm_window_proxy_mode_pixelate && !reduce_motion;
    const float2 sample_uv = is_genie ? genie() : metal::select(uv, pixel_uv, is_pixelate);
    const float2 atlas_uv = inst.uv_bounds.xy + metal::saturate(sample_uv) * inst.uv_bounds.zw;
    const half4 sampled = proxy_texture.sample(linear_zero, atlas_uv);

    const float2 proxy_local = metal::select(local, (sample_uv - 0.5F) * bounds_size, is_genie);
    const auto distance = [&](const float2 at) { return sdf_shape_distance(at, half_size, inst.corner_radii, continuous); };
    const float d = distance(proxy_local);
    const float aa = overlay_aa_width(d, in.inv_pixel_scale);
    const half clip_mask = half(sdf_aa_fill(d, aa)) * half(p < 1.0F || !is_genie);
    const half rim_mask = half(sdf_aa_stroke(d + 0.5F * uniforms.rim_width, uniforms.rim_width, aa)) * half(is_hovered_or_selected);

    const float noise = ign_dither(in.position.xy);
    const float soft = metal::max(inst.feather, 0.05F);
    const float thresh = metal::mix(-soft, 1.0F + soft, p);
    const auto reveal = [=](const float field) { return half(metal::smoothstep(thresh - soft, thresh + soft, field)); };
    const half simple_fade = half(1.0F - p);
    const half dissolve_mask = reveal(noise) * simple_fade;

    const float clamped_along = metal::saturate(along);
    const float burn_field = noise * 0.65F + (1.0F - clamped_along) * 0.35F;
    const half burn_mask = reveal(burn_field) * simple_fade;
    const float ember_half_w = soft * metal::max(uniforms.burn_ember_width, 1e-3F);
    const float2 ember_edges = metal::smoothstep(float2(thresh - ember_half_w, thresh), float2(thresh, thresh + ember_half_w), float2(burn_field));
    const half ember_band = half(ember_edges.x * (1.0F - ember_edges.y)) * half(p > 0.0F && p < 1.0F);

    const half wipe_mask = reveal(clamped_along) * half(p < 1.0F);

    const float iris_dist = metal::fast::length(local) * inv_size.y;
    const float iris_max = metal::fast::length(half_size) * inv_size.y + soft;
    const float iris_r = metal::mix(iris_max, -soft, p);
    const half circle_mask = half(1.0F - metal::smoothstep(iris_r - soft, iris_r + soft, iris_dist)) * half(p < 1.0F);

    const float peek_band = metal::max(inst.edge_peek_extent, 1.0F);
    const float2 spans = oriented(bounds_size);
    const float peek_dist = (1.0F - clamped_along) * spans.y;
    const half peek_vignette = half(metal::smoothstep(0.0F, peek_band, peek_dist));
    const half peek_pill = half(sdf_aa_fill(metal::abs(across - 0.5F) * spans.x - metal::min(spans.x * 0.15F, peek_band * 2.0F), aa)) * (1.0H - peek_vignette);

    const half4 lower_modes = half4(simple_fade, half(1.0F - genie_phase.z), dissolve_mask, burn_mask);
    const half4 upper_modes = half4(wipe_mask, simple_fade, circle_mask, metal::mix(1.0H, peek_vignette, 0.5H) * simple_fade);
    const half mode_mask = metal::select(lower_modes, upper_modes, bool4(active_mode > 3U))[active_mode & 3U];
    const half opacity = overlay_effective_alpha(half(metal::saturate(inst.opacity)), reduce_transparency);
    const half active_mask = metal::select(mode_mask, simple_fade, reduce_motion) * opacity;

    const half4 base_proxy = sampled * clip_mask * active_mask;
    const half4 ember_premul = premul_safe(half4(half3(uniforms.burn_color.rgb) * half(1.0F + uniforms.hdr_boost), half(uniforms.burn_color.a)),
                                           ember_band * clip_mask * opacity * half(active_mode == rasm_window_proxy_mode_burn && !reduce_motion));
    const half4 pill_premul = premul_safe(half4(uniforms.burn_color), peek_pill * 0.45H * clip_mask * simple_fade * opacity * half(active_mode == rasm_window_proxy_mode_edge_peek));
    const half4 proxy_premul = blend_normal_premul(base_proxy, blend_normal_premul(ember_premul, pill_premul));

    const half4 rim_premul = premul_safe(half4(uniforms.rim_color), rim_mask * active_mask);
    const bool shadowed = uniforms.shadow_color.a > 0.0F && clip_mask < 1.0H && active_mask > 0.0H;
    const half shadow_mask = shadowed ? half(sdf_analytic_shadow(distance(proxy_local - uniforms.shadow_offset), uniforms.shadow_feather)) * (1.0H - clip_mask) * active_mask : 0.0H;
    const half4 shadow_premul = premul_safe(half4(uniforms.shadow_color), shadow_mask);
    return blend_normal_premul(blend_normal_premul(shadow_premul, proxy_premul), rim_premul);
}
