#include <metal_stdlib>

#include "color/views.h"
#include "graphics/effects/media.h"
#include "graphics/imaging/color/dither.h"
#include "graphics/imaging/painting/mosaics.h"
#include "graphics/imaging/video/glitch.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "view.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Mosaic_cell {
    float2 center;
    float2 pitch;
    float2 local;

    template <typename Layer>
    [[gnu::always_inline]] auto sample(const Layer_site<Layer> at, const float2 offset) const -> float4 {
        return at.site.linear(at.clamped(center + offset * pitch));
    }

    template <typename Layer>
    [[gnu::always_inline]] auto mean(const Layer_site<Layer> at) const -> float4 {
        constexpr uint most_across = 6U;
        const uint2 taps = uint2(metal::clamp(metal::ceil(0.5F * pitch / at.site.pixel), 1.0F, float(most_across)));
        const float4 sum = fold(Steps<most_across * most_across>(taps.x * taps.y), float4(0.0F), [&](const uint tap, const float4 held) {
            return held + sample(at, (float2(tap % taps.x, tap / taps.x) + 0.5F) / float2(taps) - 0.5F);
        });
        return sum / float(taps.x * taps.y);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SIGNALS]

struct Phosphor {
    uint reserved;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        const Site site = at;
        const device shader_tube_display* const set = site.items<shader_tube_display>();
        const display::Raster raster{&set->tube, float2(0.0F)};
        const display::Mask mask{&set->tube.screen, display::No_tile{}};
        const Display_face face = set->tube.screen.face;
        const float2 size = face.size;
        const float2 sweep = raster.swept();
        const float2 pixel = (site.position - site.bounds.xy) / site.pixel;
        const auto picture = [&](const float2 place) { return metal::all(place == metal::saturate(place)) ? site.linear(at.clamped(site.bounds.xy + place * site.bounds.zw)) : float4(0.0F); };
        const auto glow = [&](const float2 point, const display::Wall_face shown) { return raster.gathered() * picture(shown.place((point / sweep + 0.5F) * size)).rgb; };
        const auto lit = [&](const display::Sight sight, const display::Wall_face shown) {
            const auto beam = [&](const display::Footprint place) {
                const float2 swept((place.center.x - 0.5F) * size.x / sweep.x + 0.5F, place.center.y);
                const float3 light = picture(shown.place(swept * size)).rgb;
                return display::Beam{light, raster.spot(light)};
            };
            const auto older = [](const display::Footprint, const display::Beam landed) { return landed.energy; };
            return float4(raster.shown(set->view, sight, beam, older, glow(sight.point, shown), mask), picture(shown.place(sight.point + 0.5F * size)).a);
        };
        return site.shown(display::viewed(face, set->tube.screen.wall, set->view, pixel, site.extent() / site.pixel, lit, glow));
    }
};

struct Glitched {
    Glitch record;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        const Site site = at;
        const bool coded = site.encoding.transfer != shading_color_transfer_linear;
        const float2 extent = site.extent() / site.pixel;
        const device shader_coverage* const follows = site.items<shader_coverage>();
        const shader_scatter blocks{.density = follows[0], .size = follows[1], .gain = follows[2], .attractor = follows[3], .elements = record.blocks};
        const auto read = scatter_reader(blocks, site, [&](const float2 sample) { return at.clamped(sample); }, site.middle(), site.pixel * record.scale(extent));
        const auto tap = [&](const float2 point) {
            const float3 place = wrapped_point(record.wrap, record.wrap, point, extent, 0.5F * extent);
            const float4 color = float4(at.clamped(site.bounds.xy + site.pixel * place.xy)) * place.z;
            return coded ? color : display_encoded(color, shading_color_encoding{shading_color_primaries_rec709, shading_color_transfer_srgb});
        };
        const float4 shown = record(site.centered() / site.pixel, extent, read, tap);
        return coded ? shown : display_decoded(shown, shading_color_encoding{shading_color_primaries_rec709, shading_color_transfer_srgb});
    }
};

// --- [SCREENS]

struct Dither {
    shader_dither record;

