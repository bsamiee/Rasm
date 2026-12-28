#pragma once

#include "graphics/imaging/color/program.h"
#include "graphics/imaging/painting/mosaics.h"
#include "graphics/imaging/video/displays.h"
#include "graphics/imaging/video/panels.h"
#include "graphics/imaging/video/tubes.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/imaging/camera/defocus.h"
#include "graphics/imaging/camera/point_spread.h"
#include "graphics/imaging/color/gain_maps.h"
#include "graphics/imaging/filters/antialiasing.h"
#include "graphics/imaging/filters/blur.h"
#include "graphics/imaging/filters/debanding.h"
#include "graphics/imaging/filters/guided.h"
#include "graphics/imaging/filters/local_tone.h"
#include "graphics/imaging/painting/hatching.h"
#include "graphics/imaging/video/glitch.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct effect_image {
    shading_color_encoding encoding MEANING("Form of the colors of the picture, premultiplied");
} effect_image;

typedef struct effect_grade {
    uint32_t count PARAMETER(parameter_unit_one, 0U, color_program_limit_steps, "Steps that follow the record, each an Imaging_color_step with its own record and tables");
} effect_grade;

typedef struct effect_flat_panel {
    Display_view view MEANING("How the panel is looked at. Its Display_panel follows the record");
} effect_flat_panel;

typedef struct effect_picture_tube {
    Display_view view MEANING("How the tube is looked at. Its Display_tube follows the record");
} effect_picture_tube;

typedef struct effect_mosaic {
    float block PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Side of a tile, evened out so whole tiles fill the layer") USUAL(4.0F, 64.0F);
    Mosaic_finish finish MEANING("Joint, bevel and light of a tile, in points. The first color of the effect fills the joints");
} effect_mosaic;

typedef struct effect_glyph_mosaic {
    float pitch PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Side of the cell of a glyph, evened out so whole cells fill the layer") USUAL(6.0F, 64.0F);
    float follow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share in which a glyph turns along the edge it lies on");
    uint32_t tinted PARAMETER(parameter_unit_one, 0U, 1U, "1 to draw glyphs in the first color of the effect, 0 in the color of the picture under them");
} effect_glyph_mosaic;

static_assert(sizeof(effect_image) == 4U && alignof(effect_image) == 2U);
static_assert(sizeof(effect_grade) == 4U && alignof(effect_grade) == 4U);
static_assert(sizeof(effect_flat_panel) == 88U && alignof(effect_flat_panel) == 4U);
static_assert(sizeof(effect_picture_tube) == 88U && alignof(effect_picture_tube) == 4U);
static_assert(sizeof(effect_mosaic) == 20U && alignof(effect_mosaic) == 4U);
static_assert(sizeof(effect_glyph_mosaic) == 12U && alignof(effect_glyph_mosaic) == 4U);

#ifdef __METAL_VERSION__

template <typename Level>
struct Panel_zones {
    uint2 count;
    Level level;

    auto get_width() const -> uint { return count.x; }

    auto get_height() const -> uint { return count.y; }

    auto read(const uint2 zone) const -> float4 { return float4(level(zone)); }
};

template <typename Level>
Panel_zones(uint2, Level) -> Panel_zones<Level>;

struct Mosaic_cell {
    float2 center;
    float2 pitch;
    float2 local;

