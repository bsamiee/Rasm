#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/media.h"
#include "graphics/imaging/finish/dither.h"
#include "graphics/imaging/finish/glitch.h"
#include "graphics/imaging/finish/grain.h"
#include "graphics/imaging/finish/jpeg.h"
#include "graphics/imaging/procedural/cells.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Threshold : uint { bayer, gradient, white, blue };

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto media_extent(const Site at) -> uint2 { return uint2(metal::max(metal::round(at.extent() / at.pixel), 1.0F)); }

static inline auto media_pixel(const float2 uv, const uint2 extent) -> uint2 { return metal::min(uint2(metal::saturate(uv) * float2(extent)), extent - 1U); }

// --- [FILM]

struct Film_grain {
    Grain_parameters record;

    auto operator()(const Site at) const -> half4 {
        const uint2 extent = media_extent(at);
        return at.shown(film_grain(at.linear(at.color), media_pixel(at.uv(), extent), extent, record));
    }
};

struct Film_damage {
    shader_film_damage record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const uint2 extent = media_extent(site);
        const float2 position = site.position + float2(record.weave);
        const uint2 pixel = media_pixel(swiftui_normalized_uv(position, site.bounds), extent);
        const float4 color = site.linear(at.clamped(position));
        const float4 scratched = film_damage(color, pixel, float2(extent), record.marks, [&](const Spot_parameters spot, const uint index, const float2 offset) {
            const shader_scatter placement = index == 0U ? record.specks : index == 1U ? record.dirt : record.blotches;
            const auto read = scatter_reader(placement, site.place(), [&](const float2 sample) { return at.clamped(sample); });
            return spots(spot, placement.elements, offset, float2(extent), read);
        });
        return site.shown(record.flutter.depth > 0.0F ? flicker(scratched, record.flutter) : scratched);
    }
};

// --- [SIGNALS]

struct Phosphor {
    shader_phosphor record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const float2 centered = site.uv() * 2.0F - 1.0F;
        const float2 uv = 0.5F + 0.5F * centered * (1.0F + record.curvature * metal::length_squared(centered));
        const auto lit = [&] {
            const uint2 extent = media_extent(site);
            const float4 color = site.linear(at.clamped(site.bounds.xy + uv * site.bounds.zw));
            return site.shown(raster_applied(color, media_pixel(uv, extent), extent, record.raster));
        };
        return metal::all(uv == metal::saturate(uv)) ? lit() : half4(0.0H);
    }
};

struct Tape_static {
    shader_tape_static record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const uint2 extent = media_extent(site);
        const uint2 pixel = media_pixel(site.uv(), extent);
        const uint row = scanline(pixel.y, record.snow.lines, extent.y);
        const float jitter = 2.0F * unit_draws(int4(0, int(row), 0, 0), seeded(record.snow.seed)).x - 1.0F;
        const float bottom = 1.0F - site.uv().y;
        const float head = record.head_switch > 0.0F ? metal::saturate(1.0F - bottom / record.head_switch) : 0.0F;
        const float shift = record.weave + record.tracking * jitter + head * record.head_switch * metal::min(site.extent().x, site.extent().y);
        const auto tap = [&](const float x) { return unpremultiply(float4(at.clamped(site.position + float2(shift + x, 0.0F)))); };
        const float4 center = tap(0.0F);
        const float3 blurred = record.bleed > 0.0F ? 0.5F * center.rgb + 0.25F * (tap(-record.bleed).rgb + tap(record.bleed).rgb) : center.rgb;
        const auto signal = [&](const float3 color) { return jpeg_ycbcr((transferred(site.encoding) ? color : srgb_encoded(color)) * 255.0F) / 255.0F; };
        const float3 ycc(signal(center.rgb).x, signal(blurred).yz);
        const float4 held = metal::any(float2(record.noise.level) > 0.0F) ? video_noise_applied(float4(ycc, center.a), pixel, extent, record.noise) : float4(ycc, center.a);
        const float3 rgb = jpeg_rgb(held.rgb * 255.0F) / 255.0F;
        const float3 stored = transferred(site.encoding) ? rgb : srgb_decoded(rgb);
        const Snow_parameters snow{
            .density =
                {.coverage = record.snow.density.coverage,
                    .value = record.density.least < 1.0F ? varied(
                                                               record.density, site.place(), [&] { return at.center(); })
                                                         : record.density.value,
                    .least = record.snow.density.least},
            .lines = record.snow.lines,
            .length = record.snow.length,
            .amount = record.snow.amount,
            .hum = record.snow.hum,
            .hum_phase = record.snow.hum_phase,
            .luma = record.snow.luma,
            .seed = record.snow.seed,
            .start = record.snow.start
        };
        return half4(snow_applied(premultiply(float4(stored, center.a)), pixel, extent, snow));
    }
};

