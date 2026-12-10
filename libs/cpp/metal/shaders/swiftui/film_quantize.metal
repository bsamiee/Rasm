#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "metal/shaders/shared/fields.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/msl/color.h"
#include "metal/shaders/shared/msl/math.h"
#include "metal/shaders/shared/msl/swiftui.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr constant float bayer_4x4[16] = {
    0.0F / 16.0F,
    8.0F / 16.0F,
    2.0F / 16.0F,
    10.0F / 16.0F,
    12.0F / 16.0F,
    4.0F / 16.0F,
    14.0F / 16.0F,
    6.0F / 16.0F,
    3.0F / 16.0F,
    11.0F / 16.0F,
    1.0F / 16.0F,
    9.0F / 16.0F,
    15.0F / 16.0F,
    7.0F / 16.0F,
    13.0F / 16.0F,
    5.0F / 16.0F,
};

constexpr constant float3 crt_triad_masks[3] = {
    float3(1.15F, 0.85F, 0.85F),
    float3(0.85F, 1.15F, 0.85F),
    float3(0.85F, 0.85F, 1.15F),
};

} // namespace

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto ascii_glyph_ink(const uint level, const float dx, const float dy) -> bool {
    switch (level) {
    case 1U:
        return dx < 0.6F && dy < 0.6F;
    case 2U:
        return dx < 0.6F || dy < 0.6F;
    case 3U:
        return dx > 0.6F || dy > 0.6F || (dx < 0.6F && dy < 0.6F);
    case 4U:
        return true;
    default:
        return false;
    }
}

} // namespace

[[stitchable]] half4 photographic_film_grain(const float2 position, const half4 current_color, const float4, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    if (current_color.a < 1e-4H) {
        return current_color;
    }
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float amount = metal::clamp(uniforms.params0.x, 0.0F, 0.5F);
    const float grain_size = metal::max(uniforms.params0.y, 1.0F);
    const float chromatic = metal::saturate(uniforms.params0.z);
    const uint frame_seed = uniforms.seed + uint(uniforms.time * 24.0F);
    const int2 fine_cell = int2(metal::floor(position / grain_size));
    const int2 coarse_cell = int2(metal::floor(position / (grain_size * 2.2F)));
    const float4 n_fine = normal_draws(int4(fine_cell, 0, int(frame_seed)), 11U);
    const float4 n_coarse = normal_draws(int4(coarse_cell, 0, int(frame_seed)), 29U);
    const float3 straight = float3(current_color.rgb / current_color.a);
    const float luma = metal::dot(straight, color_rec709_luma);
    const float response = 1.0F - metal::abs(2.0F * luma - 1.0F) * 0.45F;
    const float3 mono = float3(0.65F * n_fine.x + 0.35F * n_coarse.x);
    const float3 chroma = 0.65F * n_fine.yzw + 0.35F * n_coarse.yzw;
    const float3 grain = metal::mix(mono, chroma, chromatic) * (amount * response * 0.25F);
    return half4(metal::saturate(half3(straight + grain)) * current_color.a, current_color.a);
}

[[stitchable]] half4 film_damage_flicker(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const uint frame = uint(uniforms.time * 18.0F) + uniforms.seed;
    const float4 frame_rand = unit_draws(uint4(pcg3d(uint3(frame, 19U, 73U)), frame));
    const float weave = (frame_rand.x - 0.5F) * uniforms.params0.x;
    const float flicker = 1.0F + (frame_rand.y - 0.5F) * uniforms.params0.y;
    const half4 sampled = swiftui_sample_clamped(layer, position + float2(weave, (frame_rand.z - 0.5F) * uniforms.params0.x * 0.5F), bounds);

    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float scratch_col = metal::floor(uv.x * 160.0F);
    const float scratch_rnd = unit_draws(pcg3d(uint3(uint(scratch_col), frame / 6U, 9U))).x;
    const float scratch = scratch_rnd > (1.0F - uniforms.params0.z * 0.04F) ? metal::smoothstep(0.35F, 0.0F, metal::abs(metal::fract(uv.x * 160.0F) - 0.5F)) : 0.0F;
    return half4(metal::saturate(sampled.rgb * half(flicker) + half3(half(scratch * 0.4F)) * sampled.a), sampled.a);
}

