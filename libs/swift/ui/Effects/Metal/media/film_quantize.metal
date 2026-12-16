#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/media.h"
#include "graphics/imaging/finish/dither.h"
#include "graphics/imaging/finish/jpeg.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Threshold : uint { bayer, gradient, white };

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant uint16_t ascii_glyph_bitmaps[8] = {0x0000U, 0x2000U, 0x2020U, 0x00F0U, 0x0707U, 0x2772U, 0xFAFAU, 0xFFFFU};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto cell_center(const float2 cell, const float size) -> float2 { return (metal::floor(cell) + 0.5F) * size; }

// --- [FILM]

struct Film_grain {
    shader_film_grain record;

    auto operator()(const Site at) const -> half4 {
        return map_straight(at.color, [&](const half3 rgb) {
            const int4 cells = int4(metal::floor(at.position.xyxy / (record.size * float4(1.0F, 1.0F, 2.2F, 2.2F))));
            const float4 noise = 0.65F * normal_draws(int4(cells.xy, 0, int(record.frame)), 11U) + 0.35F * normal_draws(int4(cells.zw, 0, int(record.frame)), 29U);
            const float response = 1.0F - 0.45F * metal::abs(2.0F * float(rec709_luma(rgb)) - 1.0F);
            return metal::saturate(float3(rgb) + metal::mix(float3(noise.x), noise.yzw, record.chromatic) * (0.25F * record.amount * response));
        });
    }
};

struct Film_damage {
    shader_film_damage record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const float3 jolt = unit_draws(pcg(uint3(record.frame, 19U, 73U))) - 0.5F;
        const half4 color = at.clamped(site.position + jolt.xz * (record.weave * float2(1.0F, 0.5F)));
        const float column = site.uv().x * 160.0F;
        const bool scratched = cell_draws(float2(column, float(record.frame / 6U)), 9U).x > 1.0F - record.scratches * 0.04F;
        const float scratch = scratched ? 1.0F - metal::smoothstep(0.0F, 0.35F, metal::abs(metal::fract(column) - 0.5F)) : 0.0F;
        return swiftui_contains(site.position, site.bounds) ? clamp_premultiplied(half4(color.rgb * half(1.0F + jolt.y * record.flicker) + half(0.4F * scratch) * color.a, color.a)) : half4(0.0H);
    }
};

// --- [SIGNALS]

struct Phosphor {
    shader_phosphor record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const float2 centered = site.uv() * 2.0F - 1.0F;
        const float2 uv = 0.5F + 0.5F * centered * (1.0F + record.curvature * (centered * centered).yx);
        const auto lit = [&] {
            const half4 color = at.clamped(site.bounds.xy + uv * site.bounds.zw);
            const float beam = 1.0F - record.scanline * (0.5F + 0.5F * metal::cospi(2.0F * metal::fract(uv.y * record.lines) - 1.0F));
            const float3 triad = metal::select(float3(0.85F), float3(1.15F), uint(metal::floor(site.position.x)) % 3U == uint3(0U, 1U, 2U));
            return clamp_premultiplied(half4(color.rgb * half3(metal::mix(1.0F, triad, record.mask) * beam), color.a));
        };
        return metal::all(uv == metal::saturate(uv)) ? lit() : half4(0.0H);
    }
};

struct Tape_static {
    shader_tape_static record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const float row = site.uv().y;
        const float tear = 18.0F * metal::smoothstep(0.92F, 1.0F, row) + 6.0F * (ign_dither(float2(site.position.y, record.tick)) - 0.5F);
        const float shift = 0.4F * metal::sin(row * 14.0F + record.sway) + record.tracking * tear;
        const half4 luma = at.tap(float2(shift, 0.0F));
        const half3 chroma = at.tap(float2(shift + record.bleed, 0.0F)).rgb;
        const float speck = cell_draws(site.position, uint(record.tick) + record.seed).x > 0.96F ? record.snow : 0.0F;
        return clamp_premultiplied(half4(rec709_luma(luma.rgb) + chroma - rec709_luma(chroma) + half(speck) * luma.a, luma.a));
    }
};

