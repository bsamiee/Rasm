#include <metal_stdlib>

#include "effect.h"
#include "graphics/imaging/color/gain_maps.h"
#include "graphics/imaging/filters/antialiasing.h"
#include "graphics/imaging/filters/debanding.h"
#include "graphics/imaging/filters/guided.h"
#include "graphics/imaging/filters/local_tone.h"
#include "graphics/imaging/lens/light_leaks.h"
#include "graphics/imaging/print/engraving.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler finishing_uv(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace finishing {

static inline auto mapped(const Site at) {
    return [=](const float2 point) { return float4(at.image.sample(finishing_uv, (point - at.bounds.xy) / at.extent())); };
}

struct Gain_view {
    Gain_decode record;

    auto operator()(const Site at) const -> half4 {
        const auto boosted = [&] { return at.shown(gain_applied(at.linear(at.color), gain_channels(mapped(at)(at.position).rgb, record.channels), record)); };
        return record.weight > 0.0F ? boosted() : at.color;
    }
};

struct Leak_view {
    Light_leak record;

    auto operator()(const Site at) const -> half4 {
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

    [[gnu::always_inline]] auto operator()(const Layer_site at) const -> half4 {
        return half4(debanded([&](const float2 point) { return float4(at.clamped(point)); }, at.site.position, int2(metal::floor(at.site.position / at.site.pixel)), record));
    }
};

struct Antialias_view {
    Antialias record;

    [[gnu::always_inline]] auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const Antialias settings{record.luminance, record.threshold, record.search, uint(transferred(site.encoding))};
        const auto color = [&](const float2 point) __attribute__((always_inline)) { return float4(at.clamped(point)); };
        return half4(antialiased([&](const float2 point) __attribute__((always_inline)) { return edge_signal(color(point), settings); },
            color,
            [&](const float2 point) { return mapped(site)(point).r; },
            site.position,
            site.pixel,
            settings));
    }
};

struct Guided_view {
    Nearby_guided record;

    [[gnu::always_inline]] auto operator()(const Layer_site at) const -> half4 {
        const half4 center = at.center();
        const auto smoothed = [&] { return at.site.shown(guided::nearby(at.site.linear(center), record, [&](const float2 offset) { return at.site.linear(at.clamped(at.site.position + offset)); })); };
        return center.a > 0.0H && record.radius > 0.0F ? smoothed() : center;
    }
};

struct Tone_view {
    Nearby_tone record;

    [[gnu::always_inline]] auto operator()(const Layer_site at) const -> half4 {
        const half4 center = at.center();
        const auto toned = [&] {
            const float4 light = at.site.linear(center);
            const auto level = [&](const float4 color) { return toning::light_level(unpremultiply_translucent(color).rgb, record.tone); };
            const float stops = toning::nearby(level(light), record, [&](const float2 offset) {
                const float4 color = at.site.linear(at.clamped(at.site.position + offset));
                return float2(level(color), color.a);
            });
            return at.site.shown(float4(light.rgb * metal::exp2(stops), light.a));
        };
        return center.a > 0.0H ? toned() : center;
    }
};

struct Engraving_view {
    Engraving record;

    auto operator()(const Site at) const -> half4 {
        const float2 bend = engraving_relief(at.position, record, mapped(at));
        return half4(engraved(float4(at.color), at.position - at.bounds.xy, bend, at.pixel, float4(at.colors[0]), float4(at.colors[1]), record));
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_EFFECT("gain_decode", half4, finishing::Gain_view);
INSTANTIATE_EFFECT("light_leak", half4, finishing::Leak_view);
INSTANTIATE_EFFECT("deband", SwiftUI::Layer, finishing::Deband_view);
INSTANTIATE_EFFECT("antialias", SwiftUI::Layer, finishing::Antialias_view);
INSTANTIATE_EFFECT("nearby_guided", SwiftUI::Layer, finishing::Guided_view);
INSTANTIATE_EFFECT("nearby_tone", SwiftUI::Layer, finishing::Tone_view);
INSTANTIATE_EFFECT("engraving", half4, finishing::Engraving_view);
