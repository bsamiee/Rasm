#pragma once

#include "graphics/imaging/color/program.h"
#include "graphics/imaging/video/displays.h"
#include "graphics/imaging/video/panels.h"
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
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct effect_image {
    shading_color_encoding encoding MEANING("Form of the colors of the picture, premultiplied");
} effect_image;

typedef struct effect_fill {
    packed_float4 color MEANING("Linear Rec.709 and opacity");
    uint32_t numbers PARAMETER(parameter_unit_one, 0U, 1U, "1 to write the four numbers as they are, for a share, a radius or a height another pass reads");
} effect_fill;

typedef struct effect_grade {
    uint32_t count PARAMETER(parameter_unit_one, 0U, color_program_limit_steps, "Steps that follow the record, each an Imaging_color_step with its own record and tables");
} effect_grade;

typedef struct effect_flat_panel {
    Display_view view MEANING("How the panel is looked at. Its Display_panel follows the record");
} effect_flat_panel;

static_assert(sizeof(effect_image) == 4U && alignof(effect_image) == 2U);
static_assert(sizeof(effect_fill) == 20U && alignof(effect_fill) == 4U);
static_assert(sizeof(effect_grade) == 4U && alignof(effect_grade) == 4U);
static_assert(sizeof(effect_flat_panel) == 88U && alignof(effect_flat_panel) == 4U);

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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PICTURES]

static inline auto drawn(const effect_image record, const Site at) -> float4 {
    const float2 cells = metal::rint(at.bounds.zw / at.pixel);
    const bool matched = metal::all(at.image.size() == cells) && at.contains(at.position);
    const float4 color = matched ? at.image.read(uint2(at.texel())) : at.image.sample(at.uv());
    return at.image.held() ? convert_display_encoding(color, record.encoding, at.encoding) : at.color;
}

static inline auto drawn(const effect_fill record, const Site at) -> float4 {
    const float4 color(record.color);
    return record.numbers != 0U ? color : at.shown(premultiply(color));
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

// --- [DISPLAYS]

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const thread effect_flat_panel& record, const Layer_site<Layer> at) -> float4 {
    constexpr uint most_across = 4U;
    const Site site = at;
    const device Display_panel* const panel = site.items<Display_panel>();
    const Display_face face = panel->screen.face;
    const Display_backlight backlight = panel->backlight;
    const float2 size = face.size;
    const float2 inset = 0.5F * site.pixel / site.bounds.zw;
    const auto tap = [&](const float2 share) { return site.linear(at.clamped(site.bounds.xy + share * site.bounds.zw)).rgb; };
    const auto fold_taps = [&](const float2 center, const float2 extent, const auto start, const auto step) {
        const uint2 taps = uint2(metal::clamp(metal::ceil(0.25F * extent / inset), 1.0F, float(most_across)));
        const float count = float(taps.x * taps.y);
        return fold(Steps<most_across * most_across>(taps.x * taps.y), start, [&](const uint index, const auto held) {
            return step(held, tap(center + ((float2(index % taps.x, index / taps.x) + 0.5F) / float2(taps) - 0.5F) * extent) / count, count);
        });
    };
    const auto read = [&](const display::Wall_face shown, const display::Footprint cell, const bool) {
        return fold_taps(shown.place(cell.center), cell.extent / shown.span, float3(0.0F), [](const float3 held, const float3 light, const float) { return held + light; });
    };
    const auto level = [&](const uint2 zone) {
        const float2 count(backlight.columns, backlight.rows);
        const float2 seen = fold_taps((float2(zone) + 0.5F) / count, 1.0F / count, float2(0.0F), [](const float2 held, const float3 light, const float taps) {
            const float most = metal::max3(light.r, light.g, light.b);
            return float2(held.x + most, metal::max(held.y, taps * most));
        });
        return metal::mix(seen.x, seen.y, 0.75F);
    };
    const auto zones = [&](const float2 place) {
        const Panel_zones dimmed{uint2(backlight.columns, backlight.rows), level};
        return metal::all(dimmed.count > 0U) ? metal::saturate(bilinear(dimmed, place * float2(dimmed.count)).r) : 1.0F;
    };
    const auto glow = [&](const float2 point, const display::Wall_face shown) {
        const float2 share = shown.place(point + 0.5F * size);
        const float deviation = face.glass.thickness > 0.0F && face.glass.index > 1.0F ? M_SQRT1_2_F * display::halo_radius(face.glass) : 0.0F;
        const float2 spread = deviation / shown.span * site.bounds.zw;
        return metal::all(share == metal::saturate(share)) ? at.soft(site.bounds.xy + share * site.bounds.zw, metal::float2x2(float2(spread.x, 0.0F), float2(0.0F, spread.y))).rgb : float3(0.0F);
    };
    const auto surface = [](const float2) { return float3(1.0F); };
    const display::Mask mask{&panel->screen, display::No_tile{}};
    return site.shown(display::panel_seen(panel, record.view, site.texel(), site.extent() / site.pixel, mask, read, zones, glow, surface));
}

#endif
