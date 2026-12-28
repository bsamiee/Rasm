#include <metal_stdlib>

#include "graphics/effects/imaging/filters.h"
#include "graphics/effects/imaging/tones.h"
#include "graphics/imaging/film/light_leaks.h"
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

struct Guided_view {
    Nearby_guided record;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        const float4 center = at.center();
        const auto smoothed = [&] { return at.site.shown(guided::viewed(at.site.linear(center), record, [&](const float2 offset) { return at.site.linear(at.clamped(at.site.position + offset)); })); };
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

INSTANTIATE_NAMED_VIEW("effect_gain_decode_view", Gain_decode);
INSTANTIATE_NAMED_VIEW("light_leak", finishing::Leak_view);
INSTANTIATE_NAMED_VIEW("effect_deband_view", Deband);
INSTANTIATE_NAMED_VIEW("effect_antialias_view", Antialias);
INSTANTIATE_NAMED_VIEW("nearby_guided", finishing::Guided_view);
INSTANTIATE_NAMED_VIEW("nearby_tone", finishing::Tone_view);
INSTANTIATE_NAMED_VIEW("engraving", finishing::Engraving_view);
