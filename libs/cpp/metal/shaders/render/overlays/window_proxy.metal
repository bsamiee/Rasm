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
    const float2 pixel = (min_pt - pad) + uv * ((max_pt - min_pt) + 2.0F * pad);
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
    const float2 half_size = 0.5F * bounds_size;
    const float2 center = inst.bounds.xy + half_size;
    const float2 local = in.pixel - center;
    const float2 uv = safe_div(in.pixel - inst.bounds.xy, bounds_size);

    const bool is_horizontal = inst.edge == rasm_edge_direction_left || inst.edge == rasm_edge_direction_right;
    const float along = metal::select(
        metal::select(metal::select(uv.y, 1.0F - uv.y, inst.edge == rasm_edge_direction_top), 1.0F - uv.x, inst.edge == rasm_edge_direction_left), uv.x, inst.edge == rasm_edge_direction_right);
    const float across = metal::select(uv.x, uv.y, is_horizontal);

    const float2 target_min_uv = safe_div(inst.target_bounds.xy - inst.bounds.xy, bounds_size);
    const float2 target_max_uv = safe_div(inst.target_bounds.xy + inst.target_bounds.zw - inst.bounds.xy, bounds_size);
    const float target_near_along =
        metal::select(metal::select(metal::select(target_max_uv.y, 1.0F - target_min_uv.y, inst.edge == rasm_edge_direction_top), 1.0F - target_min_uv.x, inst.edge == rasm_edge_direction_left),
                      target_max_uv.x,
                      inst.edge == rasm_edge_direction_right);
    const float2 target_center_uv = safe_div(inst.target_bounds.xy + 0.5F * inst.target_bounds.zw - inst.bounds.xy, bounds_size);
    const float2 target_scale_uv = safe_div(metal::max(inst.target_bounds.zw, float2(1.0F)), bounds_size);
    const float t_center = metal::select(target_center_uv.x, target_center_uv.y, is_horizontal);
    const float t_scale = metal::select(target_scale_uv.x, target_scale_uv.y, is_horizontal);

    const float phase1 = metal::smoothstep(0.0F, 0.55F, p);
    const float phase2 = metal::smoothstep(0.35F, 1.0F, p);
    const float cur_near = metal::mix(1.0F, target_near_along, phase1);
    const float cur_far = metal::mix(0.0F, target_near_along, phase2);
    const float span_along = metal::max(cur_near - cur_far, 1e-4F);
    const float warped_along = (along - cur_far) / span_along;
    const float funnel_curve = 0.5F - 0.5F * metal::cospi(metal::saturate(warped_along));
    const float target_width = metal::mix(1.0F, metal::mix(t_scale, 1.0F, 1.0F - funnel_curve), phase1);
    const float warped_across = t_center + (across - t_center) / metal::max(target_width, 1e-3F);

    const float2 genie_uv = metal::select(metal::select(metal::select(float2(warped_across, warped_along), float2(warped_across, 1.0F - warped_along), inst.edge == rasm_edge_direction_top),
                                                        float2(1.0F - warped_along, warped_across),
                                                        inst.edge == rasm_edge_direction_left),
                                          float2(warped_along, warped_across),
                                          inst.edge == rasm_edge_direction_right);

    const float2 block_count = metal::max(bounds_size / metal::max(inst.pixel_block_size * (1.0F + p * 8.0F), 1.0F), float2(1.0F));
    const float2 pixel_uv = (metal::floor(uv * block_count) + 0.5F) / block_count;

    const bool is_genie = active_mode == rasm_window_proxy_mode_genie && !reduce_motion;
    const bool is_pixelate = active_mode == rasm_window_proxy_mode_pixelate && !reduce_motion;
    const float2 sample_uv = metal::select(metal::select(uv, genie_uv, is_genie), pixel_uv, is_pixelate);
    const float2 atlas_uv = inst.uv_bounds.xy + metal::saturate(sample_uv) * inst.uv_bounds.zw;
    const half4 sampled = proxy_texture.sample(linear_zero, atlas_uv);

    const float2 proxy_local = metal::select(local, (sample_uv - 0.5F) * bounds_size, is_genie);
    const float d = sdf_shape_distance(proxy_local, half_size, inst.corner_radii, continuous);
    const float aa = overlay_aa_width(d, in.inv_pixel_scale);
    const half clip_mask = half(sdf_aa_fill(d, aa)) * half(p < 1.0F || !is_genie);

    const float shadow_d = sdf_shape_distance(proxy_local - uniforms.shadow_offset, half_size, inst.corner_radii, continuous);
    const half shadow_mask = half(sdf_analytic_shadow(shadow_d, uniforms.shadow_feather)) * half(uniforms.shadow_color.a > 0.0F);
    const half rim_mask = half(sdf_aa_stroke(d + 0.5F * uniforms.rim_width, uniforms.rim_width, aa)) * half(is_hovered_or_selected && uniforms.rim_width > 0.0F);

    const float noise = ign_dither(in.position.xy);
    const float soft = metal::max(inst.feather, 0.05F);
    const float thresh = metal::mix(-soft, 1.0F + soft, p);
    const half dissolve_mask = half(metal::smoothstep(thresh - soft, thresh + soft, noise)) * half(1.0F - p);

    const float clamped_along = metal::saturate(along);
    const float burn_field = noise * 0.65F + (1.0F - clamped_along) * 0.35F;
    const half burn_mask = half(metal::smoothstep(thresh - soft, thresh + soft, burn_field)) * half(1.0F - p);
    const float ember_half_w = soft * metal::max(uniforms.burn_ember_width, 1e-3F);
    const half ember_band = half(metal::smoothstep(thresh - ember_half_w, thresh, burn_field) * (1.0F - metal::smoothstep(thresh, thresh + ember_half_w, burn_field))) * half(p > 0.0F && p < 1.0F);

    const half wipe_mask = half(metal::smoothstep(thresh - soft, thresh + soft, clamped_along)) * half(p < 1.0F);

    const float aspect = bounds_size.x / bounds_size.y;
    const float iris_dist = metal::length((uv - 0.5F) * float2(aspect, 1.0F));
    const float iris_max = 0.5F * metal::length(float2(aspect, 1.0F)) + soft;
    const float iris_r = metal::mix(iris_max, -soft, p);
    const half circle_mask = half(1.0F - metal::smoothstep(iris_r - soft, iris_r + soft, iris_dist)) * half(p < 1.0F);

    const float peek_band = metal::max(inst.edge_peek_extent, 1.0F);
    const float along_span = metal::select(bounds_size.y, bounds_size.x, is_horizontal);
    const float across_span = metal::select(bounds_size.x, bounds_size.y, is_horizontal);
    const float peek_dist = (1.0F - clamped_along) * along_span;
    const half peek_vignette = half(metal::smoothstep(0.0F, peek_band, peek_dist));
    const half peek_pill = half(sdf_aa_fill(metal::abs(across - 0.5F) * across_span - metal::min(across_span * 0.15F, peek_band * 2.0F), aa)) * (1.0H - peek_vignette);

    const half simple_fade = half(1.0F - p);
    const half genie_fade = half(1.0F - metal::smoothstep(0.85F, 1.0F, p));
    const half mode_mask = metal::select(metal::select(metal::select(metal::select(metal::select(metal::select(simple_fade, genie_fade, active_mode == rasm_window_proxy_mode_genie),
                                                                                                 dissolve_mask,
                                                                                                 active_mode == rasm_window_proxy_mode_dissolve),
                                                                                   burn_mask,
                                                                                   active_mode == rasm_window_proxy_mode_burn),
                                                                     wipe_mask,
                                                                     active_mode == rasm_window_proxy_mode_wipe),
                                                       circle_mask,
                                                       active_mode == rasm_window_proxy_mode_circle),
                                         metal::mix(1.0H, peek_vignette, 0.5H) * simple_fade,
                                         active_mode == rasm_window_proxy_mode_edge_peek);
    const half opacity = overlay_effective_alpha(half(metal::saturate(inst.opacity)), reduce_transparency);
    const half active_mask = metal::select(mode_mask, simple_fade, reduce_motion) * opacity;

    const half4 base_proxy = half4(sampled.rgb * clip_mask * active_mask, sampled.a * clip_mask * active_mask);
    const half4 ember_premul = premul_masked(half4(half3(uniforms.burn_color.rgb) * half(1.0F + uniforms.hdr_boost), half(uniforms.burn_color.a)),
                                             ember_band * clip_mask * opacity * half(active_mode == rasm_window_proxy_mode_burn && !reduce_motion));
    const half4 pill_premul = premul_masked(half4(uniforms.burn_color), peek_pill * 0.45H * clip_mask * simple_fade * opacity * half(active_mode == rasm_window_proxy_mode_edge_peek));
    const half4 proxy_premul = blend_normal_premul(base_proxy, blend_normal_premul(ember_premul, pill_premul));

    const half4 rim_premul = premul_masked(half4(uniforms.rim_color), rim_mask * active_mask);
    const half4 shadow_premul = premul_masked(half4(uniforms.shadow_color), shadow_mask * (1.0H - clip_mask) * active_mask);
    return blend_normal_premul(blend_normal_premul(shadow_premul, proxy_premul), rim_premul);
}
