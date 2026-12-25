#include <metal_stdlib>

#include "graphics/imaging/filters/neural_network.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/sampling.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint neural_bits [[function_constant(neural_constant_bits)]];
constant uint neural_width [[function_constant(neural_constant_width)]];
constant bool neural_weighs [[function_constant(neural_constant_weighs)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto narrowed(const float4 value, const float gain) -> float4 {
    const float4 known = metal::select(value, 0.0F, metal::isnan(value));
    return metal::clamp(gain > 0.0F ? metal::copysign(metal::log2(1.0F + gain * metal::abs(known)), known) : known, -FLT_MAX, FLT_MAX);
}

inline auto widened(const float4 value, const float gain) -> float4 { return gain > 0.0F ? metal::copysign((metal::exp2(metal::abs(value)) - 1.0F) / gain, value) : value; }

template <typename Format, int Width>
inline auto evaluated(const metal_neural_network network, device uchar* const weights, threadgroup half4* const features, threadgroup half4* const results) -> void {
    shading::Neural_network<Format, Width>{{network, weights}}(reinterpret_cast<threadgroup half*>(features), reinterpret_cast<threadgroup half*>(results));
}

template <template <typename> class Run, typename... Values>
inline auto stored_as(const Values... values) -> void {
    neural_bits == 4U ? Run<metal::metal_fp4_e2m1_format>{}(values...) : neural_bits == 8U ? Run<metal::metal_fp8_e4m3_format>{}(values...) : Run<half>{}(values...);
}

template <typename Format>
struct Packing {
    auto operator()(const metal_neural_network network, device uchar* const stored, const device float* const source, const uint block) const -> void {
        shading::Neural_weights<Format>{network, stored}.store(source, block);
    }
};

template <typename Format>
struct Evaluation {
    template <typename... Values>
    auto operator()(const Values... values) const -> void {
        neural_width == 64U ? evaluated<Format, 64>(values...) : evaluated<Format, 32>(values...);
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void neural_weights(const device float* source [[buffer(0)]],
    device uchar* stored [[buffer(1)]],
    constant metal_neural_network& network [[buffer(2)]],
    const uint block [[thread_position_in_grid]]) {
    const metal_neural_network shape = network;
    stored_as<Packing>(shape, stored, source, block);
}

[[kernel, required_threads_per_threadgroup(8, 4, 1)]] void neural_pass(metal::array<metal::texture2d<float, metal::access::write>, neural_pictures> targets [[texture(0)]],
    metal::array<metal::texture2d<float, metal::access::sample>, neural_pictures> pictures [[texture(neural_pictures)]],
    constant Neural_pass& settings [[buffer(0)]],
    device uchar* weights [[buffer(1)]],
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
    threadgroup half4* const results = scratch + fours * neural_block;
    stored_as<Evaluation>(network, weights, scratch, results);

    const threadgroup half4* const result = results + row * neural_width / 4U;
    const float4 center = near(0U, taps / 2U);
    const auto weighed = [&] {
        const auto score = [&](const uint tap) { return float(result[tap / 4U][tap % 4U]); };
        const Steps<2U * neural_block> steps(metal::min(taps, neural_width));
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
    neural_weighs ? weighed() : written();
}