struct Block_glitch {
    shader_block_glitch record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const float3 draw = cell_draws(site.position / record.block, record.frame);
        const float shift = draw.x > 1.0F - record.density ? (2.0F * draw.y - 1.0F) * record.displacement : 0.0F;
        const auto tap = [&](const float lean) { return at.clamped(site.position + float2(shift * lean, 0.0F)); };
        const auto split = [&] {
            const half4 red = tap(1.3F);
            const half4 green = tap(1.0F);
            const half4 blue = tap(0.7F);
            return half4(red.r, green.g, blue.b, metal::max3(red.a, green.a, blue.a));
        };
        return !swiftui_contains(site.position, site.bounds) ? half4(0.0H) : shift != 0.0F ? split() : at.center();
    }
};

struct Jpeg {
    shader_jpeg record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const bool linear = !transferred(site.encoding);
        const auto coded = [&](const float2 point) {
            const float3 straight = metal::saturate(unpremultiply(float4(at.clamped(site.bounds.xy + point))).rgb);
            return jpeg_ycbcr((linear ? srgb_encoded(straight) : straight) * 255.0F);
        };
        const uint2 pixel = uint2(metal::max(site.position - site.bounds.xy, 0.0F));
        const float2 block = float2(pixel & ~(jpeg_side - 1U));
        const float2 coarse = float2(pixel & ~(2U * jpeg_side - 1U));
        return map_straight(at.center(), [&](const half3) {
            const float luma = jpeg_block_value<float>([&](const uint2 tap) { return coded(block + float2(tap) + 0.5F).x - 128.0F; }, record.quality, 0U, pixel % jpeg_side) + 128.0F;
            const float2 chroma = jpeg_block_value<float2>([&](const uint2 tap) { return coded(coarse + 2.0F * float2(tap) + 1.0F).yz - 128.0F; }, record.quality, 1U, pixel / 2U % jpeg_side) + 128.0F;
            const float3 rgb = metal::saturate(jpeg_rgb(float3(metal::clamp(luma, 0.0F, 255.0F), metal::clamp(chroma, 0.0F, 255.0F))) / 255.0F);
            return linear ? srgb_decoded(rgb) : rgb;
        });
    }
};

// --- [SCREENS]

template <Threshold Mode>
struct Dither {
    shader_dither record;

    auto threshold(const float2 position) const -> float {
        switch (Mode) {
        case Threshold::bayer:
            return bayer_threshold(as_type<uint2>(int2(metal::floor(position))));
        case Threshold::gradient:
            return ign_dither(position);
        case Threshold::white:
            return cell_draws(position, record.seed).x;
        }
    }

    auto operator()(const Site at) const -> half4 {
        return map_straight(at.color, [&](const half3 rgb) {
            const float steps = metal::max(1.0F, record.levels - 1.0F);
            return uniform_coded(float4(float3(rgb), 1.0F), steps, float3((threshold(at.position) - 0.5F) * record.spread * steps / (steps + 1.0F))).rgb;
        });
    }
};

struct Halftone_screen {
    shader_halftone record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const metal::float2x2 turn = rotation(record.angle);
        const float2 cell = turn * (site.position - site.bounds.xy) / record.pitch;
        const half4 color = at.clamped(site.bounds.xy + cell_center(cell, record.pitch) * turn);
        const float feather = metal::clamp(site.pixel / record.pitch, 0.02F, 0.25F);
        const float radius = 0.92F * metal::sqrt(1.0F - metal::saturate(float(straight_luma(color))));
        const float paper = metal::smoothstep(radius - feather, radius + feather, 2.0F * metal::length(metal::fract(cell) - 0.5F));
        return swiftui_contains(site.position, site.bounds) ? half4(metal::mix(color.rgb, site.colors[0].rgb * color.a, half(paper)), color.a) : half4(0.0H);
    }
};

