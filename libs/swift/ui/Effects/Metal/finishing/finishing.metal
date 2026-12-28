#include <metal_stdlib>

#include "graphics/imaging/color/gain_maps.h"
#include "graphics/imaging/film/light_leaks.h"
#include "graphics/imaging/filters/antialiasing.h"
#include "graphics/imaging/filters/debanding.h"
#include "graphics/imaging/filters/guided.h"
#include "graphics/imaging/filters/local_tone.h"
#include "graphics/imaging/painting/hatching.h"
#include "view.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler finishing_uv(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace finishing {

static inline auto mapped(const Site at) {
    return [=](const float2 point) { return float4(at.image.sample(finishing_uv, (point - at.bounds.xy) / at.extent())); };
}

struct Gain_view {
    Gain_decode record;

    auto operator()(const Site at) const -> float4 {
        const auto boosted = [&] { return at.shown(gain_applied(at.linear(at.color), gain_channels(mapped(at)(at.position).rgb, record.channels), record)); };
        return record.weight > 0.0F ? boosted() : at.color;
    }
};

struct Leak_view {
    Light_leak record;

    auto operator()(const Site at) const -> float4 {
        const auto exposed = [&] {
            const float2 extent = at.extent();
            const float4 source = at.linear(at.color);
            const Light_leak leak = with<&Light_leak::color>(record, metal::packed_float3(at.linear(at.colors[0]).rgb));
            return at.shown(float4(source.rgb + source.a * leak(at.uv(), extent.x / extent.y), source.a));
        };
        return record.exposure > 0.0F && record.openings > 0U ? exposed() : at.color;
    }
};

struct Deband_view {
    Deband record;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        return debanded([&](const float2 point) { return at.clamped(point); }, at.site.position, int2(metal::floor(at.site.position / at.site.pixel)), record);
    }
};

struct Antialias_view {
    Antialias record;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        const Site site = at;
        const Antialias settings{record.luminance, record.threshold, record.search, uint(transferred(site.encoding))};
        const auto color = [&](const float2 point) __attribute__((always_inline)) { return at.clamped(point); };
        return antialiased([&](const float2 point) __attribute__((always_inline)) { return edge_signal(color(point), settings); },
            color,
            [&](const float2 point) { return mapped(site)(point).r; },
            site.position,
            site.pixel,
            settings);
    }
};

struct Guided_view {
    Nearby_guided record;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        const float4 center = at.center();
        const auto smoothed = [&] { return at.site.shown(guided::nearby(at.site.linear(center), record, [&](const float2 offset) { return at.site.linear(at.clamped(at.site.position + offset)); })); };
        return center.a > 0.0F && record.radius > 0.0F ? smoothed() : center;
    }
};

struct Tone_view {
    Nearby_tone record;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        const float4 center = at.center();
        const auto toned = [&] { return at.site.shown(toning::viewed(at.site.linear(center), record, [&](const float2 offset) { return at.site.linear(at.clamped(at.site.position + offset)); })); };
        return center.a > 0.0F ? toned() : center;
    }
};

struct Engraving_view {
    Engraving record;

    auto operator()(const Site at) const -> float4 {
        const float4 color = at.color;
        const Hatching hatching = record.hatching;
        const float2 point = at.position - at.bounds.xy;
        const float darkness = 1.0F - metal::saturate(metal::dot(unpremultiply_translucent(color).rgb, float3(hatching.luminance)));
        const float ink = hatched(
            hatching,
            [&](const uint index) { return record.layers[index]; },
            [&](const uint, const Hatch_layer layer) { return straight_hatching(hatching, layer, point, at.pixel); },
            relief_shift(at.position, hatching, mapped(at)) / at.pixel,
            darkness);
        return float4(metal::mix(float4(at.colors[1]), float4(at.colors[0]), ink) * color.a);
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_NAMED_VIEW("gain_decode", finishing::Gain_view);
INSTANTIATE_NAMED_VIEW("light_leak", finishing::Leak_view);
INSTANTIATE_NAMED_VIEW("deband", finishing::Deband_view);
INSTANTIATE_NAMED_VIEW("antialias", finishing::Antialias_view);
INSTANTIATE_NAMED_VIEW("nearby_guided", finishing::Guided_view);
INSTANTIATE_NAMED_VIEW("nearby_tone", finishing::Tone_view);
INSTANTIATE_NAMED_VIEW("engraving", finishing::Engraving_view);
