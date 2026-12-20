#include <metal_stdlib>

#include "graphics/imaging/analysis/keys.h"
#include "graphics/imaging/color/grading.h"
#include "graphics/imaging/grid.h"
#include "graphics/shading/color.h"
#include "graphics/shading/projections.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

constexpr constant float key_light_floor = 1e-6F;

auto light_stops(const float light) -> float { return metal::log2(metal::max(light, key_light_floor)); }

auto level_of(const float4 stored, const Level_key parameters) -> float {
    const auto level = [&]() -> float {
        const float3 rgb = unpremultiply_translucent(stored).rgb;
        const float peak = metal::max3(rgb.r, rgb.g, rgb.b);
        switch (parameters.channel) {
        case level_channel_code_luma:
            return metal::dot(rgb, float3(parameters.luminance));
        case level_channel_code_color: {
            const float3 positive = metal::max(rgb, 0.0F);
            const float scale = metal::max(peak, 1.0F);
            return scale * (metal::length(positive / scale) * metal::rsqrt(3.0F));
        }
        case level_channel_code_hue:
            return hexcone_hue(rgb);
        case level_channel_code_saturation:
            return peak > key_light_floor ? metal::saturate(1.0F - metal::min3(rgb.r, rgb.g, rgb.b) / peak) : 0.0F;
        case level_channel_code_value:
            return peak;
        case level_channel_code_alpha:
            return stored.a;
        }
    };
    return parameters.channel == level_channel_code_alpha ? stored.a : stored.a > 0.0F && present(stored) ? level() : NAN;
}

auto level_selected(const float value, const Level_key key) -> float {
    const bool low = metal::isfinite(key.low);
    const bool high = metal::isfinite(key.high);
    const bool hue = key.channel == level_channel_code_hue;
    const bool exposure = !hue && key.channel != level_channel_code_saturation && key.channel != level_channel_code_alpha;
    const auto crosses = [&](const float bound) {
        const bool logarithmic = exposure && bound > key_light_floor;
        const float distance = logarithmic ? light_stops(value) - metal::log2(bound) : value - bound;
        const float span = (logarithmic ? 0.75F : exposure ? 0.05F : 0.25F) * key.softness;
        return smootherstep(-span, span, distance);
    };
    return !metal::isfinite(value) ? 0.0F : hue && low && high ? hue_window(value, key.low, key.high, 0.125F * key.softness)
        : (low ? crosses(key.low) : 1.0F) * (high ? 1.0F - crosses(key.high) : 1.0F);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void peak_key(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    metal::texture2d<float, metal::access::read> finest [[texture(2)]],
    metal::texture2d<float, metal::access::read> fine [[texture(3)]],
    metal::texture2d<float, metal::access::read> coarse [[texture(4)]],
    metal::texture2d<float, metal::access::read> coarsest [[texture(5)]],
    metal::texture2d<float, metal::access::read> brightest [[texture(6)]],
    constant Peak_key& key [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const float3 luminance = float3(key.luminance);
    const auto level = [&](const float4 sample) {
        const float light = metal::dot(sample.rgb, luminance);
        return metal::isfinite(light) ? light_stops(light) : NAN;
    };
    const float4 sample = frame.read(position);
    const float center = level(sample);
    const float4 levels = float4(level(finest.read(position)), level(fine.read(position)), level(coarse.read(position)), level(coarsest.read(position)));
    const float4 raised = float4(center, levels.xyz) - levels;
    const float prominence = metal::max(metal::max3(raised.x, raised.y, raised.z), raised.w);
    const float4 peak = brightest.read(uint2(0U));
    const float below = light_stops(peak.r) - center;
    const float blob = smootherstep(key.stops - 0.35F, key.stops + 0.35F, prominence);
    const float near = key.within > 0.0F ? 1.0F - smootherstep(0.35F * key.within, key.within, below) : float(below <= 0.0F);
    const bool covered = sample.a > 0.0F && peak.a > 0.0F;
    output.write(float4(float3(covered && present(levels) && metal::isfinite(center) && metal::isfinite(peak.r) ? blob * near : 0.0F), 1.0F), position);
}

[[kernel]] void level_key(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    constant Level_key& key [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const float coverage = level_selected(level_of(frame.read(position), key), key);
    output.write(float4(float3(coverage), 1.0F), position);
}

[[kernel]] void geometry_key(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> guide [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    constant Geometry_key& key [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const float3 sample = guide.read(position).rgb;
    const auto mean = [](const float3 value) { return metal::dot(value, float3(1.0F / 3.0F)); };
    const auto evaluated = [&]() -> float {
        switch (key.kind) {
        case geometry_key_code_distance:
            return mean(sample);
        case geometry_key_code_elevation: {
            const float height = metal::dot(sample, float3(key.axis));
            return surface_depth(mean(depth.read(position).rgb)) && metal::isfinite(height) ? height : NAN;
        }
        case geometry_key_code_facing: {
            const float3 component = metal::abs(sample);
            const float3 scaled = sample / metal::max(1.0F, metal::max3(component.x, component.y, component.z));
            const float squared_length = metal::length_squared(scaled);
        return present(scaled) && squared_length > 0.0F ? metal::clamp(metal::dot(scaled * metal::rsqrt(squared_length), float3(key.axis)), -1.0F, 1.0F) : NAN;
        }
        }
    };
    const float value = evaluated();
    output.write(float4(float3(metal::isnan(value) ? 0.0F : smootherstep(key.low, key.high, value)), 1.0F), position);
}