    static auto of(const Site at, const float spacing) -> Mosaic_cell {
        const float2 cells = metal::max(metal::rint(at.extent() / spacing), 1.0F);
        const float2 pitch = at.extent() / cells;
        const float2 place = at.uv() * cells;
        const float2 cell = metal::floor(place);
        return {at.bounds.xy + (cell + 0.5F) * pitch, pitch, place - cell - 0.5F};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PICTURES]

static inline auto drawn(const effect_image record, const Site at) -> float4 {
    const float2 cells = metal::rint(at.bounds.zw / at.pixel);
    const bool matched = metal::all(at.image.size() == cells) && at.contains(at.position);
    const float4 color = matched ? at.image.read(uint2(at.texel())) : at.image.sample(at.uv());
    return at.image.held() ? convert_display_encoding(color, record.encoding, at.encoding) : at.color;
}

// --- [COLOR]

static inline auto drawn(const thread effect_grade& record, const Site at) -> float4 {
    return imaging_color_run(at.color, {at.texel(), at.extent() / at.pixel}, at.encoding, at.payload, record.count);
}

static inline auto drawn(const Gain_decode record, const Site at) -> float4 {
    const auto boosted = [&] {
        const shading_color_encoding light{at.encoding.primaries, shading_color_transfer_linear};
        const float4 standard = convert_display_encoding(at.color, at.encoding, light);
        const float4 gain = at.image.sample(at.uv());
        const float4 bright = gain_applied(standard, gain_channels(unpremultiply(gain).rgb, record.channels), record);
        return convert_display_encoding(metal::mix(standard, bright, metal::saturate(gain.a)), light, at.encoding);
    };
    return record.weight > 0.0F ? boosted() : at.color;
}

// --- [NEIGHBORHOODS]

template <typename Layer, typename Filter>
[[gnu::always_inline]] static inline auto filtered(const Layer_site<Layer> at, const bool acts, const Filter filter) -> float4 {
    const Site site = at;
    const auto around = [&](const float2 offset) __attribute__((always_inline)) { return site.linear(at.clamped(site.position + offset)); };
    return acts && site.color.a > 0.0F ? site.shown(filter(site.linear(site.color), around)) : site.color;
}

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const Imaging_guided record, const Layer_site<Layer> at) -> float4 {
    return filtered(at, record.radius > 0.0F, [&](const float4 center, const auto around) __attribute__((always_inline)) { return guided::viewed(center, record, around); });
}

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const Nearby_tone record, const Layer_site<Layer> at) -> float4 {
    return filtered(at, true, [&](const float4 center, const auto around) __attribute__((always_inline)) { return toning::viewed(center, record, around); });
}

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const Deband record, const Layer_site<Layer> at) -> float4 {
    const Site site = at;
    const shading_color_encoding codes{site.encoding.primaries, shading_color_transfer_srgb};
    const auto coded = [&](const float2 point) __attribute__((always_inline)) { return convert_display_encoding(at.clamped(point), site.encoding, codes); };
    return convert_display_encoding(debanded(coded, site.position, int2(metal::floor(site.texel())), record), codes, site.encoding);
}

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const Antialias record, const Layer_site<Layer> at) -> float4 {
    const Site site = at;
    const Antialias settings = with<&Antialias::encoded>(record, uint(site.encoding.transfer != shading_color_transfer_linear));
    const auto color = [&](const float2 point) __attribute__((always_inline)) { return at.clamped(point); };
    const auto signal = [&](const float2 point) __attribute__((always_inline)) { return edge_signal(color(point), settings); };
    const auto kept = [&](const float2 point) { return site.image.sample(with<&Site::position>(site, point).uv()).r; };
    return antialiased(signal, color, kept, site.position, site.pixel, settings);
}

// --- [BLURS]

static inline auto beyond_layer(const imaging_blur_edge edge) -> imaging_blur_edge { return edge == imaging_blur_edge_transparent ? imaging_blur_edge_clamp : edge; }

template <typename Layer>
[[gnu::always_inline]] static inline auto edged(const Layer_site<Layer> at, const imaging_blur_edge edge) {
    return [=, wrap = blurs::wrap_of(edge)](const float2 place) __attribute__((always_inline)) {
        const float4 bounds = at.site.bounds;
        const auto repeated = [&] { return bounds.xy + wrapped_point(wrap, wrap, place - bounds.xy, bounds.zw).xy; };
        return at.site.linear(edge == imaging_blur_edge_transparent ? at.sample(place) : at.clamped(wrap_period(wrap, 1.0F) > 0.0F ? repeated() : place));
    };
}

