#pragma once

#include "graphics/imaging/color/program.h"
#include "graphics/imaging/painting/mosaics.h"
#include "graphics/imaging/video/displays.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/imaging/color/gain_maps.h"
#include "graphics/imaging/filters/blur.h"
#include "graphics/imaging/filters/edges.h"
#include "graphics/imaging/filters/guided.h"
#include "graphics/imaging/filters/local_tone.h"
#include "graphics/imaging/filters/restoration.h"
#include "graphics/imaging/painting/hatching.h"
#include "graphics/imaging/painting/kuwahara.h"
#include "graphics/imaging/video/glitch.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_grade_most_answers = 16 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct effect_image {
    shading_color_encoding encoding MEANING("Form of the colors of the picture, premultiplied");
} effect_image;

typedef struct SUBJECT(tone) effect_grade {
    uint32_t count PARAMETER(parameter_unit_one,
        0U,
        color_program_limit_steps,
        "Steps that follow the record, each an imaging_color_step with its own record and tables. Their numbers follow fields as those of the effect do, up to effect_grade_most_answers of them");
} effect_grade;

typedef struct effect_display {
    Display_view view MEANING("How the display is looked at. Its imaging_display follows the record");
} effect_display;

typedef struct SUBJECT(pattern) effect_mosaic {
    float block PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Side of a tile, evened out so whole tiles fill the layer") USUAL(4.0F, 64.0F);
    imaging_mosaic_setting setting MEANING("Joint, rim and lamp of the tiles. The first color of the effect fills the joints");
} effect_mosaic;

typedef struct SUBJECT(pattern) effect_glyph_mosaic {
    float pitch PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Side of the cell of a glyph, evened out so whole cells fill the layer") USUAL(6.0F, 64.0F);
    float follow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share in which a glyph turns along the edge it lies on");
    uint32_t tinted PARAMETER(parameter_unit_one, 0U, 1U, "1 to draw glyphs in the first color of the effect, 0 in the color of the picture under them");
} effect_glyph_mosaic;

static_assert(sizeof(effect_image) == 4U && alignof(effect_image) == 2U);
static_assert(sizeof(effect_grade) == 4U && alignof(effect_grade) == 4U);
static_assert(sizeof(effect_display) == 88U && alignof(effect_display) == 4U);
static_assert(sizeof(effect_mosaic) == 152U && alignof(effect_mosaic) == 4U);
static_assert(sizeof(effect_glyph_mosaic) == 12U && alignof(effect_glyph_mosaic) == 4U);

#ifdef __METAL_VERSION__

template <typename Level>
struct Backlight_zones {
    uint2 count;
    Level level;

    auto get_width() const -> uint { return count.x; }

    auto get_height() const -> uint { return count.y; }

    auto read(const uint2 zone) const -> float4 { return float4(level(zone)); }
};

template <typename Level>
Backlight_zones(uint2, Level) -> Backlight_zones<Level>;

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

template <typename Read>
[[gnu::always_inline]] static inline auto drawn(const thread effect_grade& record, const Site at, const Effect_elements<Read> elements) -> float4 {
    return imaging_color_run(at.color, {at.texel(), at.extent() / at.pixel}, at.encoding, at.payload, record.count, elements.template rows<effect_grade_most_answers>(at.position));
}

