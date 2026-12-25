#include <metal_stdlib>

#include "graphics/imaging/analysis/qualifiers.h"
#include "graphics/imaging/color/grading.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/projections.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float least_light = 1e-6F;
constexpr constant float prominence_margin = 0.35F;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename T>
auto light_stops(const T light) -> T {
    return metal::log2(metal::max(light, least_light));
}

auto qualified_level(const float4 stored, const Level_key key) -> float {
    const float3 rgb = unpremultiply_translucent(stored).rgb;
    const float2 range = channel_range(rgb);
    switch (key.channel) {
    case level_channel_code_luma:
        return light_stops(metal::dot(rgb, float3(key.luminance)));
    case level_channel_code_color:
        return light_stops(metal::length(metal::max(rgb, 0.0F)) * metal::rsqrt(3.0F));
    case level_channel_code_hue:
        return present(hexcone_hue(rgb), range.y > range.x);
    case level_channel_code_saturation:
        return range.y > 0.0F ? 1.0F - metal::max(range.x, 0.0F) / range.y : 0.0F;
    case level_channel_code_value:
        return light_stops(range.y);
    case level_channel_code_alpha:
        return stored.a;
    }
}

auto qualified(const float value, const Level_key key) -> float {
    const auto risen = [&](const float past) { return key.softness > 0.0F ? smootherstep(-key.softness, key.softness, past) : float(past >= 0.0F); };
    const bool light = key.channel == level_channel_code_luma || key.channel == level_channel_code_color || key.channel == level_channel_code_value;
    const float2 stated(key.low, key.high);
    const bool2 bounded = metal::isfinite(stated);
    const bool turned = key.channel == level_channel_code_hue && metal::all(bounded);
    const bool open = turned ? key.high - key.low >= 1.0F : !metal::any(bounded);
    const float2 bounds = light ? light_stops(stated) : stated;
    const float radius = 0.5F * metal::fract(key.high - key.low);
    const float offset = value - metal::fract(key.low) - radius;
    const float2 inside = turned ? float2(radius - metal::abs(offset - metal::rint(offset)), INFINITY) : metal::select(float2(INFINITY), float2(value - bounds.x, bounds.y - value), bounded);
    return open ? 1.0F : metal::isfinite(value) ? risen(inside.x) * risen(inside.y) : 0.0F;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void peak_key(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    metal::texture2d<float, metal::access::read> finest [[texture(2)]],
    metal::texture2d<float, metal::access::read> fine [[texture(3)]],
    metal::texture2d<float, metal::access::read> coarse [[texture(4)]],
    metal::texture2d<float, metal::access::read> coarsest [[texture(5)]],
    metal::texture2d<float, metal::access::read> brightest [[texture(6)]],
    constant Peak_key& key [[buffer(0)]]) {
    const uint2 position = grid_position();
    const auto stops = [&](const float4 sample) {
        const float light = metal::dot(sample.rgb, float3(key.luminance));
        return present(light_stops(light), metal::isfinite(light));
    };
    const float4 sample = frame.read(position);
    const float4 peak = brightest.read(uint2(0U));
    const float center = stops(sample);
    const float below = light_stops(peak.r) - center;
    const float near = key.within > 0.0F ? 1.0F - smootherstep(prominence_margin * key.within, key.within, below) : float(below <= 0.0F);
    const auto prominent = [&] {
        const float4 around(stops(finest.read(position)), stops(fine.read(position)), stops(coarse.read(position)), stops(coarsest.read(position)));
        const float4 raised = float4(center, around.xyz) - around;
        const float rise = metal::max(metal::max3(raised.x, raised.y, raised.z), raised.w);
        return present(around) ? near * smootherstep(key.stops - prominence_margin, key.stops + prominence_margin, rise) : 0.0F;
    };
    const bool candidate = sample.a > 0.0F && peak.a > 0.0F && near > 0.0F && present(float4(center, sample.a, peak.a, peak.r));
    output.write(float4(float3(candidate ? prominent() : 0.0F), 1.0F), position);
}

[[kernel]] void level_key(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> frame [[texture(1)]], constant Level_key& key [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 stored = frame.read(position);
    const bool measured = metal::isfinite(stored.a) && (key.channel == level_channel_code_alpha || (stored.a > 0.0F && present(stored)));
    output.write(float4(float3(measured ? qualified(qualified_level(stored, key), key) : 0.0F), 1.0F), position);
}

[[kernel]] void geometry_key(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> guide [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    constant Geometry_key& key [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float3 sample = guide.read(position).rgb;
    const auto mean = [](const float3 value) { return metal::dot(value, float3(1.0F / 3.0F)); };
    const auto measured = [&]() -> float {
        switch (key.kind) {
        case geometry_key_code_distance:
            return mean(sample);
        case geometry_key_code_elevation:
            return present(metal::dot(sample, float3(key.axis)), surface_depth(mean(depth.read(position).rgb)));
        case geometry_key_code_facing:
            return present(metal::dot(safe_normalize(sample), float3(key.axis)), present(sample) && metal::any(sample != 0.0F));
        }
    };
    const float value = measured();
    output.write(float4(float3(metal::isnan(value) ? 0.0F : smootherstep(key.low, key.high, value)), 1.0F), position);
}