template <typename Layer, typename Read>
[[gnu::always_inline]] static inline auto drawn(const thread imaging_blur& record, const Layer_site<Layer> at, const Effect_mask<Read> mask) -> float4 {
    const Site site = at;
    const imaging_blur blur = with<&imaging_blur::edge>(record, beyond_layer(record.edge));
    const auto shape = [&](const float2 uv, const float) { return site.image.sample(uv).a; };
    return site.shown(blurs::view(blur, site, edged(at, record.edge), shape, mask.amount));
}

template <typename Layer, typename Read>
[[gnu::always_inline]] static inline auto drawn(const thread imaging_path_blur& record, const Layer_site<Layer> at, const Effect_mask<Read> mask) -> float4 {
    const Site site = at;
    const imaging_path_blur blur = with<&imaging_path_blur::edge, &imaging_path_blur::shutter>(record, beyond_layer(record.edge), with<&imaging_shutter::seconds>(record.shutter, 0.0F));
    const auto still = [](const float2, const float) { return float2(0.0F); };
    return site.shown(blurs::view(blur, site, edged(at, record.edge), blurs::flow_of(blur, site, still), mask.amount, gamut_of(site.encoding)));
}

template <typename Layer, typename Read>
[[gnu::always_inline]] static inline auto drawn(const thread imaging_defocus_view& record, const Layer_site<Layer> at, const Effect_mask<Read> mask) -> float4 {
    const Site site = at;
    const auto radius_at = [&](const float2 place) { return record.radius * mask(site.within(place)); };
    return site.shown(defocused(record, site.position, site.bounds, site.pixel, site.reads, at.clamped_linear(), radius_at));
}

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const thread imaging_diffraction_view& record, const Layer_site<Layer> at) -> float4 {
    const Site site = at;
    const auto tap = [&](const float2 place) { return site.linear(at.sample(place)); };
    return site.shown(diffracted(record, site.position, site.items<float4>(), tap));
}

// --- [LINES]

static inline auto drawn(const thread Engraving& record, const Site at) -> float4 {
    const Hatching hatching = record.hatching;
    const float2 point = at.position - at.bounds.xy;
    const auto relief = [&](const float2 place) { return at.image.sample(with<&Site::position>(at, place).uv()); };
    const float ink = hatched(
        hatching,
        [&](const uint index) { return record.layers[index]; },
        [&](const uint, const Hatch_layer layer) { return straight_hatching(hatching, layer, point, at.pixel); },
        relief_shift(at.position, hatching, relief) / at.pixel,
        1.0F - metal::saturate(luminance(at.color, float3(hatching.luminance))));
    return float4(metal::mix(float4(at.colors[1]), float4(at.colors[0]), ink) * at.color.a);
}

// --- [AREAS]

template <uint Most, typename Layer, typename State, typename Step>
[[gnu::always_inline]] static inline auto fold_area(const Layer_site<Layer> at, const float2 center, const float2 extent, const State start, const Step step) -> State {
    const uint2 taps = uint2(metal::clamp(metal::ceil(0.5F * extent / at.site.pixel), 1.0F, float(Most)));
    const float weight = 1.0F / float(taps.x * taps.y);
    return fold(Steps<Most * Most>(taps.x * taps.y), start, [&](const uint index, const State held) {
        const float2 share = (float2(index % taps.x, index / taps.x) + 0.5F) / float2(taps) - 0.5F;
        return step(held, at.clamped_linear()(center + share * extent), weight);
    });
}

