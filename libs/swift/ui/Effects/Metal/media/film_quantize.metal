#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "graphics/effects/effects.h"
#include "graphics/imaging/finish/dither.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/primitives.h"
#include "surface.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant uint16_t ascii_glyph_bitmaps[8] = {0x0000U, 0x2000U, 0x2020U, 0x00F0U, 0x0707U, 0x2772U, 0xFAFAU, 0xFFFFU};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto cell_center(const float2 cell, const float size) -> float2 { return (metal::floor(cell) + 0.5F) * size; }

// --- [MEDIA]

[[stitchable]] half4 photographic_film_grain(const float2 position, const half4 color, const float4, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    return map_straight(color, [&](const half3 rgb) {
        const auto [amount, grain_size, chromatic] = uniforms.params0.xyz;
        const int frame = int(uniforms.seed + uint(uniforms.time * 24.0F));
        const int4 cells = int4(metal::floor(position.xyxy / (grain_size * float4(1.0F, 1.0F, 2.2F, 2.2F))));
        const float4 noise = 0.65F * normal_draws(int4(cells.xy, 0, frame), 11U) + 0.35F * normal_draws(int4(cells.zw, 0, frame), 29U);
        const float response = 1.0F - 0.45F * metal::abs(2.0F * float(rec709_luma(rgb)) - 1.0F);
        return metal::saturate(float3(rgb) + metal::mix(float3(noise.x), noise.yzw, chromatic) * (0.25F * amount * response));
    });
}

[[stitchable]] half4 film_damage_flicker(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const auto [weave, flicker, scratches] = uniforms.params0.xyz;
    const uint frame = uint(uniforms.time * 18.0F) + uniforms.seed;
    const float3 jolt = unit_draws(pcg(uint3(frame, 19U, 73U))) - 0.5F;
    const half4 color = swiftui_sample_clamped(layer, position + jolt.xz * (weave * float2(1.0F, 0.5F)), bounds);
    const float column = swiftui_normalized_uv(position, bounds).x * 160.0F;
    const bool scratched = cell_draws(float2(column, float(frame / 6U)), 9U).x > 1.0F - scratches * 0.04F;
    const float scratch = scratched ? 1.0F - metal::smoothstep(0.0F, 0.35F, metal::abs(metal::fract(column) - 0.5F)) : 0.0F;
    return swiftui_contains(position, bounds) ? clamp_premultiplied(half4(color.rgb * half(1.0F + jolt.y * flicker) + half(0.4F * scratch) * color.a, color.a)) : half4(0.0H);
}

[[stitchable]] half4 crt_raster_phosphor(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float curvature = uniforms.params0.x;
    const float scanline = uniforms.params0.y;
    const float mask = uniforms.params0.z;
    const float lines = uniforms.params0.w;
    const float2 centered = swiftui_normalized_uv(position, bounds) * 2.0F - 1.0F;
    const float2 uv = 0.5F + 0.5F * centered * (1.0F + curvature * (centered * centered).yx);
    const auto lit = [&] {
        const half4 color = swiftui_sample_clamped(layer, bounds.xy + uv * bounds.zw, bounds);
        const float beam = 1.0F - scanline * (0.5F + 0.5F * metal::cospi(2.0F * metal::fract(uv.y * lines) - 1.0F));
        const float3 triad = metal::select(float3(0.85F), float3(1.15F), uint(metal::floor(position.x)) % 3U == uint3(0U, 1U, 2U));
        return clamp_premultiplied(half4(color.rgb * half3(metal::mix(1.0F, triad, mask) * beam), color.a));
    };
    return metal::all(uv == metal::saturate(uv)) ? lit() : half4(0.0H);
}

[[stitchable]] half4 analog_vhs_static(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const auto [tracking, chroma_bleed, snow] = uniforms.params0.xyz;
    const auto tap = tapped(layer, position, bounds);
    const float row = swiftui_normalized_uv(position, bounds).y;
    const float tick = uniforms.time * 60.0F;
    const float tear = 18.0F * metal::smoothstep(0.92F, 1.0F, row) + 6.0F * (ign_dither(float2(position.y, tick)) - 0.5F);
    const float shift = 0.4F * metal::sin(row * 14.0F + uniforms.time * 7.0F) + tracking * tear;
    const half4 luma = tap(float2(shift, 0.0F));
    const half3 chroma = tap(float2(shift + chroma_bleed, 0.0F)).rgb;
    const float speck = cell_draws(position, uint(tick) + uniforms.seed).x > 0.96F ? snow : 0.0F;
    return clamp_premultiplied(half4(rec709_luma(luma.rgb) + chroma - rec709_luma(chroma) + half(speck) * luma.a, luma.a));
}

