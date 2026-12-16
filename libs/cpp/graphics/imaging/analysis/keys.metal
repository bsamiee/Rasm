#include <metal_stdlib>

#include "graphics/imaging/analysis/keys.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto light_stops(const float3 color, const float3 luminance) -> float { return metal::log2(metal::max(metal::dot(color, luminance), 1e-6F)); }

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void sky_key(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    constant Sky_key& key [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    constexpr uint samples = 64U;
    const uint2 extent = texture_extent(frame);
    const float2 band = float2(extent) * float2(1.0F, key.band);
    const float3 luminance = float3(key.luminance);
    const uint active = metal::simd_sum(1U);
    const uint rank = metal::simd_prefix_exclusive_sum(1U);
    const auto averaged = [&](const auto& self, const float sum, const uint index) -> float {
        const float2 point = metal::fract(0.5F + float(index) * float2(0.7548777F, 0.5698403F));
        const uint2 sample = metal::min(uint2(point * band), extent - 1U);
        return index < samples ? self(self, sum + light_stops(frame.read(sample).rgb, luminance), index + active) : sum;
    };
    const float3 color = frame.read(position).rgb;
    const float reference = metal::simd_sum(averaged(averaged, 0.0F, rank)) / float(samples);
    const float stops = light_stops(color, luminance) - reference;
    const float2 bounds = float2(key.below, key.above);
    const float2 edges = metal::smoothstep(bounds - 0.5F, bounds + 0.5F, float2(stops));
    const float green = metal::smoothstep(1.05F, 1.25F, safe_div(color.g, metal::max(color.r, color.b)));
    output.write(float4(float3(edges.x * (1.0F - edges.y) * (1.0F - green)), 1.0F), position);
}

[[kernel]] void sky_sweep(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> mask [[texture(1)]],
    metal::texture2d<float, metal::access::read> reached [[texture(2)]],
    constant Sky_sweep& sweep [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const bool across = sweep.axis == 0U;
    const uint2 extent = texture_extent(output);
    const uint length = across ? extent.x : extent.y;
    const uint line = across ? position.y : position.x;
    const auto at = [&](const uint index) { return across ? uint2(index, line) : uint2(line, index); };
    const auto inside = [&](const uint index) { return mask.read(at(index)).r > 0.5F; };
    const auto lit = [&](const uint index) { return reached.read(at(index)).r > 0.5F || at(index).y == 0U; };
    const auto ended = [&](const auto& self, const uint index, const bool found) -> uint2 {
        return index < length && inside(index) ? self(self, index + 1U, found || lit(index)) : uint2(index, uint(found));
    };
    const auto painted = [&](const auto& self, const uint index, const uint last, const float value) -> uint {
        output.write(float4(float3(value), 1.0F), at(index));
        return index + 1U < last ? self(self, index + 1U, last, value) : last;
    };
    const auto swept = [&](const auto& self, const uint index) -> uint {
        const uint2 run = ended(ended, index, false);
        const uint next = painted(painted, index, metal::max(run.x, index + 1U), float(run.x > index && run.y != 0U));
        return next < length ? self(self, next) : next;
    };
    static_cast<void>((across ? position.x : position.y) == 0U ? swept(swept, 0U) : 0U);
}

[[kernel]] void peak_key(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    metal::texture2d<float, metal::access::read> finest [[texture(2)]],
    metal::texture2d<float, metal::access::read> fine [[texture(3)]],
    metal::texture2d<float, metal::access::read> coarse [[texture(4)]],
    metal::texture2d<float, metal::access::read> coarsest [[texture(5)]],
    metal::texture2d<float, metal::access::read> brightest [[texture(6)]],
    constant Peak_key& key [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float3 luminance = float3(key.luminance);
    const auto level = [&](const metal::texture2d<float, metal::access::read> blurred) { return light_stops(blurred.read(position).rgb, luminance); };
    const float4 levels = float4(level(finest), level(fine), level(coarse), level(coarsest));
    const float3 raised = levels.xyz - levels.yzw;
    const float below = metal::log2(metal::max(brightest.read(uint2(0U)).r, 1e-6F)) - level(frame);
    const float blob = metal::smoothstep(key.stops - 0.25F, key.stops + 0.25F, metal::max3(raised.x, raised.y, raised.z));
    const float near = key.within > 0.0F ? 1.0F - metal::smoothstep(0.5F * key.within, key.within, below) : float(below <= 0.0F);
    output.write(float4(float3(blob * near), 1.0F), position);
}
