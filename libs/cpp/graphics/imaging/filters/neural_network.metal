#include <metal_stdlib>

#include "graphics/imaging/filters/neural_network.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto narrowed(const float4 value, const float gain) -> float4 {
    const float4 known = metal::select(value, 0.0F, metal::isnan(value));
    return metal::clamp(gain > 0.0F ? metal::copysign(metal::log2(1.0F + gain * metal::abs(known)), known) : known, -FLT_MAX, FLT_MAX);
}

inline auto widened(const float4 value, const float gain) -> float4 { return gain > 0.0F ? metal::copysign((metal::exp2(metal::abs(value)) - 1.0F) / gain, value) : value; }

template <typename Input, typename Weights, typename Operation, typename Bias, typename Output, typename Accumulate>
inline void activated(const Operation operation, Bias bias, Output output, const float slope, const Accumulate accumulate) {
    auto values = operation.template get_destination_cooperative_tensor<Input, Weights, float>();
    values.load(bias);
    accumulate(operation, values);
    shading::activate<uint(feature_channels * feature_width * feature_height)>(values, slope);
    values.store(output);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [WEIGHTS]

template <typename Format>
[[kernel]] void neural_weights(const device float* source [[buffer(0)]],
    device uchar* stored [[buffer(1)]],
    constant metal_neural_network& network [[buffer(2)]],
    const uint block [[thread_position_in_grid]]) {
    shading::Neural_weights<Format>{network, stored}.store(source, block);
}

INSTANTIATE_KERNEL("neural_weights_half", neural_weights, half);
INSTANTIATE_KERNEL("neural_weights_fp8_e4m3", neural_weights, metal::metal_fp8_e4m3_format);
INSTANTIATE_KERNEL("neural_weights_fp8_e5m2", neural_weights, metal::metal_fp8_e5m2_format);
INSTANTIATE_KERNEL("neural_weights_fp4", neural_weights, metal::metal_fp4_e2m1_format);

// --- [PICTURES]

template <typename Format, int Width, bool Weighing>
[[kernel, required_threads_per_threadgroup(8, 4, 1)]] void neural_pass(metal::array<metal::texture2d<float, metal::access::write>, neural_pictures> targets [[texture(0)]],
    metal::array<metal::texture2d<float, metal::access::read>, neural_pictures> pictures [[texture(neural_pictures)]],
    constant Neural_pass& settings [[buffer(0)]],
    device uchar* weights [[buffer(1)]],
    threadgroup half4* features [[threadgroup(0)]],
    const uint row [[thread_index_in_threadgroup]]) {
    threadgroup half4 results[shading::Neural_network<Format, Width>::rows * Width / 4];
    const uint2 at = grid_position();
    const uint taps = settings.side * settings.side;
    const uint planes = metal::min(settings.pictures, uint(neural_pictures));
    const uint fours = settings.network.inputs / 4U;
    const auto near = [&](const uint picture, const uint tap) {
        const int2 place = int2(uint2(tap % settings.side, tap / settings.side)) - int(settings.side / 2U);
        return clamped(pictures[picture], int2(at) + place * int(settings.spacing));
    };
    const auto feature = [&](const uint index) {
        const uint picture = index % planes;
        const float4 value = narrowed(near(picture, index / planes), picture == 0U ? settings.narrowing : 0.0F);
        return half4(metal::clamp(value, -float(HALF_MAX), float(HALF_MAX)));
    };
    each(Steps<neural_inputs / 4U>(fours), [&](const uint index) { features[row * fours + index] = index < taps * planes ? feature(index) : half4(0.0H); });
    metal::simdgroup_barrier(metal::mem_flags::mem_threadgroup);
    shading::Neural_network<Format, Width>{{settings.network, weights}}(reinterpret_cast<threadgroup half*>(features), reinterpret_cast<threadgroup half*>(results));

    const threadgroup half4* const result = results + row * uint(Width / 4);
    const float4 center = near(0U, taps / 2U);
    const auto weighed = [&] {
        const auto score = [&](const uint tap) { return float(result[tap / 4U][tap % 4U]); };
        const Steps<uint(Width)> steps(taps);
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
        each(Steps<uint(Width) / 4U>(settings.targets), [&](const uint four) {
            const bool leading = four == 0U;
            targets[four].write(widened(float4(result[four]) + (leading ? carried : 0.0F), leading ? settings.widening : 0.0F), at);
        });
    };
    Weighing ? weighed() : written();
}

#define INSTANTIATE_NEURAL_PASSES(name, ...)                               \
    INSTANTIATE_KERNEL("neural_values_32_" name, neural_pass, __VA_ARGS__, 32, false); \
    INSTANTIATE_KERNEL("neural_values_64_" name, neural_pass, __VA_ARGS__, 64, false); \
    INSTANTIATE_KERNEL("neural_filter_32_" name, neural_pass, __VA_ARGS__, 32, true); \
    INSTANTIATE_KERNEL("neural_filter_64_" name, neural_pass, __VA_ARGS__, 64, true)

INSTANTIATE_NEURAL_PASSES("half", half);
INSTANTIATE_NEURAL_PASSES("fp8_e4m3", metal::metal_fp8_e4m3_format);
INSTANTIATE_NEURAL_PASSES("fp8_e5m2", metal::metal_fp8_e5m2_format);
INSTANTIATE_NEURAL_PASSES("fp4", metal::metal_fp4_e2m1_format);

// --- [LAYERS]

[[kernel]] void dense_layer(metal::tensor<device float, metal::dextents<int, 2>> input [[buffer(0)]],
    metal::tensor<device float, metal::dextents<int, 2>> weights [[buffer(2)]],
    metal::tensor<device float, metal::dextents<int, 1>> bias [[buffer(3)]],
    metal::tensor<device float, metal::dextents<int, 2>> output [[buffer(4)]],
    constant float& slope [[buffer(5)]],
    const uint2 tile [[threadgroup_position_in_grid]]) {
    constexpr auto shape = mpp::tensor_ops::matmul2d_descriptor(
        feature_width * feature_height, feature_channels, int(metal::dynamic_extent), false, false, false, mpp::tensor_ops::matmul2d_descriptor::mode::multiply_accumulate);
    const int2 first = int2(tile) * int2(shape.n, shape.m);
    auto rows = input.slice(0, first.y);
    auto columns = weights.slice(first.x, 0);
    activated<decltype(rows), decltype(columns)>(
        mpp::tensor_ops::matmul2d<shape, metal::execution_simdgroups<feature_simdgroups>>{}, bias.slice(first.x), output.slice(first.x, first.y), slope, [&](const auto operation, auto& values) {
            operation.run(rows, columns, values);
        });
}

[[kernel]] void convolution_layer(metal::tensor<device float, metal::dextents<int, 4>> input [[buffer(0)]],
    metal::tensor<device float, metal::dextents<int, 4>> weights [[buffer(2)]],
    metal::tensor<device float, metal::dextents<int, 1>> bias [[buffer(3)]],
    metal::tensor<device float, metal::dextents<int, 4>> output [[buffer(4)]],
    constant float& slope [[buffer(5)]],
    const uint3 tile [[threadgroup_position_in_grid]]) {
    constexpr auto shape = mpp::tensor_ops::convolution2d_descriptor(int4(feature_channels, feature_width, feature_height, 1),
        int4(feature_inputs, feature_width + feature_kernel - 1, feature_height + feature_kernel - 1, 1),
        int2(feature_kernel),
        mpp::tensor_ops::convolution2d_activation_layout::nhwc,
        mpp::tensor_ops::convolution2d_weights_layout::hwio,
        int2(1),
        int2(1),
        1,
        false,
        mpp::tensor_ops::convolution2d_descriptor::mode::multiply_accumulate);
    const int batches = output.get_extent(3);
    const int layer = int(tile.z) % batches;
    const int channel = (int(tile.z) / batches) * shape.destination_dimensions.x;
    const int2 first = int2(tile.xy) * shape.destination_dimensions.yz;
    mpp::tensor_ops::convolution2d<shape, metal::execution_simdgroups<feature_simdgroups>> convolution;
    convolution.set_offsets(shape.kernel_dimensions / 2);
    const auto spatial = [&](const auto operation, auto& values) {
        each(Steps<feature_banks>(uint((input.get_extent(0) - 1) / shape.source_dimensions.x + 1)), [&](const uint index) __attribute__((noinline)) {
            const int start = int(index) * shape.source_dimensions.x;
            auto patch = input.slice(start, first.x, first.y, layer);
            auto bank = weights.slice(channel, start, 0, 0);
            operation.run(patch, bank, values);
        });
    };
    activated<decltype(input), decltype(weights)>(convolution, bias.slice(channel), output.slice(channel, first.x, first.y, layer), slope, spatial);
}
