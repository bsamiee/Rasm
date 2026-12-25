#include <metal_stdlib>

#include "effect.h"
#include "graphics/imaging/color/gain_maps.h"
#include "graphics/imaging/filters/antialiasing.h"
#include "graphics/imaging/filters/debanding.h"
#include "graphics/imaging/lens/light_leaks.h"
#include "graphics/imaging/print/engraving.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler finishing_uv(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace finishing {

auto mapped(const Site at) {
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
    metal_light_leak_parameters record;

    auto operator()(const Site at) const -> half4 {
        const auto exposed = [&] {
            const float2 extent = at.extent();
            const float4 source = at.linear(at.color);
            return at.shown(float4(source.rgb + at.linear(at.colors[0]).rgb * (leaked_light(at.uv(), extent.x / extent.y, record) * source.a), source.a));
        };
        return record.exposure > 0.0F && record.lobes > 0U ? exposed() : at.color;
    }
};

struct Deband_view {
    Deband record;

    auto operator()(const Layer_site at) const -> half4 {
        return half4(debanded([&](const float2 point) { return float4(at.clamped(point)); }, at.site.position, int2(metal::floor(at.site.position / at.site.pixel)), record));
    }
};

struct Antialias_view {
    Antialias record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const Antialias settings{record.luminance, record.threshold, record.search, uint(transferred(site.encoding))};
        const auto color = [&](const float2 point) __attribute__((always_inline)) { return float4(at.clamped(point)); };
        return half4(antialiased(
            [&](const float2 point) __attribute__((always_inline)) { return edge_signal(color(point), settings); }, color, [&](const float2 point) { return mapped(site)(point).r; }, site.position, site.pixel, settings));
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
INSTANTIATE_EFFECT("engraving", half4, finishing::Engraving_view);