    auto threshold(const uint2 pixel, const metal::texture2d<half> map) const -> float3 {
        const uint2 shift = pcg(uint3(record.seed, record.frame, 0U)).xy >> 16U;
        switch (record.threshold) {
        case shader_threshold_dispersed:
            return float3(bayer_threshold(pixel + shift, record.doublings));
        case shader_threshold_white:
            return unit_draws(pcg(uint3(pixel, branch(record.seed, record.frame))));
        case shader_threshold_blue:
            return sample_sequence(pixel, record.frame, record.seed).triple(0U);
        case shader_threshold_mask:
            return float3(map.read((pixel + shift) % texture_extent(map)).rgb);
        }
    }

    auto operator()(const Site at) const -> float4 {
        return map_straight(at.color, [&](const float3 rgb) {
            const uint2 pixel = as_type<uint2>(int2(metal::floor(at.texel())));
            const auto light = [encoding = at.encoding](const float3 code) { return transfer_decoded(code, encoding); };
            return quantized(rgb, metal::max(1.0F, record.levels - 1.0F), record.spread * (threshold(pixel, at.image) - 0.5F), light);
        });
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

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        const Site site = at;
        const Mosaic_cell cell = mosaic_cell(site, record.block);
        const float3 edge = cell_seam(cell.local, cell.pitch / site.pixel);
        const Mosaic_finish finish{record.finish.grout / site.pixel, record.finish.bevel / site.pixel, record.finish.light};
        const auto grout = [&] { return unpremultiply(site.linear(site.colors[0])); };
        const float4 center = at.center();
        return center.a > 0.0F ? site.shown(tiled_color(site.linear(center), cell.mean(at), grout, edge, finish)) : center;
    }
};

struct Glyph_mosaic {
    shader_glyph_mosaic record;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        const Site site = at;
        const auto printed = [&] {
            constexpr metal::sampler glyphs(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
            const float count = float(site.image.get_width() / site.image.get_height());
            const Mosaic_cell cell = mosaic_cell(site, record.pitch);
            const auto luma = [&](const float2 delta) { return luminance(cell.sample(at, delta)); };
            const float4 mean = cell.mean(at);
            const float rank = metal::min(metal::floor(count * metal::saturate(luminance(mean))), count - 1.0F);
            const auto alignment = [&] {
                const float2 gradient = central_difference(luma, float2(0.0F), 1.0F);
                const float2 tangent = float2(gradient.y, -gradient.x) * metal::select(-1.0F, 1.0F, gradient.y >= 0.0F);
                return metal::length_squared(tangent) > 0.0F ? record.follow * metal::precise::atan2(tangent.y, tangent.x) : 0.0F;
            };
            const float turn = record.follow > 0.0F ? alignment() : 0.0F;
            const float2 within = cell.local * cell.pitch / metal::max(cell.pitch.x, cell.pitch.y);
            const float2 uv = within * rotation(turn) + 0.5F;
            const float inset = 0.5F / float(site.image.get_height());
            const float2 tile = metal::clamp(uv, inset, 1.0F - inset);
            const float mark = metal::all(uv == metal::saturate(uv)) ? float(site.image.sample(glyphs, float2((rank + tile.x) / count, tile.y)).a) : 0.0F;
            const float4 tint = unpremultiply(site.linear(site.colors[0]));
            const float4 paper = unpremultiply(site.linear(site.colors[1]));
            const float4 original = unpremultiply(site.linear(at.center()));
            const float3 under = metal::mix(original.rgb, paper.rgb, paper.a);
            const float3 ink = record.tinted != 0U ? tint.rgb : unpremultiply(mean).rgb;
            return site.shown(premultiply(float4(metal::mix(under, ink, mark * tint.a), original.a)));
        };
        return !metal::is_null_texture(site.image) && site.image.get_height() > 1U && site.image.get_width() >= site.image.get_height() ? printed() : at.center();
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_NAMED_VIEW("phosphor", Phosphor);
INSTANTIATE_NAMED_VIEW("glitch", Glitched);
INSTANTIATE_NAMED_VIEW("dither", Dither);
INSTANTIATE_NAMED_VIEW("mosaic", Mosaic);
INSTANTIATE_NAMED_VIEW("glyph_mosaic", Glyph_mosaic);
