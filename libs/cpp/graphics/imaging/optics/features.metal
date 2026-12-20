#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>

#include <metal_stdlib>
#include <metal_tensor>

#include "graphics/imaging/optics/convolution.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Input, typename Weights, typename Operation, typename Bias, typename Output, typename Accumulate>
inline void activated(const Operation operation, Bias bias, Output output, const float slope, const Accumulate accumulate) {
    auto values = operation.template get_destination_cooperative_tensor<Input, Weights, float>();
    values.load(bias);
    accumulate(operation, values);
    each(0U, slope == 1.0F ? 0U : uint(values.get_capacity()), 1U, [&](const uint lane) {
        const short index = short(lane);
        const auto leaky_relu = [&] {
            const float value = values[index];
            return values[index] = value < 0.0F ? slope == 0.0F ? 0.0F : value * slope : value;
        };
        return values.is_valid_element(index) ? leaky_relu() : 0.0F;
    });
    values.store(output);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void dense_features(metal::tensor<device float, metal::dextents<int, 2>> input [[buffer(0)]],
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

[[kernel]] void spatial_features(metal::tensor<device float, metal::dextents<int, 4>> input [[buffer(0)]],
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
        each(0U, uint(input.get_extent(0)), uint(shape.source_dimensions.x), [&](const uint start) __attribute__((noinline)) {
            auto patch = input.slice(int(start), first.x, first.y, layer);
            auto bank = weights.slice(channel, int(start), 0, 0);
            operation.run(patch, bank, values);
        });
    };
    activated<decltype(input), decltype(weights)>(convolution, bias.slice(channel), output.slice(channel, first.x, first.y, layer), slope, spatial);
}