struct Block_glitch {
    shader_block_glitch record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const float2 point = site.centered() / metal::min(site.extent().x, site.extent().y) / float2(record.aspect, 1.0F);
        const auto read = scatter_reader(record.blocks, site.place(), [&](const float2 sample) { return at.clamped(sample); });
        const float4 block = glitch_block(record.blocks.elements, point, read);
        const float shift = (2.0F * block.x - 1.0F) * record.displacement * block.z;
        const auto tap = [&](const float lean) { return at.clamped(site.position + float2(shift * lean, 0.0F)); };
        const auto split = [&] {
            const half4 red = tap(record.split.x);
            const half4 green = tap(1.0F);
            const half4 blue = tap(record.split.y);
            return half4(red.r, green.g, blue.b, metal::max3(red.a, green.a, blue.a));
        };
        const half4 color = shift != 0.0F ? split() : at.center();
        const auto mangled = [&] {
            const float4 straight = unpremultiply(float4(color));
            const float3 signal = jpeg_ycbcr(straight.rgb * 255.0F) / 255.0F - float3(0.0F, 128.0F / 255.0F, 128.0F / 255.0F);
            const Glitch_corruption settings{record.blocks.elements, record.aspect, record.corruption, record.corruption, record.stops};
            const float4 changed = glitch_bent(float4(signal, straight.a), block, settings);
            return half4(premultiply(float4(jpeg_rgb(changed.rgb * 255.0F + float3(0.0F, 128.0F, 128.0F)) / 255.0F, changed.a)));
        };
        return record.corruption > 0.0F && block.z > 0.0F ? mangled() : color;
    }
};

struct Jpeg {
    Jpeg_parameters record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const bool linear = !transferred(site.encoding);
        const uint4 layout = jpeg_layout(record.color);
        const uint2 pixel = media_pixel(site.uv(), media_extent(site));
        const auto coded = [&](const uint2 point, const uint2 stride) {
            const float2 offset = (float2(point * stride) + 0.5F * float2(stride)) * site.pixel;
            const float3 straight = metal::saturate(unpremultiply(float4(at.clamped(site.bounds.xy + offset))).rgb);
            return jpeg_encoded(layout, linear ? srgb_encoded(straight) : straight);
        };
        const auto plane = [&](const uint channel) {
            const uint2 step = uint2(1U) << jpeg_shift(layout, channel);
            const uint2 coordinate = pixel / step;
            const uint2 block = coordinate & ~(jpeg_side - 1U);
            const uint table = uint(layout.w != 0U && (channel == 1U || channel == 2U));
            const float signal = jpeg_block_value<float>([&](const uint2 tap) { return coded(block + tap, step)[channel] - 128.0F; }, record.quality, table, coordinate % jpeg_side) + 128.0F;
            return metal::clamp(signal, 0.0F, 255.0F);
        };
        const auto decoded = [&] {
            const float first = plane(0U);
            const float3 channels = layout.z == 1U ? float3(first) : float3(first, plane(1U), plane(2U));
            return jpeg_decoded(layout, float4(channels, layout.z == 4U ? plane(3U) : 0.0F)) / 255.0F;
        };
        return record.generations > 0 ? map_straight(at.center(),
                                            [&](const half3) {
                                                const float3 rgb = decoded();
                                                return linear ? srgb_decoded(rgb) : rgb;
                                            })
                                      : at.center();
    }
};

// --- [SCREENS]

template <Threshold Mode>
struct Dither {
    shader_dither record;

    auto threshold(const float2 position, const metal::texture2d<half> map) const -> float3 {
        const float2 shifted = position + float2(pcg(uint3(record.seed, 0U, 0U)).xy & 255U);
        switch (Mode) {
        case Threshold::bayer:
            return float3(bayer_threshold(as_type<uint2>(int2(metal::floor(shifted)))));
        case Threshold::gradient:
            return float3(ign_dither(shifted));
        case Threshold::white:
            return cell_draws(position, record.seed);
        case Threshold::blue:
            return float3(map.read(uint2(shifted) % uint2(map.get_width(), map.get_height())).rgb);
        }
    }

    auto operator()(const Site at) const -> half4 {
        return map_straight(at.color, [&](const half3 rgb) {
            const float steps = metal::max(1.0F, record.levels - 1.0F);
            const float3 code = metal::saturate(float3(rgb)) * steps;
            const float3 sample = threshold(metal::floor((at.position - at.bounds.xy) / at.pixel), at.image);
            return uniform_coded(float4(float3(rgb), 1.0F), steps, record.spread * triangular(sample, code, steps)).rgb;
        });
    }
};

struct Halftone_screen {
    Halftone_plates record;

    auto operator()(const Site at) const -> half4 {
        const float4 source = at.linear(at.color);
        const float4 straight = unpremultiply(source);
        const float3 ink = unpremultiply(at.linear(at.colors[0])).rgb;
        const float4 stock = unpremultiply(at.linear(at.colors[1]));
        const float3 paper = stock.a > 0.0F ? metal::mix(straight.rgb, stock.rgb, stock.a) : record.separation == separation_code_mono ? straight.rgb : float3(1.0F);
        return at.shown(premultiply(float4(halftone_applied(straight.rgb, at.centered() / at.pixel, ink, paper, record), source.a)));
    }
};