[[stitchable]] half4 crt_raster_phosphor(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float curvature = metal::clamp(uniforms.params0.x, 0.0F, 0.5F);
    const float scanline_strength = metal::saturate(uniforms.params0.y);
    const float mask_strength = metal::saturate(uniforms.params0.z);
    const float scanline_count = metal::max(uniforms.params0.w, 60.0F);

    const float2 centered = uv * 2.0F - 1.0F;
    const float2 curved = centered * (1.0F + curvature * float2(centered.y * centered.y, centered.x * centered.x));
    const float2 mapped_uv = curved * 0.5F + 0.5F;
    if (metal::any(mapped_uv < 0.0F || mapped_uv > 1.0F)) {
        return half4(0.0H);
    }
    const half4 sample = swiftui_sample_clamped(layer, bounds.xy + mapped_uv * bounds.zw, bounds);
    const float scan = 1.0F - scanline_strength * (0.5F - 0.5F * metal::cos(mapped_uv.y * scanline_count * math_tau));
    const uint triad = uint(metal::floor(position.x)) % 3U;
    const float3 phosphor = metal::mix(float3(1.0F), crt_triad_masks[triad], mask_strength);
    return half4(sample.rgb * half3(phosphor * scan), sample.a);
}

[[stitchable]] half4 analog_vhs_static(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float tracking = uniforms.params0.x;
    const float chroma_bleed = metal::clamp(uniforms.params0.y, 0.0F, 16.0F);
    const float snow_amount = metal::saturate(uniforms.params0.z);
    const float head_switch = metal::smoothstep(0.92F, 1.0F, uv.y) * tracking * 18.0F;
    const float band = metal::sin(uv.y * 14.0F + uniforms.time * 7.0F);
    const float jitter_x = (band * 0.4F + head_switch) + (ign_dither(float2(position.y, uniforms.time * 60.0F)) - 0.5F) * tracking * 6.0F;

    const half4 y_sample = swiftui_sample_clamped(layer, position + float2(jitter_x, 0.0F), bounds);
    const half4 c_sample = swiftui_sample_clamped(layer, position + float2(jitter_x + chroma_bleed, 0.0F), bounds);
    const half luma_y = swiftui_luma(y_sample.rgb);
    const half3 chroma = c_sample.rgb - swiftui_luma(c_sample.rgb);
    const uint3 rnd = pcg3d(uint3(uint(position.x), uint(position.y), uint(uniforms.time * 60.0F) + uniforms.seed));
    const float snow = unit_draws(rnd).x > 0.96F ? snow_amount : 0.0F;
    return half4(metal::saturate(half3(luma_y) + chroma + half3(half(snow)) * y_sample.a), y_sample.a);
}

[[stitchable]] half4 digital_block_glitch(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float block_size = metal::max(uniforms.params0.x, 4.0F);
    const float amount = uniforms.params0.y;
    const float threshold = metal::clamp(uniforms.params0.z, 0.0F, 1.0F);
    const uint time_tick = uint(uniforms.time * 12.0F);
    const int2 block = int2(metal::floor(position / block_size));
    const float4 draw = unit_draws(uint4(pcg3d(uint3(uint(block.x), uint(block.y), time_tick + uniforms.seed)), time_tick));
    const float active = draw.x > (1.0F - threshold) ? 1.0F : 0.0F;
    const float shift = (draw.y - 0.5F) * 2.0F * amount * active;
    const half4 r = swiftui_sample_clamped(layer, position + float2(shift * 1.3F, 0.0F), bounds);
    const half4 g = swiftui_sample_clamped(layer, position + float2(shift, 0.0F), bounds);
    const half4 b = swiftui_sample_clamped(layer, position + float2(shift * 0.7F, 0.0F), bounds);
    return half4(r.r, g.g, b.b, g.a);
}

[[stitchable]] half4 jpeg_codec_degrade(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float quality = metal::clamp(uniforms.params0.x, 0.05F, 1.0F);
    const float block = 8.0F;
    const float2 cell_origin = metal::floor((position - bounds.xy) / block) * block + bounds.xy;
    const float2 chroma_pos = metal::floor((position - bounds.xy) / 16.0F) * 16.0F + bounds.xy + 8.0F;
    const half4 luma_tap = swiftui_sample_clamped(layer, metal::mix(position, cell_origin + 4.0F, 1.0F - quality), bounds);
    if (luma_tap.a < 1e-4H) {
        return luma_tap;
    }
    const half4 chroma_tap = swiftui_sample_clamped(layer, chroma_pos, bounds);
    const half3 luma_straight = luma_tap.rgb / luma_tap.a;
    const half3 chroma_straight = swiftui_unpremul(chroma_tap).rgb;
    const half y = swiftui_luma(luma_straight);
    const half3 c = chroma_straight - swiftui_luma(chroma_straight);
    const float levels = metal::mix(4.0F, 64.0F, quality);
    const half qy = half(metal::round(float(y) * levels) / levels);
    const half3 qc = half3(metal::round(float3(c) * (levels * 0.5F)) / (levels * 0.5F));
    return half4(metal::saturate(half3(qy) + qc) * luma_tap.a, luma_tap.a);
}

