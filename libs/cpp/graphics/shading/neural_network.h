#pragma once

#include "parameter.h"
#include "primitives.h"

#ifdef __METAL_VERSION__

#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>

#include <metal_tensor>

#include "graphics/shading/numerics/iteration.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { neural_rows = 32, neural_products = 16, neural_inputs = 448, neural_alignment = 128, neural_weight_size = 2 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct metal_neural_network {
    uint32_t inputs MEANING("Numbers the first product reads, a multiple of the width up to 448, or of 16 for one thread");
    uint32_t width MEANING("Numbers every product returns, 32 or 64");
    uint32_t hidden MEANING("Products after the first, at most 15");
    float slope MEANING("Share of a negative sum that passes between products");
} metal_neural_network;

static_assert(sizeof(metal_neural_network) == 16U && alignof(metal_neural_network) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline uint32_t neural_columns(const metal_neural_network network) { return network.inputs + network.hidden * network.width; }

static inline uint32_t neural_weight_count(const metal_neural_network network) { return (neural_columns(network) + network.hidden + 1U) * network.width; }

static inline uint32_t neural_row_weights(const metal_neural_network network) {
    const uint32_t aligned = neural_alignment / neural_weight_size;
    return (neural_columns(network) + aligned - 1U) / aligned * aligned;
}

static inline uint32_t neural_stored_count(const metal_neural_network network) { return (neural_row_weights(network) + network.hidden + 1U) * network.width; }

#ifdef __METAL_VERSION__
namespace shading {

// --- [ACTIVATION]

template <typename T, typename Scalar = metal::make_scalar_t<T>>
static inline auto leaky(const T value, const Scalar slope) -> T {
    return metal::select(value, slope == Scalar(0) ? T(0) : value * slope, value < T(0));
}

template <uint Most, typename Sums, typename Scalar>
static inline auto activate(thread Sums& sums, const Scalar slope) -> void {
    each(Steps<Most>(slope == Scalar(1) ? 0U : uint(sums.get_capacity())), [&](const uint lane) { sums.set(short(lane), leaky(sums.get(short(lane)), slope)); });
}

// --- [WEIGHTS]

struct Neural_weights {
    metal_neural_network shape;
    device half* stored;

    auto products() const {
        const int columns = int(neural_row_weights(shape));
        return metal::tensor<device half, metal::dextents<int, 2>, metal::tensor_inline>(stored, metal::dextents<int, 2>(columns, int(shape.width)), metal::array<int, 2>{{1, columns}});
    }

    auto biases(const uint product) const -> device half* { return stored + (neural_row_weights(shape) + product) * shape.width; }

    auto store(const device float* const source, const uint index) const -> void {
        const uint columns = neural_columns(shape);
        const uint row = index / columns;
        stored[row < shape.width ? row * neural_row_weights(shape) + index % columns : (neural_row_weights(shape) - columns) * shape.width + index] = half(source[index]);
    }
};

// --- [EVALUATION]

template <int Width>
struct Neural_network {
    Neural_weights weights;

    static constexpr constant int rows = neural_rows;

    auto slope(const uint product) const -> half { return product < weights.shape.hidden ? half(weights.shape.slope) : 1.0H; }

    auto operator()(threadgroup half* const features, threadgroup half* const results) const -> void {
        constexpr auto layout = mpp::tensor_ops::matmul2d_descriptor(rows, Width, Width, false, true, true, mpp::tensor_ops::matmul2d_descriptor::mode::multiply_accumulate);
        const mpp::tensor_ops::matmul2d<layout, metal::execution_simdgroup> operation;
        const auto matrix = weights.products();
        const int inputs = int(weights.shape.inputs);
        const auto input = metal::tensor<threadgroup half, metal::dextents<int, 2>, metal::tensor_inline>(features, metal::dextents<int, 2>(inputs, rows), metal::array<int, 2>{{1, inputs}});
        const auto output = metal::tensor<threadgroup half, metal::extents<int, Width, rows>, metal::tensor_inline>(results, metal::extents<int, Width, rows>());

        const auto product = [&](const uint index, const auto accumulate) {
            auto sums = operation.template get_destination_cooperative_tensor<decltype(input), decltype(matrix), half>();
            sums.load(metal::tensor<device half, metal::extents<int, Width>, metal::tensor_inline>(weights.biases(index), metal::extents<int, Width>()));
            accumulate(sums);
            activate<uint(Width * rows)>(sums, slope(index));
            return sums;
        };
        const auto handed = [&](const thread auto& sums) {
            const auto reloaded = [&] {
                auto next = operation.template get_left_input_cooperative_tensor<half, half, half>();
                sums.store(output);
                metal::simdgroup_barrier(metal::mem_flags::mem_threadgroup);
                next.load(output);
                metal::simdgroup_barrier(metal::mem_flags::mem_threadgroup);
                return next;
            };
            return operation.template is_compatible_as_left_input<half, half, half>(sums) ? operation.template get_left_input_cooperative_tensor<half, half, half>(sums) : reloaded();
        };
        const auto first = product(0U, [&](thread auto& sums) {
            each(Steps<neural_inputs / uint(Width)>(weights.shape.inputs / uint(Width)), [&](const uint bank) {
                auto left = input.template slice<Width, rows>(int(bank) * Width, 0);
                auto right = matrix.template slice<Width, Width>(int(bank) * Width, 0);
                operation.run(left, right, sums);
            });
        });
        const auto last = fold(Steps<neural_products - 1U>(weights.shape.hidden), first, [&](const uint index, const thread auto& held) {
            auto left = handed(held);
            auto right = matrix.template slice<Width, Width>(int(weights.shape.inputs) + int(index) * Width, 0);
            return product(index + 1U, [&](thread auto& sums) { operation.run(left, right, sums); });
        });
        last.store(output);
        metal::simdgroup_barrier(metal::mem_flags::mem_threadgroup);
    }

    template <size_t Fours>
    auto operator()(const metal::array<half4, Fours> features) const -> metal::array<half4, uint(Width) / 4U> {
        const auto matrix = weights.products();
        const auto product = [&](auto held, const uint index, const int column) {
            constexpr int read = int(sizeof(held) / sizeof(half));
            constexpr auto layout = mpp::tensor_ops::matmul2d_descriptor(1, Width, read, false, true, true, mpp::tensor_ops::matmul2d_descriptor::mode::multiply_accumulate);
            metal::array<half4, uint(Width) / 4U> sums = *reinterpret_cast<const device metal::array<half4, uint(Width) / 4U>*>(weights.biases(index));
            auto left = metal::tensor<thread half, metal::extents<int, read, 1>, metal::tensor_inline>(reinterpret_cast<thread half*>(&held), metal::extents<int, read, 1>());
            auto right = matrix.template slice<read, Width>(column, 0);
            auto target = metal::tensor<thread half, metal::extents<int, Width, 1>, metal::tensor_inline>(reinterpret_cast<thread half*>(&sums), metal::extents<int, Width, 1>());
            mpp::tensor_ops::matmul2d<layout, metal::execution_thread>{}.run(left, right, target);
            each(Steps<uint(Width) / 4U>(), [&](const uint four) { sums[four] = leaky(sums[four], slope(index)); });
            return sums;
        };
        return fold(Steps<neural_products - 1U>(weights.shape.hidden), product(features, 0U, 0), [&](const uint index, const metal::array<half4, uint(Width) / 4U> held) {
            return product(held, index + 1U, int(weights.shape.inputs) + int(index) * Width);
        });
    }
};

}
#endif
