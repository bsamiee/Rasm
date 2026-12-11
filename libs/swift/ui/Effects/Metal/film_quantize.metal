#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "effects.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/primitives.h"
#include "surface.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant uint16_t ascii_glyph_bitmaps[8] = {
    0x0000U,
    0x2000U,
    0x2020U,
    0x00F0U,
    0x0707U,
    0x2772U,
    0xFAFAU,
    0xFFFFU,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto cell_center(const float2 cell, const float size) -> float2 { return (metal::floor(cell) + 0.5F) * size; }

}

[[stitchable]] half4 photographic_film_grain(const float2 position, const half4 current_color, const float4, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    return map_straight(current_color, [&](const half3 straight) {
        const rasm_effect_uniforms uniforms = load_uniforms<rasm_effect_uniforms>(ptr, size);
        const int frame_seed = int(uniforms.seed + uint(uniforms.time * 24.0F));
        const int4 cells = int4(metal::floor(position.xyxy / (metal::max(uniforms.params0.y, 1.0F) * float4(1.0F, 1.0F, 2.2F, 2.2F))));
        const float4 noise = 0.65F * normal_draws(int4(cells.xy, 0, frame_seed), 11U) + 0.35F * normal_draws(int4(cells.zw, 0, frame_seed), 29U);
        const float3 linear = float3(straight);
        const float response = 1.0F - metal::abs(2.0F * metal::dot(linear, color_rec709_luma) - 1.0F) * 0.45F;
        const float3 grain = metal::mix(float3(noise.x), noise.yzw, metal::saturate(uniforms.params0.z)) * (metal::clamp(uniforms.params0.x, 0.0F, 0.5F) * response * 0.25F);
        return metal::saturate(half3(linear + grain));
    });
}

[[stitchable]] half4 film_damage_flicker(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const rasm_effect_uniforms uniforms = load_uniforms<rasm_effect_uniforms>(ptr, size);
    const auto [weave, flicker, scratches] = uniforms.params0.xyz;
    const uint frame = uint(uniforms.time * 18.0F) + uniforms.seed;
    const float3 jolt = unit_draws(pcg(uint3(frame, 19U, 73U))) - 0.5F;
    const half4 sampled = swiftui_sample_clamped(layer, position + jolt.xz * (weave * float2(1.0F, 0.5F)), bounds);
    const float column = swiftui_normalized_uv(position, bounds).x * 160.0F;
    const bool scratched = unit_draws(pcg(uint3(uint(metal::floor(column)), frame / 6U, 9U))).x > 1.0F - scratches * 0.04F;
    const float scratch = metal::select(0.0F, metal::smoothstep(0.35F, 0.0F, metal::abs(metal::fract(column) - 0.5F)), scratched);
    return half4(metal::clamp(sampled.rgb * half(1.0F + jolt.y * flicker) + half(scratch * 0.4F) * sampled.a, 0.0H, sampled.a), sampled.a);
}

[[stitchable]] half4 crt_raster_phosphor(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const rasm_effect_uniforms uniforms = load_uniforms<rasm_effect_uniforms>(ptr, size);
    const float2 centered = swiftui_normalized_uv(position, bounds) * 2.0F - 1.0F;
    const float2 mapped_uv = centered * (1.0F + metal::clamp(uniforms.params0.x, 0.0F, 0.5F) * (centered * centered).yx) * 0.5F + 0.5F;
    const auto lit = [&] {
        const auto [scanline_strength, mask_strength] = metal::saturate(uniforms.params0.yz);
        const half4 sample = swiftui_sample_clamped(layer, bounds.xy + mapped_uv * bounds.zw, bounds);
        const float scan = 1.0F - scanline_strength * (0.5F - 0.5F * metal::fast::cospi(mapped_uv.y * metal::max(uniforms.params0.w, 60.0F) * 2.0F));
        const float3 triad = metal::select(float3(0.85F), float3(1.15F), uint3(uint(metal::floor(position.x)) % 3U) == uint3(0U, 1U, 2U));
        return half4(metal::clamp(sample.rgb * half3(metal::mix(float3(1.0F), triad, mask_strength) * scan), 0.0H, sample.a), sample.a);
    };
    return metal::any(mapped_uv < 0.0F || mapped_uv > 1.0F) ? half4(0.0H) : lit();
}

