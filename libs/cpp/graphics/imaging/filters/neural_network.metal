#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>

#include <metal_stdlib>
#include <metal_tensor>

#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "neural_network.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint neural_width [[function_constant(imaging_neural_constant_width)]];
constant bool neural_weighs [[function_constant(imaging_neural_constant_weighs)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto narrowed(const float4 value, const float gain) -> float4 {
    const float4 known = metal::select(value, 0.0F, metal::isnan(value));
    return metal::clamp(gain > 0.0F ? metal::copysign(metal::log2(1.0F + gain * metal::abs(known)), known) : known, -FLT_MAX, FLT_MAX);
}

inline auto widened(const float4 value, const float gain) -> float4 { return gain > 0.0F ? metal::copysign((metal::exp2(metal::abs(value)) - 1.0F) / gain, value) : value; }

template <int Width>
inline auto evaluated(const thread imaging_neural_pass& pass, device half* const weights, threadgroup half4* const features, threadgroup half4* const results) -> void {
    constexpr int rows = imaging_neural_rows;
    constexpr auto layout = mpp::tensor_ops::matmul2d_descriptor(rows, Width, Width, false, true, true, mpp::tensor_ops::matmul2d_descriptor::mode::multiply_accumulate);
    const mpp::tensor_ops::matmul2d<layout, metal::execution_simdgroup> operation;
    const int inputs = int(pass.inputs);
    const int columns = int(imaging_neural_row_weights(pass));
    const auto matrix = metal::tensor<device half, metal::dextents<int, 2>, metal::tensor_inline>(weights, metal::dextents<int, 2>(columns, int(pass.layer.width)), metal::array<int, 2>{{1, columns}});
    const auto input = metal::tensor<threadgroup half, metal::dextents<int, 2>, metal::tensor_inline>(
        reinterpret_cast<threadgroup half*>(features), metal::dextents<int, 2>(inputs, rows), metal::array<int, 2>{{1, inputs}});
    const auto output = metal::tensor<threadgroup half, metal::extents<int, Width, rows>, metal::tensor_inline>(reinterpret_cast<threadgroup half*>(results), metal::extents<int, Width, rows>());

    const auto product = [&](const uint index, const auto accumulate) {
        const half slope = index < pass.layer.hidden ? half(pass.layer.slope) : 1.0H;
        auto sums = operation.template get_destination_cooperative_tensor<decltype(input), decltype(matrix), half>();
        sums.load(metal::tensor<device half, metal::extents<int, Width>, metal::tensor_inline>(weights + (uint(columns) + index) * pass.layer.width, metal::extents<int, Width>()));
        accumulate(sums);
        each(Steps<uint(Width * rows)>(slope == 1.0H ? 0U : uint(sums.get_capacity())), [&](const uint lane) {
            const half sum = sums.get(short(lane));
            sums.set(short(lane), metal::select(sum, slope == 0.0H ? 0.0H : sum * slope, sum < 0.0H));
        });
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
        each(Steps<imaging_neural_inputs / uint(Width)>(pass.inputs / uint(Width)), [&](const uint bank) {
            auto left = input.template slice<Width, rows>(int(bank) * Width, 0);
            auto right = matrix.template slice<Width, Width>(int(bank) * Width, 0);
            operation.run(left, right, sums);
        });
    });
    const auto last = fold(Steps<imaging_neural_products - 1U>(pass.layer.hidden), first, [&](const uint index, const thread auto& held) {
        auto left = handed(held);
        auto right = matrix.template slice<Width, Width>(inputs + int(index) * Width, 0);
        return product(index + 1U, [&](thread auto& sums) { operation.run(left, right, sums); });
    });
    last.store(output);
    metal::simdgroup_barrier(metal::mem_flags::mem_threadgroup);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_neural_weights(
    device half* stored [[buffer(0)]], const device float* source [[buffer(1)]], constant imaging_neural_pass& pass [[buffer(2)]], const uint index [[thread_position_in_grid]]) {
    const uint columns = imaging_neural_columns(pass);
    const uint padded = imaging_neural_row_weights(pass);
    const uint width = pass.layer.width;
    const uint row = index / columns;
    stored[row < width ? row * padded + index % columns : (padded - columns) * width + index] = half(source[index]);
}

[[kernel, host_name("imaging_neural_pass"), required_threads_per_threadgroup(imaging_neural_group_width, imaging_neural_group_height, 1)]] void neural_pass(
    metal::array<metal::texture2d<float, metal::access::write>, imaging_neural_pictures> targets [[texture(0)]],
    metal::array<metal::texture2d<float, metal::access::sample>, imaging_neural_pictures> pictures [[texture(imaging_neural_pictures)]],
    constant imaging_neural_pass& stated [[buffer(0)]],
    device half* weights [[buffer(1)]],
    threadgroup half4* scratch [[threadgroup(0)]],
    const uint row [[thread_index_in_threadgroup]]) {
    const imaging_neural_pass pass = stated;
    const imaging_neural_layer settings = pass.layer;
    const uint2 at = grid_position();
    const uint2 extent = texture_extent(targets[0]);
    const uint taps = settings.side * settings.side;
    const uint planes = metal::min(pass.pictures, uint(imaging_neural_pictures));
    const uint fours = pass.inputs / 4U;
    const float2 place = graphics::shading::sample_position(at) / float2(extent);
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
    each(Steps<imaging_neural_inputs / 4U>(fours), [&](const uint index) {
        scratch[row * fours + index] = index < taps * planes ? feature(index) : index == taps * planes ? half4(half2(place), half2(0.0H)) : half4(0.0H);
    });
    metal::simdgroup_barrier(metal::mem_flags::mem_threadgroup);
    threadgroup half4* const results = scratch + fours * imaging_neural_rows;
    neural_width == 64U ? evaluated<64>(pass, weights, scratch, results) : evaluated<32>(pass, weights, scratch, results);

    const threadgroup half4* const result = results + row * neural_width / 4U;
    const float4 center = near(0U, taps / 2U);
    const auto weighed = [&] {
        const auto score = [&](const uint tap) { return float(result[tap / 4U][tap % 4U]); };
        const Steps<2U * imaging_neural_rows> steps(metal::min(taps, neural_width));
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
        each(Steps<imaging_neural_pictures>(metal::min(settings.targets, neural_width / 4U)), [&](const uint four) {
            const bool leading = four == 0U;
            targets[four].write(widened(float4(result[four]) + (leading ? carried : 0.0F), leading ? settings.widening : 0.0F), at);
        });
    };
    metal::all(at < extent) ? (neural_weighs ? weighed() : written()) : void();
}

[[kernel]] void imaging_bilateral_grid(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d_array<float, metal::access::sample> grid [[texture(2)]],
    constant imaging_neural_grade& parameters [[buffer(0)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 at = grid_position();
    const float4 color = source.read(at);
    const auto graded = [&] {
        const float2 place = graphics::shading::sample_position(at) / float2(texture_extent(output));
        const float last = float(grid.get_array_size() / 2U - 1U);
        const imaging_light_weights weights = parameters.light;
        const float light = weights(color);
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
