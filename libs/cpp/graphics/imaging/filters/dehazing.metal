#include <metal_stdlib>

#include "graphics/imaging/filters/dehazing.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler half_step(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
constexpr constant uint airlight_side = 32U;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel, required_threads_per_threadgroup(airlight_side, airlight_side, 1U)]] void airlight(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> input [[texture(1)]],
    constant Airlight& parameters [[buffer(0)]],
    const uint2 cell [[thread_position_in_threadgroup]],
    const uint index [[thread_index_in_threadgroup]]) {
    constexpr uint cells = airlight_side * airlight_side;
    constexpr uint taps = 8U;
    threadgroup float4 lights[cells];
    const float2 extent = float2(texture_extent(input));
    const float2 stride = extent / float(airlight_side * taps);
    struct Cell {
        float4 light;
        float2 stops;
        float veil;
    };
    const Cell seen = fold(Steps<taps * taps>(), Cell{float4(0.0F), float2(0.0F), INFINITY}, [&](const uint tap, const Cell held) {
        const float4 color = unpremultiply(input.sample(half_step, shading::sample_position(cell * taps + uint2(tap % taps, tap / taps)) * stride));
        const bool usable = color.a > 0.0F && metal::max3(color.r, color.g, color.b) < parameters.clipping;
        const float stop = metal::log2(metal::max(color.r + color.g + color.b, FLT_MIN));
        return usable ? Cell{held.light + float4(color.rgb, 1.0F), held.stops + float2(stop, stop * stop), metal::min(held.veil, metal::min3(color.r, color.g, color.b))} : held;
    });
    const auto placed = [&] {
        const float2 stops = seen.stops / seen.light.a;
        const float texture = metal::max(metal::fma(-stops.x, stops.x, stops.y), 0.0F) / (parameters.smoothness * parameters.smoothness);
        return float4(seen.light.rgb / seen.light.a, metal::fma(parameters.selectivity, metal::log2(metal::max(seen.veil, FLT_MIN)), -0.5F * M_LOG2E_F * texture));
    };
    lights[index] = seen.light.a > 0.0F ? placed() : float4(0.0F, 0.0F, 0.0F, -INFINITY);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const float2 reach = extent / (metal::min(extent.x, extent.y) * parameters.spread * float(airlight_side));
    struct Direction {
        float4 light;
        float peak;
    };
    const Direction air = fold(Steps<cells>(), Direction{float4(0.0F), -INFINITY}, [&](const uint other, const Direction held) {
        const float4 light = lights[other];
        const float2 offset = (float2(uint2(other % airlight_side, other / airlight_side)) - float2(cell)) * reach;
        const float score = light.a - 2.0F * metal::log2(1.0F + metal::length_squared(offset));
        const float peak = metal::max(held.peak, score);
        const auto joined = [&] { return held.light * metal::exp2(held.peak - peak) + float4(light.rgb, 1.0F) * metal::exp2(score - peak); };
        return Direction{metal::isfinite(peak) ? joined() : held.light, peak};
    });
    output.write(float4(air.light.a > 0.0F ? air.light.rgb / air.light.a : float3(1.0F), 1.0F), cell);
}

[[kernel]] void depth_veil(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> depth [[texture(1)]],
    constant Depth_veil& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float distance = depth.read(position).r;
    output.write(float4(surface_depth(distance) ? optical_coverage(distance * parameters.density) : 0.0F, 0.0F, 0.0F, 1.0F), position);
}