[[stitchable]] half4 digital_block_glitch(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const auto [block, displacement, density] = uniforms.params0.xyz;
    const float3 draw = cell_draws(position / block, uint(uniforms.time * 12.0F) + uniforms.seed);
    const float shift = draw.x > 1.0F - density ? (2.0F * draw.y - 1.0F) * displacement : 0.0F;
    const auto tap = [&](const float lean) { return swiftui_sample_clamped(layer, position + float2(shift * lean, 0.0F), bounds); };
    const half4 red = tap(1.3F);
    const half4 green = tap(1.0F);
    const half4 blue = tap(0.7F);
    return swiftui_contains(position, bounds) ? half4(red.r, green.g, blue.b, metal::max3(red.a, green.a, blue.a)) : half4(0.0H);
}

[[stitchable]] half4 jpeg_codec_degrade(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float quality = uniforms.params0.x;
    const auto block_center = [&](const float block) { return bounds.xy + cell_center((position - bounds.xy) / block, block); };
    const half4 source = swiftui_sample_inside(layer, position, bounds);
    return map_straight(source, [&](const half3) {
        const half3 rgb = unpremultiply(swiftui_sample_clamped(layer, metal::mix(block_center(8.0F), position, quality), bounds)).rgb;
        const half3 chroma = unpremultiply(swiftui_sample_clamped(layer, block_center(16.0F), bounds)).rgb;
        const float4 steps = metal::mix(4.0F, 64.0F, quality) * float4(1.0F, 0.5F, 0.5F, 0.5F);
        const float4 quantized = metal::round(float4(half4(rec709_luma(rgb), chroma - rec709_luma(chroma))) * steps) / steps;
        return metal::saturate(quantized.x + quantized.yzw);
    });
}

// --- [SCREENS]

[[stitchable]] half4 dither_quantize(const float2 position, const half4 color, const float4, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    return map_straight(color, [&](const half3 rgb) {
        const auto [levels, spread] = uniforms.params0.xy;
        const uint2 cell = as_type<uint2>(int2(metal::floor(position)));
        const float threshold = uniforms.mode == 0U ? bayer_threshold(cell) : uniforms.mode == 1U ? ign_dither(position) : cell_draws(position, uniforms.seed).x;
        const float steps = metal::max(1.0F, levels - 1.0F);
        return uniform_coded(float4(float3(rgb), 1.0F), steps, float3((threshold - 0.5F) * spread * steps / (steps + 1.0F))).rgb;
    });
}

[[stitchable]] half4 halftone_screen(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size, const half4 arg_secondary) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 secondary = unpremultiply(float4(arg_secondary));
    const auto [pitch, angle] = uniforms.params0.xy;
    const metal::float2x2 turn = rotation(angle);
    const float2 cell = turn * (position - bounds.xy) / pitch;
    const half4 color = swiftui_sample_clamped(layer, bounds.xy + cell_center(cell, pitch) * turn, bounds);
    const float feather = metal::clamp(swiftui_pixel_width(position) / pitch, 0.02F, 0.25F);
    const float radius = 0.92F * metal::sqrt(1.0F - metal::saturate(float(rec709_luma(unpremultiply(color).rgb))));
    const float paper = metal::smoothstep(radius - feather, radius + feather, 2.0F * metal::length(metal::fract(cell) - 0.5F));
    return swiftui_contains(position, bounds) ? half4(metal::mix(color.rgb, premultiply(half4(secondary), color.a).rgb, half(paper)), color.a) : half4(0.0H);
}

[[stitchable]] half4 mosaic_pixelate(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const auto [block, bevel] = uniforms.params0.xy;
    const float2 cell = (position - bounds.xy) / block;
    const half4 color = swiftui_sample_clamped(layer, bounds.xy + cell_center(cell, block), bounds);
    const float2 edge = 2.0F * metal::abs(metal::fract(cell) - 0.5F);
    return swiftui_contains(position, bounds) ? half4(color.rgb * half(1.0F - 0.25F * bevel * metal::smoothstep(0.78F, 0.98F, metal::max(edge.x, edge.y))), color.a) : half4(0.0H);
}

[[stitchable]] half4 ascii_glyph_mosaic(
    const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary, const half4 arg_secondary) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    const float4 secondary = unpremultiply(float4(arg_secondary));
    const float pitch = uniforms.params0.x;
    const float2 cell = (position - bounds.xy) / pitch;
    const half4 color = swiftui_sample_clamped(layer, bounds.xy + cell_center(cell, pitch), bounds);
    const uint level = metal::min(uint(metal::saturate(float(rec709_luma(unpremultiply(color).rgb))) * 8.0F), 7U);
    const uint2 dot = uint2(metal::fract(cell) * 4.0F);
    const bool inked = ((ascii_glyph_bitmaps[level] >> (dot.y * 4U + dot.x)) & 1U) != 0U;
    const half4 tint = half4(metal::saturate(primary));
    return !swiftui_contains(position, bounds) ? half4(0.0H) : inked ? half4(metal::mix(color.rgb, tint.rgb * color.a, tint.a), color.a) : premultiply(half4(metal::saturate(secondary)), color.a);
}
