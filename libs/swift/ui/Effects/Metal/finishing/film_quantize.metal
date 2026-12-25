#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/media.h"
#include "graphics/imaging/finish/dither.h"
#include "graphics/imaging/finish/glitch.h"
#include "graphics/imaging/media/jpeg.h"
#include "graphics/imaging/media/grain.h"
#include "graphics/imaging/procedural/cells.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Threshold : uint { dispersed, white, blue, mask };

struct Mosaic_cell {
    float2 center;
    float2 pitch;
    float2 local;

    auto sample(const Layer_site at, const float2 offset) const -> float4 { return at.site.linear(at.clamped(center + offset * pitch)); }

    auto mean(const Layer_site at) const -> float4 {
        const auto corner = [&](const float2 sign) { return sample(at, sign * 0.25F); };
        return 0.25F * (corner(float2(-1.0F)) + corner(float2(1.0F)) + corner(float2(-1.0F, 1.0F)) + corner(float2(1.0F, -1.0F)));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto media_extent(const Site at) -> uint2 { return uint2(metal::max(metal::round(at.extent() / at.pixel), 1.0F)); }

static inline auto media_pixel(const float2 uv, const uint2 extent) -> uint2 { return metal::min(uint2(metal::saturate(uv) * float2(extent)), extent - 1U); }

// --- [FILM]

struct Grained {
    Picture_grain record;

    auto operator()(const Site at) const -> half4 { return at.shown(grained(at.linear(at.color), media_pixel(at.uv(), media_extent(at)), record)); }
};

struct Damaged {
    shader_film_damage record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const float2 position = site.position + float2(record.weave);
        const uint2 pixel = media_pixel(swiftui_normalized_uv(position, site.bounds), media_extent(site));
        return site.shown(flicker(damaged(site.linear(at.clamped(position)), pixel, record.picture, site.items<Film_marks>()), record.flutter));
    }
};

// --- [SIGNALS]

struct Phosphor {
    uint reserved;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const device shader_tube_display* const set = site.items<shader_tube_display>();
        const display::Raster raster{&set->tube};
        const float2 size = set->tube.screen.face.size;
        const float2 sweep = raster.swept();
        const float2 pixel = (site.position - site.bounds.xy) / site.pixel;
        const auto picture = [&](const float2 place) { return metal::all(place == metal::saturate(place)) ? site.linear(at.clamped(site.bounds.xy + place * site.bounds.zw)) : float4(0.0F); };
        const auto beam = [&](const float2 place) {
            const float3 light = picture(float2((place.x - 0.5F) * size.x / sweep.x + 0.5F, place.y)).rgb;
            return display::Beam{light, raster.spot(light)};
        };
        const auto older = [](const float2, const display::Beam landed) { return landed.energy; };
        const auto halo = [&](const float2 point) { return raster.gathered() * picture(point / sweep + 0.5F).rgb; };
        const auto lit = [&](const display::Sight sight) { return float4(raster.shown(set->view, sight, beam, older, halo), picture(sight.point / size + 0.5F).a); };
        return site.shown(display::viewed(set->tube.screen.face, set->view, pixel, site.extent() / site.pixel, lit, halo));
    }
};

struct Tape_static {
    shader_tape_static record;

    auto operator()(const Layer_site at) const -> half4 {
        constexpr float samples_per_cycle = 2.5F;
        const Site site = at;
        const Video_raster raster = record.path.standard.raster;
        const auto dropouts = [&] {
            Video_path path = record.path;
            path.tape.dropouts = record.dropouts.least < 1.0F ? varied(record.dropouts, site.place(), [&] { return at.center(); }) : record.dropouts.value;
            return path;
        };
        const video::Clock clock{dropouts(), samples_per_cycle * record.path.tape.band.luma};
        const float2 signal(raster.picture * clock.rate, float(raster.active));
        const float2 place = site.uv() * signal;
        const uint row = metal::min(uint(place.y), raster.active - 1U);
        const auto scanned = [&](const int column, const uint line) {
            const float2 point = site.bounds.xy + (float2(float(column), float(line)) + 0.5F) / signal * site.bounds.zw;
            const float3 straight = unpremultiply(float4(at.clamped(point))).rgb;
            return float4(video::component_of(transferred(site.encoding) ? straight : srgb_encoded(straight)), 0.0F);
        };
        const auto track = [&](const int column, const uint line) { return video::reproduced(clock, column, line, scanned); };
        const auto component = [&](const float moved, const uint line) { return video::played(clock, moved, line, track); };
        const float3 light = video::shown(clock, place.x, row, component);
        const float alpha = float(at.center().a);
        return half4(premultiply(float4(transferred(site.encoding) ? srgb_encoded(light) : light, alpha)));
    }
};