struct Mosaic {
    shader_mosaic record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const float2 cells = metal::max(metal::rint(site.extent() / record.block), 1.0F);
        const float2 pitch = site.extent() / cells;
        const float2 cell = site.uv() * cells;
        const float2 center = site.bounds.xy + (metal::floor(cell) + 0.5F) * pitch;
        const auto tap = [&](const float2 direction) { return site.linear(at.clamped(center + 0.25F * direction * pitch)); };
        const float4 mean = (tap(float2(-1.0F)) + tap(float2(1.0F, -1.0F)) + tap(float2(-1.0F, 1.0F)) + tap(float2(1.0F))) * 0.25F;
        const float2 local = metal::fract(cell) - 0.5F;
        const float2 edge = (0.5F - metal::abs(local)) * pitch;
        const float2 normal = edge.x < edge.y ? float2(metal::sign(local.x), 0.0F) : float2(0.0F, metal::sign(local.y));
        const Mosaic_finish finish{record.grout / site.pixel, record.bevel / site.pixel, record.light};
        const float4 grout = unpremultiply(site.linear(site.colors[0]));
        return site.shown(tiled_color(site.linear(at.center()), mean, grout, metal::min(edge.x, edge.y) / site.pixel, normal, finish));
    }
};

struct Glyph_mosaic {
    shader_glyph_mosaic record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const auto printed = [&] {
            constexpr metal::sampler glyphs(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
            const float count = float(site.image.get_width() / site.image.get_height());
            const float2 cells = metal::max(metal::rint(site.extent() / record.pitch), 1.0F);
            const float2 pitch = site.extent() / cells;
            const float2 cell = site.uv() * cells;
            const float2 center = site.bounds.xy + (metal::floor(cell) + 0.5F) * pitch;
            const auto sample = [&](const float2 delta) { return site.linear(at.clamped(center + delta * pitch)); };
            const float4 mean = 0.25F * (sample(float2(-0.25F)) + sample(float2(0.25F)) + sample(float2(-0.25F, 0.25F)) + sample(float2(0.25F, -0.25F)));
            const float rank = metal::min(metal::floor(count * metal::saturate(straight_luma(mean))), count - 1.0F);
            const auto alignment = [&] {
                const float2 gradient(
                    straight_luma(sample(float2(1.0F, 0.0F))) - straight_luma(sample(float2(-1.0F, 0.0F))), straight_luma(sample(float2(0.0F, 1.0F))) - straight_luma(sample(float2(0.0F, -1.0F))));
                const float2 tangent = float2(gradient.y, -gradient.x) * metal::select(-1.0F, 1.0F, gradient.y >= 0.0F);
                return metal::length_squared(tangent) > 0.0F ? record.follow * metal::precise::atan2(tangent.y, tangent.x) : 0.0F;
            };
            const float turn = record.follow > 0.0F ? alignment() : 0.0F;
            const float2 uv = rotation(turn) * (metal::fract(cell) - 0.5F) + 0.5F;
            const float inset = 0.5F / float(site.image.get_height());
            const float2 tile = metal::clamp(uv, inset, 1.0F - inset);
            const float mark = metal::all(uv == metal::saturate(uv)) ? float(site.image.sample(glyphs, float2((rank + tile.x) / count, tile.y)).a) : 0.0F;
            const float4 tint = unpremultiply(site.linear(site.colors[0]));
            const float4 paper = unpremultiply(site.linear(site.colors[1]));
            const float4 original = unpremultiply(site.linear(at.center()));
            const float3 under = metal::mix(original.rgb, paper.rgb, paper.a);
            const float3 ink = metal::mix(unpremultiply(mean).rgb, tint.rgb, tint.a);
            return site.shown(premultiply(float4(metal::mix(under, ink, mark), original.a)));
        };
        return site.image.get_height() > 1U ? printed() : at.center();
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
INSTANTIATE_EFFECT("dither_blue", color_effect, Dither<Threshold::blue>);
INSTANTIATE_EFFECT("halftone_screen", color_effect, Halftone_screen);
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
INSTANTIATE_KERNEL("image_dither_blue", image_effect, Dither<Threshold::blue>);
INSTANTIATE_KERNEL("image_halftone_screen", image_effect, Halftone_screen);
INSTANTIATE_KERNEL("image_mosaic", image_effect, Mosaic);
INSTANTIATE_KERNEL("image_glyph_mosaic", image_effect, Glyph_mosaic);

[[kernel]] void media_transfer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant metal_display_encoding& source [[buffer(0)]],
    constant metal_display_encoding& destination [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    output.write(display_encoded_premultiplied(display_decoded_premultiplied(input.read(pixel), source), destination), pixel);
}
