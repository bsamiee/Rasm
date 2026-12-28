#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/neural_network.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "neural_network.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint neural_width [[function_constant(neural_constant_width)]];
constant bool neural_weighs [[function_constant(neural_constant_weighs)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto narrowed(const float4 value, const float gain) -> float4 {
    const float4 known = metal::select(value, 0.0F, metal::isnan(value));
    return metal::clamp(gain > 0.0F ? metal::copysign(metal::log2(1.0F + gain * metal::abs(known)), known) : known, -FLT_MAX, FLT_MAX);
}

inline auto widened(const float4 value, const float gain) -> float4 { return gain > 0.0F ? metal::copysign((metal::exp2(metal::abs(value)) - 1.0F) / gain, value) : value; }

template <int Width>
inline auto evaluated(const metal_neural_network network, device half* const weights, threadgroup half4* const features, threadgroup half4* const results) -> void {
    shading::Neural_network<Width>{{network, weights}}(reinterpret_cast<threadgroup half*>(features), reinterpret_cast<threadgroup half*>(results));
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_neural_weights(
    const device float* source [[buffer(0)]], device half* stored [[buffer(1)]], constant metal_neural_network& network [[buffer(2)]], const uint index [[thread_position_in_grid]]) {
    shading::Neural_weights{network, stored}.store(source, index);
}

[[kernel, required_threads_per_threadgroup(neural_group_width, neural_group_height, 1)]] void imaging_neural_pass(metal::array<metal::texture2d<float, metal::access::write>, neural_pictures> targets
    [[texture(0)]],
    metal::array<metal::texture2d<float, metal::access::sample>, neural_pictures> pictures [[texture(neural_pictures)]],
    constant Neural_pass& settings [[buffer(0)]],
    device half* weights [[buffer(1)]],
    threadgroup half4* scratch [[threadgroup(0)]],
    const uint row [[thread_index_in_threadgroup]]) {
    const metal_neural_network network = settings.network;
    const uint2 at = grid_position();
    const uint2 extent = texture_extent(targets[0]);
    const uint taps = settings.side * settings.side;
    const uint planes = metal::min(settings.pictures, uint(neural_pictures));
    const uint fours = network.inputs / 4U;
    const float2 place = shading::sample_position(at) / float2(extent);
    const auto near = [&](const uint picture, const uint tap) {
        constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
        constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const float2 beside = (float2(uint2(tap % settings.side, tap / settings.side)) - float(settings.side / 2U)) * settings.spacing;
        const bool aligned = metal::all(texture_extent(pictures[picture]) == extent) && metal::fract(settings.spacing) == 0.0F;
        return aligned ? pictures[picture].read(edge, int2(at) + int2(beside)) : pictures[picture].sample(smooth, place + beside / float2(extent), metal::level(0.0F));
    };
    const auto feature = [&](const uint index) {
        const uint picture = index % planes;
        const float4 value = narrowed(near(picture, index / planes), picture == 0U ? settings.narrowing : 0.0F);
        return half4(metal::clamp(value, -float(HALF_MAX), float(HALF_MAX)));
    };
    each(Steps<neural_inputs / 4U>(fours), [&](const uint index) {
        scratch[row * fours + index] = index < taps * planes ? feature(index) : index == taps * planes ? half4(half2(place), half2(0.0H)) : half4(0.0H);
    });
    metal::simdgroup_barrier(metal::mem_flags::mem_threadgroup);
    threadgroup half4* const results = scratch + fours * neural_rows;
    neural_width == 64U ? evaluated<64>(network, weights, scratch, results) : evaluated<32>(network, weights, scratch, results);

    const threadgroup half4* const result = results + row * neural_width / 4U;
    const float4 center = near(0U, taps / 2U);
    const auto weighed = [&] {
        const auto score = [&](const uint tap) { return float(result[tap / 4U][tap % 4U]); };
        const Steps<2U * neural_rows> steps(metal::min(taps, neural_width));
        const float peak = fold(steps, -INFINITY, [&](const uint tap, const float held) { return metal::max(held, score(tap)); });
        const auto [sum, total] = fold(steps, metal::float2x4(0.0F), [&](const uint tap, const metal::float2x4 held) {
            const float4 color = near(0U, tap);
            const float share = metal::exp(score(tap) - peak);
            return present(color) && present(share) ? held + metal::float2x4(share * color, float4(share)) : held;
        }).columns;
        const float4 mean = sum / total;
        targets[0].write(settings.kept < 1.0F && total.x > 0.0F ? present(center) ? metal::mix(mean, center, settings.kept) : mean : center, at);
    };
    const auto written = [&] {
        const float4 carried = settings.kept * narrowed(center, settings.narrowing);
        each(Steps<neural_pictures>(metal::min(settings.targets, neural_width / 4U)), [&](const uint four) {
            const bool leading = four == 0U;
            targets[four].write(widened(float4(result[four]) + (leading ? carried : 0.0F), leading ? settings.widening : 0.0F), at);
        });
    };
    metal::all(at < extent) ? (neural_weighs ? weighed() : written()) : void();
}

[[kernel]] void imaging_bilateral_grid(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d_array<float, metal::access::sample> grid [[texture(2)]],
    constant Affine_grid& parameters [[buffer(0)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 at = grid_position();
    const float4 color = source.read(at);
    const auto graded = [&] {
        const float2 place = shading::sample_position(at) / float2(texture_extent(output));
        const float last = float(grid.get_array_size() / 2U - 1U);
        const float light = parameters.light(color);
        const float depth = last * metal::saturate(safe_div(light - parameters.range.x, parameters.range.y - parameters.range.x));
        const float lower = metal::floor(depth);
        const auto coefficient = [&](const uint part) {
            const auto slice = [&](const float level) { return grid.sample(smooth, place, 2U * uint(level) + part).rgb; };
            return metal::mix(slice(lower), slice(metal::min(lower + 1.0F, last)), depth - lower);
        };
        const float3 gain = metal::exp2(metal::clamp(coefficient(0U), parameters.stops.x, parameters.stops.y));
        return float4(metal::mix(color.rgb, metal::fma(color.rgb, gain, coefficient(1U) * color.a), parameters.strength), color.a);
    };
    output.write(parameters.strength > 0.0F && color.a > 0.0F ? graded() : color, at);
}