[[stitchable]] half4 dither_quantize(const float2 position, const half4 current_color, const float4, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    if (current_color.a < 1e-4H) {
        return current_color;
    }
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float levels = metal::max(uniforms.params0.x, 2.0F);
    const float spread = metal::clamp(uniforms.params0.y, 0.0F, 2.0F);
    const uint x4 = uint(metal::floor(position.x)) & 3U;
    const uint y4 = uint(metal::floor(position.y)) & 3U;
    const float noise = uniforms.mode == 0U   ? bayer_4x4[y4 * 4U + x4] - 0.5F
                        : uniforms.mode == 1U ? ign_dither(position) - 0.5F
                                              : unit_draws(pcg3d(uint3(uint(position.x), uint(position.y), uniforms.seed))).x - 0.5F;
    const float3 straight = float3(current_color.rgb / current_color.a);
    const float3 quantized = metal::floor(metal::saturate(straight + noise * (spread / levels)) * (levels - 1.0F) + 0.5F) / (levels - 1.0F);
    return half4(half3(quantized) * current_color.a, current_color.a);
}

[[stitchable]] half4 halftone_screen(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float pitch = metal::max(uniforms.params0.x, 3.0F);
    const float angle = uniforms.params0.y;
    const float aa_w = metal::clamp(swiftui_pixel_width(position) / pitch, 0.02F, 0.25F);
    float cs = 0.0F;
    const float sn = metal::sincos(angle, cs);
    const float2 local = position - bounds.xy;
    const float2 rot = float2(local.x * cs - local.y * sn, local.x * sn + local.y * cs) / pitch;
    const float2 cell_center = (metal::floor(rot) + 0.5F) * pitch;
    const float2 world_center = bounds.xy + float2(cell_center.x * cs + cell_center.y * sn, -cell_center.x * sn + cell_center.y * cs);
    const half4 sample = swiftui_sample_clamped(layer, world_center, bounds);
    const float luma = float(swiftui_luma(swiftui_unpremul(sample).rgb));
    const float dist = metal::length(metal::fract(rot) - 0.5F) * 2.0F;
    const float dot_radius = metal::sqrt(metal::saturate(luma)) * 0.92F;
    const float coverage = metal::smoothstep(dot_radius + aa_w, dot_radius - aa_w, dist);
    const half3 paper_premul = half3(uniforms.secondary.rgb) * half(uniforms.secondary.a) * sample.a;
    const half3 dot_rgb = metal::mix(paper_premul, sample.rgb, half(coverage));
    return half4(dot_rgb, sample.a);
}

[[stitchable]] half4 mosaic_pixelate(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float block = metal::max(uniforms.params0.x, 1.0F);
    const float bevel = metal::saturate(uniforms.params0.y);
    const float2 local = (position - bounds.xy) / block;
    const float2 snapped = (metal::floor(local) + 0.5F) * block + bounds.xy;
    const half4 sample = swiftui_sample_clamped(layer, snapped, bounds);
    if (bevel <= 0.01F) {
        return sample;
    }
    const float2 f = metal::abs(metal::fract(local) - 0.5F) * 2.0F;
    const float edge = 1.0F - bevel * 0.25F * metal::smoothstep(0.78F, 0.98F, metal::max(f.x, f.y));
    return half4(sample.rgb * half(edge), sample.a);
}

[[stitchable]] half4 ascii_glyph_mosaic(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float cell_size = metal::max(uniforms.params0.x, 6.0F);
    const float2 cell_coord = (position - bounds.xy) / cell_size;
    const float2 snapped = (metal::floor(cell_coord) + 0.5F) * cell_size + bounds.xy;
    const half4 sample = swiftui_sample_clamped(layer, snapped, bounds);
    const float luma = float(swiftui_luma(swiftui_unpremul(sample).rgb));
    const float2 sub = metal::floor(metal::fract(cell_coord) * 4.0F);
    const uint glyph_level = uint(metal::clamp(metal::floor(luma * 5.0F), 0.0F, 4.0F));
    const float dx = metal::abs(sub.x - 1.5F);
    const float dy = metal::abs(sub.y - 1.5F);
    const bool ink = ascii_glyph_ink(glyph_level, dx, dy);
    const half3 fg = metal::mix(sample.rgb, half3(uniforms.primary.rgb) * sample.a, half(uniforms.primary.a));
    const half3 bg = half3(uniforms.secondary.rgb) * half(uniforms.secondary.a) * sample.a;
    return half4(ink ? fg : bg, sample.a);
}
