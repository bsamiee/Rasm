#include <metal_stdlib>

#include "graphics/imaging/analysis/keys.h"
#include "graphics/imaging/color/grading.h"
#include "graphics/imaging/grid.h"
#include "graphics/shading/color.h"
#include "graphics/shading/projections.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto light_stops(const float light) -> float { return metal::log2(metal::max(light, 1e-6F)); }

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
    const auto level = [&](const metal::texture2d<float, metal::access::read> blurred) {
        const float light = metal::dot(blurred.read(position).rgb, luminance);
        return metal::isfinite(light) ? light_stops(light) : NAN;
    };
    const float center = level(frame);
    const float4 levels = float4(level(finest), level(fine), level(coarse), level(coarsest));
    const float4 raised = float4(center, levels.xyz) - levels;
    const float prominence = metal::max(metal::max(raised.x, raised.y), metal::max(raised.z, raised.w));
    const float peak = brightest.read(uint2(0U)).r;
    const float below = light_stops(peak) - center;
    const float blob = smootherstep(key.stops - 0.35F, key.stops + 0.35F, prominence);
    const float near = key.within > 0.0F ? 1.0F - smootherstep(0.35F * key.within, key.within, below) : float(below <= 0.0F);
    output.write(float4(float3(present(levels) && metal::isfinite(center) && metal::isfinite(peak) ? blob * near : 0.0F), 1.0F), position);
}

[[kernel]] void level_key(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    constant Level_key& key [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const float4 texel = frame.read(position);
    const float3 rgb = unpremultiply_translucent(texel).rgb;
    const auto extracted = [&]() -> float {
        const float high = metal::max3(rgb.r, rgb.g, rgb.b);
        switch (key.channel) {
        case level_channel_code_luma:
            return metal::dot(rgb, float3(key.luminance));
        case level_channel_code_color:
            return metal::length(metal::max(rgb, 0.0F)) * 0.57735027F;
        case level_channel_code_hue:
            return metal::fract(hexcone_hue(rgb));
        case level_channel_code_saturation:
            return high > 1e-6F ? metal::saturate((high - metal::min3(rgb.r, rgb.g, rgb.b)) / high) : 0.0F;
        case level_channel_code_value:
            return high;
        case level_channel_code_alpha:
            return texel.a;
        }
    };
    const auto response = [&]() -> float {
        const float value = extracted();
        const bool has_low = metal::isfinite(key.low);
        const bool has_high = metal::isfinite(key.high);
        const bool is_hue = key.channel == level_channel_code_hue;
        const auto window = [&] {
            const float width = key.high - key.low;
            const float radius = 0.5F * metal::select(metal::fract(width), 1.0F, width >= 1.0F);
            const float offset = value - key.low - radius;
            const float outside = metal::abs(offset - metal::rint(offset)) - radius;
            const float span = 0.125F * key.softness;
            return span > 0.0F ? 1.0F - smootherstep(0.0F, span, outside) : float(outside <= 0.0F);
        };
        const auto above = [&](const float bound) {
            const bool logarithmic = !is_hue && key.channel != level_channel_code_saturation && key.channel != level_channel_code_alpha;
            const bool in_stops = logarithmic && bound > 0.0F;
            const float delta = in_stops ? light_stops(value) - metal::log2(bound) : value - bound;
            const float span = in_stops ? 0.75F * key.softness : logarithmic ? metal::max(0.05F * key.softness, 1e-5F) : 0.25F * key.softness;
            return key.softness > 0.0F ? smootherstep(-span, span, delta) : float(delta >= 0.0F);
        };
        return !metal::isfinite(value) ? 0.0F : is_hue && has_low && has_high ? window() : (has_low ? above(key.low) : 1.0F) * (has_high ? 1.0F - above(key.high) : 1.0F);
    };
    const float coverage = (key.channel == level_channel_code_alpha || present(rgb)) ? response() : 0.0F;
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
            return present(sample) && squared_length > 1e-6F ? metal::dot(scaled * metal::rsqrt(squared_length), float3(key.axis)) : NAN;
        }
        }
    };
    const float value = evaluated();
    output.write(float4(float3(metal::isnan(value) ? 0.0F : smootherstep(key.low, key.high, value)), 1.0F), position);
}