static inline auto drawn(const Gain_decode record, const Site at) -> float4 {
    const auto boosted = [&] {
        const shading_color_encoding light{at.encoding.primaries, shading_color_transfer_linear};
        const float4 lit = gain_decoded(convert_display_encoding(at.color, at.encoding, light), at.image.sample(at.uv()), record);
        return convert_display_encoding(lit, light, at.encoding);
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
[[gnu::always_inline]] static inline auto drawn(const Adaptive_sharpen_parameters record, const Layer_site<Layer> at) -> float4 {
    return filtered(at, true, [&](const float4 center, const auto around) __attribute__((always_inline)) { return sharpened_detail(center, record, around); });
}

template <typename Layer, typename Read>
[[gnu::always_inline]] static inline auto drawn(const imaging_kuwahara record, const Layer_site<Layer> at, const Effect_mask<Read> mask) -> float4 {
    const Site site = at;
    const float side = site.side();
    const Kuwahara_brush brush{side * mask.amount * record.radius, record.sharpness, record.eccentricity, side * record.uniformity};
    return filtered(at, brush.radius > 0.0F, [&](const float4, const auto around) __attribute__((always_inline)) { return kuwahara(brush, site.pixel, around); });
}

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const thread Edge_matte& record, const Layer_site<Layer> at) -> float4 {
    const Site site = at;
    const auto read = [&](const float2 texel) __attribute__((always_inline)) { return site.linear(at.clamped(metal::fma(texel, float2(site.pixel), site.bounds.xy))); };
    return site.shown(edge_matted(read, site.texel(), record));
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
    const Light_weights weights{packed_float3(luminance_weights(gamut_of(site.encoding)))};
    const Antialias settings = with<&Antialias::light, &Antialias::encoded>(record, weights, uint(site.encoding.transfer != shading_color_transfer_linear));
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

// --- [LINES]

static inline auto drawn(const thread Hatching& record, const Site at) -> float4 {
    const float2 point = at.position - at.bounds.xy;
    const float4 light = at.linear(at.color);
    const auto relief = [&](const float2 place) { return at.image.sample(with<&Site::position>(at, place).uv()); };
    const float ink = hatched(
        record,
        [&](const uint index) { return Hatch_layer(at.items<Hatch_layer>()[index]); },
        [&](const uint, const Hatch_layer layer) { return straight_hatching(record, layer, point, at.pixel); },
        at.image.held() ? relief_shift(at.position, record, relief) / at.pixel : float2(0.0F),
        1.0F - metal::saturate(luminance(light)));
    return at.shown(metal::mix(premultiply(at.ink(1U)), premultiply(at.ink(0U)), ink) * light.a);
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
[[gnu::always_inline]] static inline auto drawn(const thread effect_mosaic& record, const Layer_site<Layer> at) -> float4 {
    const Site site = at;
    const Mosaic_cell cell = Mosaic_cell::of(site, record.block);
    const float2 size = cell.pitch / site.pixel;
    const float2 edge = (0.5F - metal::abs(cell.local)) * size;
    const float2 inward = -metal::copysign(float2(1.0F), cell.local);
    const auto tiled = [&] {
        const bool beside = edge.x < edge.y;
        const uint2 number = uint2((cell.center - site.bounds.xy) / cell.pitch);
        const float2 slope = Mosaic_piece::visibility(metal::min(size.x, size.y)) * (beside ? float2(inward.x, 0.0F) : float2(0.0F, inward.y));
        const Mosaic_piece piece{1U + number.y * uint(metal::rint(site.extent().x / cell.pitch.x)) + number.x, beside ? edge.x : edge.y, slope, 0.0F};
        const float4 grout = site.ink(0U);
        const imaging_mosaic_setting setting = with<&imaging_mosaic_setting::grout, &imaging_mosaic_setting::covering>(record.setting, packed_float3(grout.rgb), grout.a);
        const float4 mean = unpremultiply(area_mean<6U>(at, cell.center, cell.pitch));
        return site.shown(associated(float4(Set_piece::of(piece, setting, float4(mean.rgb, setting.metal), site.side() / site.pixel, site.centered() / site.side()).light(), site.color.a)));
    };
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
[[gnu::always_inline]] static inline auto drawn(const thread effect_display& record, const Layer_site<Layer> at) -> float4 {
    const Site site = at;
    const device imaging_display* const machine = site.items<imaging_display>();
    const Display_face face = machine->screen.face;
    const Display_backlight backlight = machine->cells.backlight;
    const float2 size = face.size;
    const display::Mask mask{&machine->screen, display::No_tile{}};
    const display::Raster raster{machine, float2(0.0F)};
    const bool scanned = machine->beam.lines > 0U;
    const float2 sweep = scanned ? raster.swept() : size;
    const auto place_of = [&](const float2 share) { return site.bounds.xy + share * site.bounds.zw; };
    const auto within = [](const float2 share) { return metal::all(share == metal::saturate(share)); };
    const auto glow = [&](const float2 point, const display::Wall_face shown) {
        const float2 share = shown.place((point / sweep + 0.5F) * size);
        const float deviation = face.glass.thickness > 0.0F && face.glass.index > 1.0F ? M_SQRT1_2_F * display::halo_radius(face.glass) : 0.0F;
        const float2 spread = deviation / shown.span * site.bounds.zw;
        const auto softened = [&] { return at.soft(place_of(share), metal::float2x2(float2(spread.x, 0.0F), float2(0.0F, spread.y))).rgb; };
        return within(share) ? (scanned ? raster.gathered() : 1.0F) * softened() : float3(0.0F);
    };

    // --- [BEAM]

    const auto picture = [&](const float2 share) { return within(share) ? at.clamped_linear()(place_of(share)) : float4(0.0F); };
    const auto beamed = [&](const display::Sight sight, const display::Wall_face shown) {
        const auto landed = [&](const display::Footprint place) {
            const float2 swept((place.center.x - 0.5F) * size.x / sweep.x + 0.5F, place.center.y);
            const float3 light = picture(shown.place(swept * size)).rgb;
            return display::Beam{light, raster.spot(light)};
        };
        const auto older = [](const display::Footprint, const display::Beam current) { return current.energy; };
        return float4(raster.light(record.view, sight, landed, older, glow(sight.point, shown), mask), picture(shown.place(sight.point + 0.5F * size)).a);
    };

    // --- [CELLS]

    const auto held = [&](const display::Sight sight, const display::Wall_face shown) {
        const auto read = [&](const display::Wall_face on, const display::Footprint cell, const bool) {
            return area_mean<4U>(at, place_of(on.place(cell.center)), cell.extent / on.span * site.bounds.zw).rgb;
        };
        const auto level = [&](const uint2 zone) {
            const float2 count(backlight.columns, backlight.rows);
            const float2 seen = fold_area<4U>(at, place_of((float2(zone) + 0.5F) / count), site.bounds.zw / count, float2(0.0F), [](const float2 before, const float4 light, const float weight) {
                const float most = metal::max3(light.r, light.g, light.b);
                return float2(before.x + weight * most, metal::max(before.y, most));
            });
            return metal::mix(seen.x, seen.y, 0.75F);
        };
        const auto zones = [&](const float2 place) {
            const Backlight_zones dimmed{uint2(backlight.columns, backlight.rows), level};
            return metal::all(dimmed.count > 0U) ? metal::saturate(bilinear(dimmed, place * float2(dimmed.count)).r) : 1.0F;
        };
        return float4(display::cell_light(machine, record.view, sight, shown, mask, read, zones), 1.0F);
    };
    const auto light = [&](const display::Sight sight, const display::Wall_face shown) { return scanned ? beamed(sight, shown) : held(sight, shown); };
    return site.shown(display::seen(machine, record.view, site.texel(), site.extent() / site.pixel, light, glow, [](const float2) { return float3(1.0F); }));
}

// --- [FAULTS]

template <typename Layer, typename Element>
[[gnu::always_inline]] static inline auto drawn(const thread Glitch& record, const Layer_site<Layer> at, const Effect_elements<Element> elements) -> float4 {
    const Site site = at;
    const shading_color_encoding codes{site.encoding.primaries, shading_color_transfer_srgb};
    const Glitch glitch = with<&Glitch::light>(record, Light_weights{packed_float3(luminance_weights(gamut_of(site.encoding)))});
    const float2 extent = site.extent() / site.pixel;
    const float2 point = site.centered() / site.pixel;
    const auto read = elements.scatter(__builtin_offsetof(Glitch, blocks), site.middle(), site.pixel * glitch.scale(extent));
    const auto field = shading::Motion_reader::over(site.image.texture, glitch.motion, extent);
    const auto drag = [&](const float2 place) { return field(place + 0.5F * extent, 1.0F); };
    const auto tap = [&](const float2 place) {
        const float3 wrapped = wrapped_point(glitch.wrap, glitch.wrap, place, extent, 0.5F * extent);
        return convert_display_encoding(at.clamped(site.bounds.xy + site.pixel * wrapped.xy) * wrapped.z, site.encoding, codes);
    };
    return convert_display_encoding(glitch.shown(point, extent, glitch.place(point, extent, read, drag), tap), codes, site.encoding);
}

#endif
