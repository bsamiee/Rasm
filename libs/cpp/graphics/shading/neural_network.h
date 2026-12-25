#pragma once

#include "parameter.h"
#include "primitives.h"

#ifdef __METAL_VERSION__
#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>

#include <metal_packed_numeric>
#include <metal_tensor>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { neural_block = 32, neural_products = 16, neural_inputs = 448, neural_alignment = 128, neural_half_bits = 16 };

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

static inline uint32_t neural_row_bytes(const metal_neural_network network, const uint32_t bits) {
    return (neural_columns(network) * bits / 8U + neural_alignment - 1U) / neural_alignment * neural_alignment;
}

static inline uint32_t neural_scale_offset(const metal_neural_network network, const uint32_t bits) { return neural_row_bytes(network, bits) * network.width; }

static inline uint32_t neural_bias_offset(const metal_neural_network network, const uint32_t bits) {
    const uint32_t scales = neural_scale_offset(network, bits);
    return scales + (bits < neural_half_bits ? scales * 8U / bits / neural_block : 0U);
}

static inline uint32_t neural_weight_bytes(const metal_neural_network network, const uint32_t bits) {
    return neural_bias_offset(network, bits) + (network.hidden + 1U) * network.width * neural_half_bits / 8U;
}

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

template <typename Format>
struct Neural_weights {
    metal_neural_network shape;
    device uchar* stored;

    static constexpr constant bool scaled = metal::is_numeric_format_v<Format>;
    static constexpr constant bool four_bits = metal::is_same_v<Format, metal::metal_fp4_e2m1_format>;
    static constexpr constant uint bits = four_bits ? 4U : scaled ? 8U : uint(neural_half_bits);
    static constexpr constant float largest = four_bits ? 0x1.8p+2F : metal::is_same_v<Format, metal::metal_fp8_e5m2_format> ? 0x1.Cp+15F : 0x1.Cp+8F;

    auto products() const {
        using Scales = metal::tensor_blockwise<metal::tensor_plane_scales, device metal::metal_fp8_ue8m0_format, neural_block, 1>;
        const int columns = int(neural_row_bytes(shape, bits) * 8U / bits);
        const metal::dextents<int, 2> extents(columns, int(shape.width));
        const metal::array<int, 2> strides{{1, columns}};
        if constexpr (scaled) {
            return metal::tensor<device Format, metal::dextents<int, 2>, metal::tensor_inline, Scales>(stored, extents, strides, Scales(stored + neural_scale_offset(shape, bits)));
        } else {
            return metal::tensor<device half, metal::dextents<int, 2>, metal::tensor_inline>(reinterpret_cast<device half*>(stored), extents, strides);
        }
    }

    auto biases(const uint product) const -> device half* { return reinterpret_cast<device half*>(stored + neural_bias_offset(shape, bits)) + product * shape.width; }

    auto store(const device float* const source, const uint block) const -> void {
        const uint first = block * neural_block;
        const uint columns = neural_columns(shape);
        const device float* const values = source + first;
        const auto matrix = products();
        const auto biased = [&] { each(Steps<neural_block>(), [&](const uint lane) { biases(0U)[first - columns * shape.width + lane] = half(values[lane]); }); };
        const auto multiplied = [&] {
            if constexpr (scaled) {
                constexpr int zero = 127;
                const int2 at(int(first % columns), int(first / columns));
                const float peak = fold(Steps<neural_block>(), 0.0F, [&](const uint lane, const float held) { return metal::max(held, metal::abs(values[lane])); });
                const int exponent = peak > 0.0F ? metal::clamp(int(metal::ceil(metal::log2(peak / largest))), -zero, zero) : 0;
                const float gain = metal::exp2(-float(exponent));
                const auto packed = [&](const uint start, const auto... lane) { return metal::pack<Format>(metal::vec<float, 8>((values[start + lane] * gain)...)); };
                matrix.template set<metal::tensor_plane_scales, uchar>(uchar(exponent + zero), at.x / int(neural_block), at.y);
                each(Steps<neural_block / 8U>(), [&](const uint group) { matrix.set(packed(group * 8U, 0U, 1U, 2U, 3U, 4U, 5U, 6U, 7U), at.x + int(group * 8U), at.y); });
            } else {
                each(Steps<neural_block>(), [&](const uint lane) { matrix.set(half(values[lane]), int((first + lane) % columns), int((first + lane) / columns)); });
            }
        };
        first < columns * shape.width ? multiplied() : biased();
    }
};

// --- [EVALUATION]

template <typename Format, int Width>
struct Neural_network {
    Neural_weights<Format> weights;

    using Vector = metal::array<half4, uint(Width) / 4U>;
    static constexpr constant int rows = 32;

    auto slope(const uint product) const -> half { return product < weights.shape.hidden ? half(weights.shape.slope) : 1.0H; }

    auto operator()(threadgroup half* const features, threadgroup half* const results) const -> void {
        constexpr auto layout = mpp::tensor_ops::matmul2d_descriptor(rows, Width, Width, false, true, true, mpp::tensor_ops::matmul2d_descriptor::mode::multiply_accumulate);
        const mpp::tensor_ops::matmul2d<layout, metal::execution_simdgroup> operation;
        const auto matrix = weights.products();
        const auto input = metal::tensor<threadgroup half, metal::dextents<int, 2>, metal::tensor_inline>(features, metal::dextents<int, 2>(int(weights.shape.inputs), rows));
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
                auto next = operation.template get_left_input_cooperative_tensor<half, Format, half>();
                sums.store(output);
                metal::simdgroup_barrier(metal::mem_flags::mem_threadgroup);
                next.load(output);
                metal::simdgroup_barrier(metal::mem_flags::mem_threadgroup);
                return next;
            };
            return operation.template is_compatible_as_left_input<half, Format, half>(sums) ? operation.template get_left_input_cooperative_tensor<half, Format, half>(sums) : reloaded();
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
    auto operator()(const metal::array<half4, Fours> features) const -> Vector {
        static_assert(metal::is_same_v<Format, half>, "one thread multiplies half weights alone");
        const auto matrix = weights.products();
        const auto product = [&](auto held, const uint index, const int column) {
            constexpr int read = int(sizeof(held) / sizeof(half));
            constexpr auto layout = mpp::tensor_ops::matmul2d_descriptor(1, Width, read, false, true, true, mpp::tensor_ops::matmul2d_descriptor::mode::multiply_accumulate);
            Vector sums = *reinterpret_cast<const device Vector*>(weights.biases(index));
            auto left = metal::tensor<thread half, metal::extents<int, read, 1>, metal::tensor_inline>(reinterpret_cast<thread half*>(&held), metal::extents<int, read, 1>());
            auto right = matrix.template slice<read, Width>(column, 0);
            auto target = metal::tensor<thread half, metal::extents<int, Width, 1>, metal::tensor_inline>(reinterpret_cast<thread half*>(&sums), metal::extents<int, Width, 1>());
            mpp::tensor_ops::matmul2d<layout, metal::execution_thread>{}.run(left, right, target);
            each(Steps<uint(Width) / 4U>(), [&](const uint four) { sums[four] = leaky(sums[four], slope(index)); });
            return sums;
        };
        return fold(Steps<neural_products - 1U>(weights.shape.hidden), product(features, 0U, 0), [&](const uint index, const Vector held) {
            return product(held, index + 1U, int(weights.shape.inputs) + int(index) * Width);
        });
    }
};

}
#endif