template <uint Most, typename Layer>
[[gnu::always_inline]] static inline auto area_mean(const Layer_site<Layer> at, const float2 center, const float2 extent) -> float4 {
    return fold_area<Most>(at, center, extent, float4(0.0F), [](const float4 held, const float4 light, const float weight) { return held + weight * light; });
}

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const effect_mosaic record, const Layer_site<Layer> at) -> float4 {
    const Site site = at;
    const Mosaic_cell cell = Mosaic_cell::of(site, record.block);
    const Mosaic_finish finish{record.finish.grout / site.pixel, record.finish.bevel / site.pixel, record.finish.light};
    const auto grout = [&] { return site.ink(0U); };
    const auto tiled = [&] { return site.shown(tiled_color(site.linear(site.color), area_mean<6U>(at, cell.center, cell.pitch), grout, cell_seam(cell.local, cell.pitch / site.pixel), finish)); };
    return site.color.a > 0.0F ? tiled() : site.color;
}

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const effect_glyph_mosaic record, const Layer_site<Layer> at) -> float4 {
    const Site site = at;
    const uint2 atlas(site.image.get_width(), site.image.get_height());
    const auto printed = [&] {
        const float count = float(atlas.x / atlas.y);
        const Mosaic_cell cell = Mosaic_cell::of(site, record.pitch);
        const auto luma = [&](const float2 offset) { return luminance(at.clamped_linear()(cell.center + offset * cell.pitch)); };
        const float4 mean = area_mean<6U>(at, cell.center, cell.pitch);
        const float rank = metal::min(metal::floor(count * metal::saturate(luminance(mean))), count - 1.0F);
        const auto alignment = [&] {
            const float2 gradient = central_difference(luma, float2(0.0F), 1.0F);
            const float2 tangent = float2(gradient.y, -gradient.x) * metal::select(-1.0F, 1.0F, gradient.y >= 0.0F);
            return metal::length_squared(tangent) > 0.0F ? record.follow * metal::precise::atan2(tangent.y, tangent.x) : 0.0F;
        };
        const float2 within = cell.local * cell.pitch / metal::max(cell.pitch.x, cell.pitch.y);
        const float2 uv = within * rotation(record.follow > 0.0F ? alignment() : 0.0F) + 0.5F;
        const float inset = 0.5F / float(atlas.y);
        const float2 tile = metal::clamp(uv, inset, 1.0F - inset);
        const float mark = metal::all(uv == metal::saturate(uv)) ? site.image.sample(float2((rank + tile.x) / count, tile.y)).a : 0.0F;
        const float4 tint = site.ink(0U);
        const float4 paper = site.ink(1U);
        const float4 original = unpremultiply(site.linear(site.color));
        const float3 under = metal::mix(original.rgb, paper.rgb, paper.a);
        const float3 ink = record.tinted != 0U ? tint.rgb : unpremultiply(mean).rgb;
        return site.shown(premultiply(float4(metal::mix(under, ink, mark * tint.a), original.a)));
    };
    return atlas.y > 1U && atlas.x >= atlas.y ? printed() : site.color;
}