[[stitchable]] half4 analog_vhs_static(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const rasm_effect_uniforms uniforms = load_uniforms<rasm_effect_uniforms>(ptr, size);
    const float tracking = uniforms.params0.x;
    const auto [chroma_bleed, snow_amount] = metal::clamp(uniforms.params0.yz, 0.0F, float2(16.0F, 1.0F));
    const float row = swiftui_normalized_uv(position, bounds).y;
    const float tick = uniforms.time * 60.0F;
    const float head_switch = metal::smoothstep(0.92F, 1.0F, row) * tracking * 18.0F;
    const float jitter_x = (metal::fast::sin(row * 14.0F + uniforms.time * 7.0F) * 0.4F + head_switch) + (ign_dither(float2(position.y, tick)) - 0.5F) * tracking * 6.0F;
    const half4 y_sample = swiftui_sample_clamped(layer, position + float2(jitter_x, 0.0F), bounds);
    const half4 c_sample = swiftui_sample_clamped(layer, position + float2(jitter_x + chroma_bleed, 0.0F), bounds);
    const half3 chroma = c_sample.rgb - rec709_luma(c_sample.rgb);
    const float snow = metal::select(0.0F, snow_amount, unit_draws(pcg(uint3(uint2(position), uint(tick) + uniforms.seed))).x > 0.96F);
    return half4(metal::clamp(rec709_luma(y_sample.rgb) + chroma + half(snow) * y_sample.a, 0.0H, y_sample.a), y_sample.a);
}

[[stitchable]] half4 digital_block_glitch(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const rasm_effect_uniforms uniforms = load_uniforms<rasm_effect_uniforms>(ptr, size);
    const uint time_tick = uint(uniforms.time * 12.0F);
    const int2 block = int2(metal::floor(position / metal::max(uniforms.params0.x, 4.0F)));
    const float2 draw = unit_draws(pcg(uint3(as_type<uint2>(block), time_tick + uniforms.seed))).xy;
    const float shift = metal::select(0.0F, (draw.y - 0.5F) * 2.0F * uniforms.params0.y, draw.x > 1.0F - metal::saturate(uniforms.params0.z));
    const auto tap = [&](const float lean) { return swiftui_sample_clamped(layer, position + float2(shift * lean, 0.0F), bounds); };
    const half4 red = tap(1.3F);
    const half4 green = tap(1.0F);
    const half4 blue = tap(0.7F);
    return half4(red.r, green.g, blue.b, metal::max3(red.a, green.a, blue.a));
}

[[stitchable]] half4 jpeg_codec_degrade(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const rasm_effect_uniforms uniforms = load_uniforms<rasm_effect_uniforms>(ptr, size);
    const float quality = metal::clamp(uniforms.params0.x, 0.05F, 1.0F);
    const auto block_center = [&](const float block) { return bounds.xy + cell_center((position - bounds.xy) / block, block); };
    const half4 luma_tap = swiftui_sample_clamped(layer, metal::mix(position, block_center(8.0F), 1.0F - quality), bounds);
    return map_straight(luma_tap, [&](const half3 straight) {
        const half3 chroma = unpremultiply(swiftui_sample_clamped(layer, block_center(16.0F), bounds)).rgb;
        const float4 scale = metal::mix(4.0F, 64.0F, quality) * float4(1.0F, 0.5F, 0.5F, 0.5F);
        const half4 quantized = half4(metal::round(float4(float(rec709_luma(straight)), float3(chroma - rec709_luma(chroma))) * scale) / scale);
        return metal::saturate(quantized.x + quantized.yzw);
    });
}

