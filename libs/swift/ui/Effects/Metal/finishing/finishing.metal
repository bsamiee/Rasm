#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/finishing.h"
#include "graphics/imaging/finish/restoration.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler finishing_uv(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);

// --- [TYPES] ---------------------------------------------------------------------------

enum class Relief_map : uint { none, height, normal };

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace finishing {

struct Gain_applied {
    Gain_decode record;

    auto operator()(const Site at) const -> half4 {
        const auto boosted = [&] {
            const float3 gain = gain_channels(float3(at.image.sample(finishing_uv, at.uv()).rgb), record.channels);
            return at.shown(finishing::gain_applied(at.linear(at.color), gain, record));
        };
        return record.weight > 0.0F ? boosted() : at.color;
    }
};

struct Light_leak {
    metal_light_leak_parameters record;

    auto operator()(const Site at) const -> half4 {
        const auto exposed = [&] {
            const float2 extent = at.extent();
            const float amount = finishing::light_leak(at.uv(), extent.x / extent.y, record);
            const float4 source = at.linear(at.color);
            return at.shown(float4(source.rgb + at.linear(at.colors[0]).rgb * (amount * source.a), source.a));
        };
        return record.exposure > 0.0F && record.lobes > 0U ? exposed() : at.color;
    }
};

struct Deband {
    ::Deband record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        return half4(finishing::deband([&](const float2 point) { return float4(at.clamped(point)); }, site.position, int2(metal::floor(site.position / site.pixel)), record));
    }
};

template <bool Protected = false>
struct Edge_antialias {
    Antialias record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const bool encoded = transferred(site.encoding);
        return half4(finishing::edge_antialias([&](const float2 point) __attribute__((always_inline)) { return float4(at.clamped(point)); },
            [&](const float2 point) { return Protected ? float(site.image.sample(finishing_uv, (point - site.bounds.xy) / site.extent()).r) : 0.0F; },
            [&](const float3 rgb) __attribute__((always_inline)) { return metal::dot(encoded ? rgb : srgb_encoded(rgb), float3(record.luminance)); },
            site.position,
            site.pixel,
            record,
            {encoded}));
    }
};

template <Relief_map Map>
struct Line_engraving {
    Engraving record;

    auto relief(const Site at) const -> float2 {
        const auto sampled = [&](const float2 point) { return float2(at.image.sample(finishing_uv, (point - at.bounds.xy) / at.extent()).rg); };
        switch (Map) {
        case Relief_map::none:
            return float2(0.0F);
        case Relief_map::height:
            return 0.5F * central_difference([&](const float2 point) { return sampled(point).r; }, at.position, at.pixel);
        case Relief_map::normal:
            return sampled(at.position) * 2.0F - 1.0F;
        }
    }

    auto operator()(const Site at) const -> half4 {
        return half4(finishing::line_engraving(float4(at.color), at.position - at.bounds.xy, relief(at), at.pixel, float4(at.colors[0]), float4(at.colors[1]), record));
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_IMAGE_EFFECT("gain_map", half4, finishing::Gain_applied);
INSTANTIATE_IMAGE_EFFECT("light_leak", half4, finishing::Light_leak);
INSTANTIATE_IMAGE_EFFECT("deband", SwiftUI::Layer, finishing::Deband);
INSTANTIATE_IMAGE_EFFECT("edge_antialias", SwiftUI::Layer, finishing::Edge_antialias<>);
INSTANTIATE_IMAGE_EFFECT("protected_edge_antialias", SwiftUI::Layer, finishing::Edge_antialias<true>);
INSTANTIATE_IMAGE_EFFECT("line_engraving", half4, finishing::Line_engraving<Relief_map::none>);
INSTANTIATE_IMAGE_EFFECT("height_line_engraving", half4, finishing::Line_engraving<Relief_map::height>);
INSTANTIATE_IMAGE_EFFECT("normal_line_engraving", half4, finishing::Line_engraving<Relief_map::normal>);