// --- [DISPLAYS]

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const thread effect_flat_panel& record, const Layer_site<Layer> at) -> float4 {
    const Site site = at;
    const device Display_panel* const panel = site.items<Display_panel>();
    const Display_face face = panel->screen.face;
    const Display_backlight backlight = panel->backlight;
    const auto place_of = [&](const float2 share) { return site.bounds.xy + share * site.bounds.zw; };
    const auto read = [&](const display::Wall_face shown, const display::Footprint cell, const bool) {
        return area_mean<4U>(at, place_of(shown.place(cell.center)), cell.extent / shown.span * site.bounds.zw).rgb;
    };
    const auto level = [&](const uint2 zone) {
        const float2 count(backlight.columns, backlight.rows);
        const float2 seen = fold_area<4U>(at, place_of((float2(zone) + 0.5F) / count), site.bounds.zw / count, float2(0.0F), [](const float2 held, const float4 light, const float weight) {
            const float most = metal::max3(light.r, light.g, light.b);
            return float2(held.x + weight * most, metal::max(held.y, most));
        });
        return metal::mix(seen.x, seen.y, 0.75F);
    };
    const auto zones = [&](const float2 place) {
        const Panel_zones dimmed{uint2(backlight.columns, backlight.rows), level};
        return metal::all(dimmed.count > 0U) ? metal::saturate(bilinear(dimmed, place * float2(dimmed.count)).r) : 1.0F;
    };
    const auto glow = [&](const float2 point, const display::Wall_face shown) {
        const float2 share = shown.place(point + 0.5F * float2(face.size));
        const float deviation = face.glass.thickness > 0.0F && face.glass.index > 1.0F ? M_SQRT1_2_F * display::halo_radius(face.glass) : 0.0F;
        const float2 spread = deviation / shown.span * site.bounds.zw;
        return metal::all(share == metal::saturate(share)) ? at.soft(place_of(share), metal::float2x2(float2(spread.x, 0.0F), float2(0.0F, spread.y))).rgb : float3(0.0F);
    };
    const auto surface = [](const float2) { return float3(1.0F); };
    const display::Mask mask{&panel->screen, display::No_tile{}};
    return site.shown(display::panel_seen(panel, record.view, site.texel(), site.extent() / site.pixel, mask, read, zones, glow, surface));
}

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const thread effect_picture_tube& record, const Layer_site<Layer> at) -> float4 {
    const Site site = at;
    const device Display_tube* const tube = site.items<Display_tube>();
    const display::Raster raster{tube, float2(0.0F)};
    const display::Mask mask{&tube->screen, display::No_tile{}};
    const Display_face face = tube->screen.face;
    const float2 size = face.size;
    const float2 sweep = raster.swept();
    const auto picture = [&](const float2 place) { return metal::all(place == metal::saturate(place)) ? at.clamped_linear()(site.bounds.xy + place * site.bounds.zw) : float4(0.0F); };
    const auto glow = [&](const float2 point, const display::Wall_face shown) { return raster.gathered() * picture(shown.place((point / sweep + 0.5F) * size)).rgb; };
    const auto lit = [&](const display::Sight sight, const display::Wall_face shown) {
        const auto beam = [&](const display::Footprint place) {
            const float2 swept((place.center.x - 0.5F) * size.x / sweep.x + 0.5F, place.center.y);
            const float3 light = picture(shown.place(swept * size)).rgb;
            return display::Beam{light, raster.spot(light)};
        };
        const auto older = [](const display::Footprint, const display::Beam landed) { return landed.energy; };
        return float4(raster.shown(record.view, sight, beam, older, glow(sight.point, shown), mask), picture(shown.place(sight.point + 0.5F * size)).a);
    };
    return site.shown(display::viewed(face, tube->screen.wall, record.view, site.texel(), site.extent() / site.pixel, lit, glow));
}

// --- [FAULTS]

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const thread Glitch& record, const Layer_site<Layer> at) -> float4 {
    const shading_color_encoding codes{shading_color_primaries_rec709, shading_color_transfer_srgb};
    const Site site = at;
    const bool coded = site.encoding.transfer != shading_color_transfer_linear;
    const float2 extent = site.extent() / site.pixel;
    const device shader_coverage* const follows = site.items<shader_coverage>();
    const shader_scatter blocks{.density = follows[0], .size = follows[1], .gain = follows[2], .attractor = follows[3], .elements = record.blocks};
    const auto read = scatter_reader(blocks, site, [&](const float2 sample) { return at.clamped(sample); }, site.middle(), site.pixel * record.scale(extent));
    const auto tap = [&](const float2 point) {
        const float3 place = wrapped_point(record.wrap, record.wrap, point, extent, 0.5F * extent);
        const float4 color = at.clamped(site.bounds.xy + site.pixel * place.xy) * place.z;
        return coded ? color : display_encoded(color, codes);
    };
    const float4 shown = record(site.centered() / site.pixel, extent, read, tap);
    return coded ? shown : display_decoded(shown, codes);
}

#endif