struct Mosaic {
    shader_mosaic record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const float2 cell = (site.position - site.bounds.xy) / record.block;
        const half4 color = at.clamped(site.bounds.xy + cell_center(cell, record.block));
        const float2 edge = 2.0F * metal::abs(metal::fract(cell) - 0.5F);
        const half shade = half(1.0F - 0.25F * record.bevel * metal::smoothstep(0.78F, 0.98F, metal::max(edge.x, edge.y)));
        return swiftui_contains(site.position, site.bounds) ? half4(color.rgb * shade, color.a) : half4(0.0H);
    }
};

struct Glyph_mosaic {
    shader_glyph_mosaic record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const float2 cell = (site.position - site.bounds.xy) / record.pitch;
        const half4 color = at.clamped(site.bounds.xy + cell_center(cell, record.pitch));
        const uint level = metal::min(uint(metal::saturate(float(straight_luma(color))) * 8.0F), 7U);
        const uint2 dot = uint2(metal::fract(cell) * 4.0F);
        const bool inked = ((ascii_glyph_bitmaps[level] >> (dot.y * 4U + dot.x)) & 1U) != 0U;
        const half4 tint = clamp_premultiplied(site.colors[0]);
        return !swiftui_contains(site.position, site.bounds) ? half4(0.0H) : inked ? half4(color.rgb * (1.0H - tint.a) + tint.rgb * color.a, color.a) : clamp_premultiplied(site.colors[1]) * color.a;
    }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

INSTANTIATE_EFFECT("film_grain", color_effect, Film_grain);
INSTANTIATE_EFFECT("film_damage", layer_effect, Film_damage);
INSTANTIATE_EFFECT("phosphor", layer_effect, Phosphor);
INSTANTIATE_EFFECT("tape_static", layer_effect, Tape_static);
INSTANTIATE_EFFECT("block_glitch", layer_effect, Block_glitch);
INSTANTIATE_EFFECT("jpeg_blocks", layer_effect, Jpeg);
INSTANTIATE_EFFECT("dither_bayer", color_effect, Dither<Threshold::bayer>);
INSTANTIATE_EFFECT("dither_gradient", color_effect, Dither<Threshold::gradient>);
INSTANTIATE_EFFECT("dither_white", color_effect, Dither<Threshold::white>);
INSTANTIATE_EFFECT("halftone_screen", layer_effect, Halftone_screen);
INSTANTIATE_EFFECT("mosaic", layer_effect, Mosaic);
INSTANTIATE_EFFECT("glyph_mosaic", layer_effect, Glyph_mosaic);

// --- [TEXTURES]

INSTANTIATE_KERNEL("image_film_grain", image_effect, Film_grain);
INSTANTIATE_KERNEL("image_film_damage", image_effect, Film_damage);
INSTANTIATE_KERNEL("image_phosphor", image_effect, Phosphor);
INSTANTIATE_KERNEL("image_tape_static", image_effect, Tape_static);
INSTANTIATE_KERNEL("image_block_glitch", image_effect, Block_glitch);
INSTANTIATE_KERNEL("image_jpeg_blocks", image_effect, Jpeg);
INSTANTIATE_KERNEL("image_dither_bayer", image_effect, Dither<Threshold::bayer>);
INSTANTIATE_KERNEL("image_dither_gradient", image_effect, Dither<Threshold::gradient>);
INSTANTIATE_KERNEL("image_dither_white", image_effect, Dither<Threshold::white>);
INSTANTIATE_KERNEL("image_halftone_screen", image_effect, Halftone_screen);
INSTANTIATE_KERNEL("image_mosaic", image_effect, Mosaic);
INSTANTIATE_KERNEL("image_glyph_mosaic", image_effect, Glyph_mosaic);