[[stitchable]] half4 dither_quantize(const float2 position, const half4 current_color, const float4, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    return map_straight(current_color, [&](const half3 straight) {
        const rasm_effect_uniforms uniforms = load_uniforms<rasm_effect_uniforms>(ptr, size);
        const float levels = metal::max(uniforms.params0.x, 2.0F);
        const uint2 cell = uint2(metal::floor(position)) & 3U;
        const uint flip = cell.x ^ cell.y;
        const uint bayer = ((flip & 1U) << 3U) | ((cell.y & 1U) << 2U) | (flip & 2U) | (cell.y >> 1U);
        const float noise = (uniforms.mode == 0U ? float(bayer) / 16.0F : uniforms.mode == 1U ? ign_dither(position) : unit_draws(pcg(uint3(uint2(position), uniforms.seed))).x) - 0.5F;
        const float steps = levels - 1.0F;
        return half3(metal::floor(metal::saturate(float3(straight) + noise * (metal::clamp(uniforms.params0.y, 0.0F, 2.0F) / levels)) * steps + 0.5F) / steps);
    });
}

[[stitchable]] half4 halftone_screen(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const rasm_effect_uniforms uniforms = load_uniforms<rasm_effect_uniforms>(ptr, size);
    const float pitch = metal::max(uniforms.params0.x, 3.0F);
    const float2 axis = float2(metal::cos(uniforms.params0.y), metal::sin(uniforms.params0.y));
    const metal::float2x2 turn = metal::float2x2(axis, float2(-axis.y, axis.x));
    const float2 rot = turn * (position - bounds.xy) / pitch;
    const half4 sample = swiftui_sample_clamped(layer, bounds.xy + cell_center(rot, pitch) * turn, bounds);
    const float aa_w = metal::clamp(swiftui_pixel_width(position) / pitch, 0.02F, 0.25F);
    const float dot_radius = metal::fast::sqrt(metal::saturate(float(rec709_luma(unpremultiply(sample).rgb)))) * 0.92F;
    const float coverage = metal::smoothstep(dot_radius + aa_w, dot_radius - aa_w, metal::fast::length(metal::fract(rot) - 0.5F) * 2.0F);
    return half4(metal::mix(premultiply(half4(uniforms.secondary), sample.a).rgb, sample.rgb, half(coverage)), sample.a);
}

[[stitchable]] half4 mosaic_pixelate(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const rasm_effect_uniforms uniforms = load_uniforms<rasm_effect_uniforms>(ptr, size);
    const float block = metal::max(uniforms.params0.x, 1.0F);
    const float bevel = metal::saturate(uniforms.params0.y);
    const float2 cell = (position - bounds.xy) / block;
    const half4 sample = swiftui_sample_clamped(layer, bounds.xy + cell_center(cell, block), bounds);
    const float2 edge = metal::abs(metal::fract(cell) - 0.5F) * 2.0F;
    return bevel > 0.01F ? half4(sample.rgb * half(1.0F - bevel * 0.25F * metal::smoothstep(0.78F, 0.98F, metal::max(edge.x, edge.y))), sample.a) : sample;
}

[[stitchable]] half4 ascii_glyph_mosaic(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const rasm_effect_uniforms uniforms = load_uniforms<rasm_effect_uniforms>(ptr, size);
    const float cell_size = metal::max(uniforms.params0.x, 6.0F);
    const float2 cell = (position - bounds.xy) / cell_size;
    const half4 sample = swiftui_sample_clamped(layer, bounds.xy + cell_center(cell, cell_size), bounds);
    const uint level = metal::min(uint(metal::saturate(float(rec709_luma(unpremultiply(sample).rgb))) * 8.0F), 7U);
    const uint2 sub = metal::min(uint2(metal::fract(cell) * 4.0F), uint2(3U));
    const bool ink = ((ascii_glyph_bitmaps[level] >> (sub.y * 4U + sub.x)) & 1U) != 0U;
    const half4 fg = half4(metal::mix(sample.rgb, half3(metal::saturate(uniforms.primary.rgb)) * sample.a, half(metal::saturate(uniforms.primary.a))), sample.a);
    const half4 bg = premultiply(half4(metal::saturate(uniforms.secondary)), sample.a);
    return metal::select(bg, fg, bool4(ink));
}
