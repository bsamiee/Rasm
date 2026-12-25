#pragma once

#include "parameter.h"
#include "primitives.h"

#ifdef __METAL_VERSION__
#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>

#include <metal_packed_numeric>
#include <metal_tensor>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { neural_block = 32, neural_products = 16, neural_alignment = 128 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct metal_neural_network {
    uint32_t inputs MEANING("Numbers the first product reads, a multiple of 32, or of 16 for one thread");
    uint32_t width MEANING("Numbers every product returns, 32 or 64");
    uint32_t hidden MEANING("Products after the first, at most 15");
    float slope MEANING("Share of a negative sum that passes between products");
} metal_neural_network;

static_assert(sizeof(metal_neural_network) == 16U && alignof(metal_neural_network) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline uint32_t neural_row_bytes(const metal_neural_network network, const uint32_t bits) {
    return ((network.inputs + network.hidden * network.width) * bits / 8U + neural_alignment - 1U) / neural_alignment * neural_alignment;
}

static inline uint32_t neural_scale_bytes(const metal_neural_network network, const uint32_t bits) { return bits < 16U ? neural_row_bytes(network, bits) * 8U / bits / neural_block : 0U; }

static inline uint32_t neural_bias_offset(const metal_neural_network network, const uint32_t bits) {
    return (neural_row_bytes(network, bits) + neural_scale_bytes(network, bits)) * network.width;
}

static inline uint32_t neural_weight_bytes(const metal_neural_network network, const uint32_t bits) {
    return neural_bias_offset(network, bits) + (network.hidden + 1U) * network.width * 16U / 8U;
}

#ifdef __METAL_VERSION__
namespace shading {

// --- [WEIGHTS]

template <typename Format>
struct Neural_format {
    static constexpr constant bool narrow = metal::is_same_v<Format, metal::metal_fp4_e2m1_format>;
    static constexpr constant bool wide = metal::is_same_v<Format, metal::metal_fp8_e5m2_format>;
    static constexpr constant uint bits = narrow ? 4U : 8U;
    static constexpr constant uint block = neural_block;
    static constexpr constant float largest = narrow ? 0x1.8p+2F : wide ? 0x1.Cp+15F : 0x1.Cp+8F;

    using scales = metal::tensor_blockwise<metal::tensor_plane_scales, device metal::metal_fp8_ue8m0_format, neural_block, 1>;
    using weights = metal::tensor<device Format, metal::dextents<int, 2>, metal::tensor_inline, scales>;

    static auto view(const metal_neural_network network, device uchar* const stored) -> weights {
        const int columns = int(neural_row_bytes(network, bits) * 8U / bits);
        return {stored, metal::dextents<int, 2>(columns, int(network.width)), metal::array<int, 2>{{1, columns}}, scales(stored + neural_row_bytes(network, bits) * network.width)};
    }

    static auto store(const device float* const values, device uchar* const data, device uchar* const scale) -> void {
        using eight = metal::packed_numeric_type<Format, 8>;
        constexpr int zero = 127;
        const float peak = fold(Steps<block>(), 0.0F, [&](const uint index, const float held) { return metal::max(held, metal::abs(values[index])); });
        const int exponent = peak > 0.0F ? metal::clamp(int(metal::ceil(metal::log2(peak / largest))), -zero, zero) : 0;
        const float gain = metal::exp2(-float(exponent));
        const auto packed = [&](const uint first, const auto... lane) { return metal::pack<Format>(metal::vec<float, 8>((values[first + lane] * gain)...)); };
        *scale = uchar(exponent + zero);
        each(Steps<block / 8U>(), [&](const uint group) {
            reinterpret_cast<device typename eight::storage_type*>(data)[group] = packed(group * 8U, 0U, 1U, 2U, 3U, 4U, 5U, 6U, 7U).as_storage_type();
        });
    }
};

template <>
struct Neural_format<half> {
    using weights = metal::tensor<device half, metal::dextents<int, 2>, metal::tensor_inline>;

    static constexpr constant uint bits = 16U;
    static constexpr constant uint block = neural_block / 2U;

    static auto view(const metal_neural_network network, device uchar* const stored) -> weights {
        const int columns = int(neural_row_bytes(network, bits) * 8U / bits);
        return {reinterpret_cast<device half*>(stored), metal::dextents<int, 2>(columns, int(network.width)), metal::array<int, 2>{{1, columns}}};
    }

    static auto store(const device float* const values, device uchar* const data, device uchar* const) -> void {
        each(Steps<block>(), [&](const uint index) { reinterpret_cast<device half*>(data)[index] = half(values[index]); });
    }
};

// --- [EVALUATION]

template <typename Format, int Width>
struct Neural_network {
    metal_neural_network shape;
    device uchar* stored;

    static constexpr constant int rows = 32;

    auto settled(const half sum, const uint product, const uint column) const -> half {
        const device half* const biases = reinterpret_cast<const device half*>(stored + neural_bias_offset(shape, Neural_format<Format>::bits));
        const half value = sum + biases[product * uint(Width) + column];
        return value < 0.0H && product < shape.hidden ? value * half(shape.slope) : value;
    }

    auto operator()(threadgroup half* const features, threadgroup half* const results) const -> void {
        constexpr auto entry = mpp::tensor_ops::matmul2d_descriptor(rows, Width, int(metal::dynamic_extent), false, true, true);
        constexpr auto passage = mpp::tensor_ops::matmul2d_descriptor(rows, Width, Width, false, true, true);
        const mpp::tensor_ops::matmul2d<entry, metal::execution_simdgroup> entered;
        const mpp::tensor_ops::matmul2d<passage, metal::execution_simdgroup> passed;
        const auto weights = Neural_format<Format>::view(shape, stored);
        auto input = metal::tensor<threadgroup half, metal::dextents<int, 2>, metal::tensor_inline>(features, metal::dextents<int, 2>(int(shape.inputs), rows));
        auto output = metal::tensor<threadgroup half, metal::extents<int, Width, rows>, metal::tensor_inline>(results, metal::extents<int, Width, rows>());

        const auto settle = [&](thread auto& sums, const uint product) {
            each(Steps<uint(Width * rows)>(uint(sums.get_capacity())), [&](const uint lane) {
                const short index = short(lane);
                return sums.is_valid_element(index) ? sums.set(index, settled(sums.get(index), product, uint(sums.get_multidimensional_index(index)[0]))) : void();
            });
        };
        const auto handed = [&](thread auto& sums) {
            const auto reloaded = [&] {
                auto next = passed.template get_left_input_cooperative_tensor<half, Format, half>();
                sums.store(output);
                metal::simdgroup_barrier(metal::mem_flags::mem_threadgroup);
                next.load(output);
                metal::simdgroup_barrier(metal::mem_flags::mem_threadgroup);
                return next;
            };
            return passed.template is_compatible_as_left_input<half, Format, half>(sums) ? passed.template get_left_input_cooperative_tensor<half, Format, half>(sums) : reloaded();
        };

        auto bank = weights.template slice<metal::dynamic_extent, Width>(0, 0);
        auto first = entered.template get_destination_cooperative_tensor<decltype(input), decltype(bank), half>();
        entered.run(input, bank, first);
        settle(first, 0U);
        const auto last = fold(Steps<neural_products - 1U>(shape.hidden), handed(first), [&](const uint index, auto held) {
            auto next_bank = weights.template slice<Width, Width>(int(shape.inputs) + int(index) * Width, 0);
            auto sums = passed.template get_destination_cooperative_tensor<decltype(input), decltype(next_bank), half>();
            passed.run(held, next_bank, sums);
            settle(sums, index + 1U);
            return handed(sums);
        });
        last.store(output);
        metal::simdgroup_barrier(metal::mem_flags::mem_threadgroup);
    }

    template <size_t Fours>
    auto operator()(const metal::array<half4, Fours> features) const -> metal::array<half4, uint(Width) / 4U> {
        static_assert(metal::is_same_v<Format, half>, "one thread multiplies half weights alone");
        const auto weights = Neural_format<half>::view(shape, stored);
        const auto product = [&](auto held, const uint index, const int column) {
            constexpr int read = int(sizeof(held) / sizeof(half));
            constexpr auto layout = mpp::tensor_ops::matmul2d_descriptor(1, Width, read, false, true, true);
            metal::array<half4, uint(Width) / 4U> sums;
            auto left = metal::tensor<thread half, metal::extents<int, read, 1>, metal::tensor_inline>(reinterpret_cast<thread half*>(&held), metal::extents<int, read, 1>());
            auto right = weights.template slice<read, Width>(column, 0);
            auto target = metal::tensor<thread half, metal::extents<int, Width, 1>, metal::tensor_inline>(reinterpret_cast<thread half*>(&sums), metal::extents<int, Width, 1>());
            mpp::tensor_ops::matmul2d<layout, metal::execution_thread>{}.run(left, right, target);
            each(Steps<uint(Width)>(), [&](const uint lane) { sums[lane / 4U][lane % 4U] = settled(sums[lane / 4U][lane % 4U], index, lane); });
            return sums;
        };
        return fold(Steps<neural_products - 1U>(shape.hidden), product(features, 0U, 0), [&](const uint index, const metal::array<half4, uint(Width) / 4U> held) {
            return product(held, index + 1U, int(shape.inputs) + int(index) * Width);
        });
    }
};

}
#endif
