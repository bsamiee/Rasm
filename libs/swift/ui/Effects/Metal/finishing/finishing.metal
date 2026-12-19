#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/finishing.h"
#include "graphics/effects/finishing_operations.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Relief_map : uint { none, height, normal };

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr metal::sampler finishing_uv(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);

// --- [OPERATIONS] ----------------------------------------------------------------------

template <bool Luminance = false>
struct Gain_applied {
    shader_gain_map record;

    auto operator()(const Site at) const -> half4 {
        const auto boosted = [&] {
            const float3 sample = float3(at.image.sample(finishing_uv, at.uv()).rgb);
            const float3 gain = Luminance ? float3(sample.r) : sample;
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
    shader_deband record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        return half4(finishing::deband([&](const float2 point) { return float4(at.clamped(point)); }, site.position, int2(metal::floor(site.position / site.pixel)), record));
    }
};

template <bool Protected = false>
struct Edge_antialias {
    shader_edge_antialias record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const bool encoded = transferred(site.encoding);
        return half4(finishing::edge_antialias([&](const float2 point) __attribute__((always_inline)) { return float4(at.clamped(point)); },
            [&](const float2 point) { return Protected ? float(site.image.sample(finishing_uv, (point - site.bounds.xy) / site.extent()).r) : 0.0F; },
            [&](const float3 rgb) __attribute__((always_inline)) { return rec709_luma(encoded ? rgb : srgb_encoded(rgb)); },
            site.position,
            site.pixel,
            record));
    }
};

template <Relief_map Map>
struct Line_engraving {
    shader_engraving record;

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

// --- [COMPOSITION] ---------------------------------------------------------------------

template <bool Luminance>
[[kernel]] void encode_gain(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> standard [[texture(1)]],
    metal::texture2d<float, metal::access::read> alternate [[texture(2)]],
    constant shader_gain_map& map [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    output.write(finishing::gain_encoded(standard.read(id), alternate.read(id), map, [](const float3 rgb) { return Luminance ? float3(rec709_luma(rgb)) : rgb; }), id);
}

INSTANTIATE_KERNEL("encode_gain_rgb", encode_gain, false);
INSTANTIATE_KERNEL("encode_gain_luminance", encode_gain, true);

// --- [VIEWS]

INSTANTIATE_EFFECT("gain_map_rgb", color_effect, Gain_applied<>);
INSTANTIATE_EFFECT("gain_map_luminance", color_effect, Gain_applied<true>);
INSTANTIATE_EFFECT("light_leak", color_effect, Light_leak);
INSTANTIATE_EFFECT("deband", layer_effect, Deband);
INSTANTIATE_EFFECT("edge_antialias", layer_effect, Edge_antialias<>);
INSTANTIATE_EFFECT("protected_edge_antialias", layer_effect, Edge_antialias<true>);
INSTANTIATE_EFFECT("line_engraving", color_effect, Line_engraving<Relief_map::none>);
INSTANTIATE_EFFECT("height_line_engraving", color_effect, Line_engraving<Relief_map::height>);
INSTANTIATE_EFFECT("normal_line_engraving", color_effect, Line_engraving<Relief_map::normal>);

// --- [TEXTURES]

INSTANTIATE_KERNEL("image_gain_map_rgb", image_effect, Gain_applied<>);
INSTANTIATE_KERNEL("image_gain_map_luminance", image_effect, Gain_applied<true>);
INSTANTIATE_KERNEL("image_light_leak", image_effect, Light_leak);
INSTANTIATE_KERNEL("image_deband", image_effect, Deband);
INSTANTIATE_KERNEL("image_edge_antialias", image_effect, Edge_antialias<>);
INSTANTIATE_KERNEL("image_protected_edge_antialias", image_effect, Edge_antialias<true>);
INSTANTIATE_KERNEL("image_line_engraving", image_effect, Line_engraving<Relief_map::none>);
INSTANTIATE_KERNEL("image_height_line_engraving", image_effect, Line_engraving<Relief_map::height>);
INSTANTIATE_KERNEL("image_normal_line_engraving", image_effect, Line_engraving<Relief_map::normal>);