struct Block_glitch {
    shader_block_glitch record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const float2 extent = site.extent();
        const float2 scale = float2(record.aspect, 1.0F) * metal::min(extent.x, extent.y);
        const auto read = scatter_reader(record.blocks, site.place(), [&](const float2 sample) { return at.clamped(sample); }, swiftui_rect_center(site.bounds), scale);
        const float4 block = glitch_block(record.blocks.elements, site.centered() / scale, read, site.pixel / scale);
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
            const Glitch_corruption settings{record.blocks.elements, record.aspect, record.corruption, record.corruption, record.stops};
            const float4 changed = glitch_bent(float4(jpeg::split(straight.rgb), straight.a), block, settings);
            return half4(premultiply(float4(jpeg::joined(changed.rgb), changed.a)));
        };
        return record.corruption > 0.0F && record.stops != 0.0F && block.z > 0.0F ? mangled() : color;
    }
};

struct Jpeg {
    Jpeg_parameters record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const half4 center = at.center();
        const jpeg::Coding coding(record);
        const uint2 extent = media_extent(site);
        const uint2 fine = media_pixel(site.uv(), extent);
        const uint2 coarse = fine >> coding.shift;
        const auto codes = [&](const uint2 pixel) {
            const float2 point = site.bounds.xy + (float2(metal::min(pixel, extent - 1U)) + 0.5F) / float2(extent) * site.extent();
            const float4 sample = unpremultiply(float4(at.clamped(point)));
            return sample.a > 0.0F ? coding.encoded(transferred(site.encoding) ? sample.rgb : srgb_encoded(sample.rgb)) : float4(NAN);
        };
        const auto compressed = [&] {
            constexpr uint2 block = ~uint2(jpeg::side - 1U);
            float4 planes[jpeg::side * jpeg::side];
            float4 spectra[jpeg::side * jpeg::side];
            const auto plane = [&](const uint index) { return planes[index]; };
            const auto spectrum = [&](const uint index) { return spectra[index]; };
            const auto stage = [](thread float4* const held, const auto value) { each(Steps<jpeg::side * jpeg::side>(), [&](const uint index) { held[index] = value(index); }); };
            stage(planes, [&](const uint index) {
                const uint2 inside(index % jpeg::side, index / jpeg::side);
                return float4(codes((fine & block) + inside).x, coding.pooled((coarse & block) + inside, codes));
            });
            stage(spectra, [&](const uint index) { return coding.mended(index, plane); });
            stage(planes, [&](const uint index) { return coding.transformed<1U, true>(index, spectrum); });
            stage(spectra, [&](const uint index) { return coding.quantized(index, coding.transformed<jpeg::side, true>(index, plane)); });
            const auto wave = [&](const uint index, const uint2 pixel) { return jpeg::waves[index / jpeg::side * jpeg::side + pixel.y % jpeg::side] * jpeg::waves[index % jpeg::side * jpeg::side + pixel.x % jpeg::side]; };
            const float4 signal = fold(Steps<jpeg::side * jpeg::side>(), float4(jpeg::level), [&](const uint index, const float4 held) { return held + spectra[index] * float4(wave(index, fine), float3(wave(index, coarse))); });
            const float3 color = coding.decoded(metal::clamp(signal, 0.0F, jpeg::white));
            return half4(premultiply(float4(transferred(site.encoding) ? color : srgb_decoded(color), float(center.a))));
        };
        return center.a > 0.0H ? compressed() : center;
    }
};

// --- [SCREENS]

template <Threshold Mode>
struct Dither {
    shader_dither record;

    auto threshold(const uint2 pixel, const metal::texture2d<half> map) const -> float3 {
        const uint2 shift = pcg(uint3(record.seed, record.frame, 0U)).xy >> 16U;
        switch (Mode) {
        case Threshold::dispersed:
            return float3(dispersed_threshold(pixel + shift, record.doublings));
        case Threshold::white:
            return unit_draws(pcg(uint3(pixel, pcg(uint3(record.seed, record.frame, 0U)).x)));
        case Threshold::blue:
            return sample_sequence(pixel, record.frame, record.seed).triple(0U);
        case Threshold::mask:
            return float3(map.read((pixel + shift) % texture_extent(map)).rgb);
        }
    }

    auto operator()(const Site at) const -> half4 {
        return map_straight(at.color, [&](const half3 rgb) {
            const uint2 pixel = as_type<uint2>(int2(metal::floor((at.position - at.bounds.xy) / at.pixel)));
            const auto light = [encoding = at.encoding](const float3 code) { return transferred(encoding) ? srgb_decoded(code) : code; };
            return quantized(float3(rgb), metal::max(1.0F, record.levels - 1.0F), record.spread * (threshold(pixel, at.image) - 0.5F), light);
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

// --- [MOSAICS]

static inline auto mosaic_cell(const Site at, const float spacing) -> Mosaic_cell {
    const float2 cells = metal::max(metal::rint(at.extent() / spacing), 1.0F);
    const float2 pitch = at.extent() / cells;
    const float2 cell = at.uv() * cells;
    const float2 base = metal::floor(cell);
    return {at.bounds.xy + (base + 0.5F) * pitch, pitch, cell - base - 0.5F};
}

struct Mosaic {
    shader_mosaic record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const Mosaic_cell cell = mosaic_cell(site, record.block);
        const float3 edge = cell_seam(cell.local, cell.pitch / site.pixel);
        const Mosaic_finish finish{record.grout / site.pixel, record.bevel / site.pixel, record.light};
        const auto grout = [&] { return unpremultiply(site.linear(site.colors[0])); };
        const half4 center = at.center();
        return center.a > 0.0H ? site.shown(tiled_color(site.linear(center), cell.mean(at), grout, edge, finish)) : center;
    }
};

struct Glyph_mosaic {
    shader_glyph_mosaic record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const auto printed = [&] {
            constexpr metal::sampler glyphs(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
            const float count = float(site.image.get_width() / site.image.get_height());
            const Mosaic_cell cell = mosaic_cell(site, record.pitch);
            const auto luma = [&](const float2 delta) { return straight_luma(cell.sample(at, delta)); };
            const float4 mean = cell.mean(at);
            const float rank = metal::min(metal::floor(count * metal::saturate(straight_luma(mean))), count - 1.0F);
            const auto alignment = [&] {
                const float2 gradient(luma(float2(1.0F, 0.0F)) - luma(float2(-1.0F, 0.0F)), luma(float2(0.0F, 1.0F)) - luma(float2(0.0F, -1.0F)));
                const float2 tangent = float2(gradient.y, -gradient.x) * metal::select(-1.0F, 1.0F, gradient.y >= 0.0F);
                return metal::length_squared(tangent) > 0.0F ? record.follow * metal::precise::atan2(tangent.y, tangent.x) : 0.0F;
            };
            const float turn = record.follow > 0.0F ? alignment() : 0.0F;
            const float2 uv = rotation(turn) * cell.local + 0.5F;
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
        return !metal::is_null_texture(site.image) && site.image.get_height() > 1U && site.image.get_width() >= site.image.get_height() ? printed() : at.center();
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_IMAGE_EFFECT("film_grain", half4, Grained);
INSTANTIATE_IMAGE_EFFECT("film_damage", SwiftUI::Layer, Damaged);
INSTANTIATE_IMAGE_EFFECT("phosphor", SwiftUI::Layer, Phosphor);
INSTANTIATE_IMAGE_EFFECT("tape_static", SwiftUI::Layer, Tape_static);
INSTANTIATE_IMAGE_EFFECT("block_glitch", SwiftUI::Layer, Block_glitch);
INSTANTIATE_IMAGE_EFFECT("jpeg_blocks", SwiftUI::Layer, Jpeg);
INSTANTIATE_IMAGE_EFFECT("dither_dispersed", half4, Dither<Threshold::dispersed>);
INSTANTIATE_IMAGE_EFFECT("dither_white", half4, Dither<Threshold::white>);
INSTANTIATE_IMAGE_EFFECT("dither_blue", half4, Dither<Threshold::blue>);
INSTANTIATE_IMAGE_EFFECT("dither_mask", half4, Dither<Threshold::mask>);
INSTANTIATE_IMAGE_EFFECT("halftone_screen", half4, Halftone_screen);
INSTANTIATE_IMAGE_EFFECT("mosaic", SwiftUI::Layer, Mosaic);
INSTANTIATE_IMAGE_EFFECT("glyph_mosaic", SwiftUI::Layer, Glyph_mosaic);
