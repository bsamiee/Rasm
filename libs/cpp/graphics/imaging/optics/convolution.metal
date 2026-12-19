#include <metal_stdlib>

#include "graphics/imaging/grid.h"
#include "graphics/imaging/optics/convolution.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Effect>
inline auto gathered(const metal::texture2d<float, metal::access::read> input, const Convolution parameters, const uint2 position, const uint2 span, const Effect effect) {
    const int2 first = int2(position) + int2(parameters.origin_x, parameters.origin_y);
    const bool clamp = parameters.across == metal_wrap_mode_code_clamp && parameters.down == metal_wrap_mode_code_clamp;
    const auto inside = [&] { return metal::simd_all(metal::all(first >= 0) && metal::all(first <= int2(texture_extent(input)) - int2(span))); };
    const auto direct = [&](const uint2 tap) { return input.read(uint2(first) + tap); };
    const auto edge = [&](const uint2 tap) { return clamped(input, first + int2(tap)); };
    const auto wrapped = [&](const uint2 tap) { return texel(input, first + int2(tap), parameters.across, parameters.down); };
    return clamp ? effect(edge) : inside() ? effect(direct) : effect(wrapped);
}

template <uint... Filter, typename Read>
[[gnu::always_inline]] inline auto convolved(const Read read, const uint2 extent, const device float* const weights) {
    return fold_grid(extent, metal::array<float4, sizeof...(Filter)>{}, [&](const uint2 tap, const auto sum) {
        const float4 sample = read(tap);
        const auto weight = [&](const uint filter) { return weights[(ulong(filter) * extent.y + tap.y) * extent.x + tap.x]; };
        return decltype(sum){{metal::fma(sample, float4(weight(Filter)), sum[Filter])...}};
    });
}

template <bool Tensor, typename Gather>
inline auto tiled_response(const Convolution window, const device float* const weights, const Gather gather) -> float4 {
    return gather(window, [&](const auto read, const uint2 extent) {
        const auto tensor = [&] {
            const auto pair = convolved<0U, 1U>(read, extent, weights);
            return float4(metal::length_squared(pair[0].rgb), metal::dot(pair[0].rgb, pair[1].rgb), metal::length_squared(pair[1].rgb), 0.0F);
        };
        return Tensor ? tensor() : convolved<0U>(read, extent, weights)[0];
    });
}

template <bool, typename Gather>
inline auto tiled_response(const Convolution_edges parameters, const device float* const weights, const Gather gather) -> float4 {
    return gather(parameters.window, [&](const auto read, const uint2 extent) {
        const auto bank = [&](const uint pair) { return weights + 2UL * pair * extent.x * extent.y; };
        const uint pairs = parameters.count / 2U;
        const float3 sum = fold(0U, pairs, 1U, float3(0.0F), [&](const uint index, const float3 held) {
            const auto pair = convolved<0U, 1U>(read, extent, bank(index));
            return edge_folded(edge_folded(held, pair[0].rgb, parameters.response), pair[1].rgb, parameters.response);
        });
        const auto last = [&] { return edge_folded(sum, convolved<0U>(read, extent, bank(pairs))[0].rgb, parameters.response); };
        return edge_resolved(parameters.count % 2U == 0U ? sum : last(), parameters.response);
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void adaptive_sharpen(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> input [[texture(1)]],
    constant Adaptive_sharpen_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 at = float2(position) + 0.5F;
    output.write(adaptively_sharpened(input.read(position), parameters, [&](const float2 offset) { return input.sample(linear, at + offset); }), position);
}

template <typename Parameters, bool Tensor = false>
[[kernel]] void convolution_tiled(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Parameters& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const device float* weights [[buffer(2)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    constexpr uint capacity = 16384U / sizeof(float4);
    threadgroup float4 tile[capacity];
    const uint2 position = grid_position(origin);
    const auto gather = [&](const Convolution window, const auto evaluate) {
        const uint2 extent(window.width, window.height);
        const uint2 span = size + extent - 1U;
        const auto tiled = [&] {
            gathered(input, window, position - local, span, [&](const auto read) {
                each(local.y, span.y, size.y, [&](const uint row) { each(local.x, span.x, size.x, [&](const uint column) { tile[row * span.x + column] = read(uint2(column, row)); }); });
            });
            metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
            return evaluate([&](const uint2 tap) { return tile[(local.y + tap.y) * span.x + local.x + tap.x]; }, extent);
        };
        return ulong(span.x) * span.y <= capacity ? tiled() : gathered(input, window, position, extent, [&](const auto read) { return evaluate(read, extent); });
    };
    output.write(tiled_response<Tensor>(parameters, weights, gather), position);
}

INSTANTIATE_KERNEL("convolution_tiled", convolution_tiled, Convolution);
INSTANTIATE_KERNEL("convolution_tensor_tiled", convolution_tiled, Convolution, true);
INSTANTIATE_KERNEL("convolution_edges_tiled", convolution_tiled, Convolution_edges);

[[kernel]] void convolution(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Convolution& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const device float* weights [[buffer(2)]]) {
    const uint2 position = grid_position(origin);
    const uint2 extent = uint2(parameters.width, parameters.height);
    output.write(gathered(input, parameters, position, extent, [&](const auto read) { return convolved<0U>(read, extent, weights)[0]; }), position);
}

template <int Stride>
[[kernel]] void reconstruct(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::sample> reference [[texture(2)]],
    metal::texture2d<float, metal::access::sample> estimate [[texture(3)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const float4 pixel = source.read(position);
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 texel = 1.0F / float2(texture_extent(output));
    const auto coordinate = [&](const int2 at) { return (float2(at) + 0.5F) * texel; };
    const auto residual = [&](const int2 at, const float3 rgb) { return rgb - reference.sample(linear, coordinate(at)).rgb; };
    const auto filtered = [&](const float3 detail) {
        const int2 last = int2(texture_extent(source)) - 1;
        const auto tap = [&](const int2 offset) {
            const int2 at = metal::clamp(int2(position) + offset * Stride, int2(0), last);
            return residual(at, source.read(uint2(at)).rgb);
        };
        const float3 mean = 0.25F * (tap(int2(-1, 0)) + tap(int2(1, 0)) + tap(int2(0, -1)) + tap(int2(0, 1)));
        const float noise = metal::length_squared(detail - mean);
        const float signal = metal::max(0.0F, metal::dot(detail, mean));
        return metal::mix(mean, detail, safe_div(signal, signal + noise));
    };
    const auto restored = [&] {
        const int2 center = int2(position);
        const float3 detail = residual(center, pixel.rgb);
        return float4(estimate.sample(linear, coordinate(center)).rgb + (Stride == 0 ? detail : filtered(detail)), pixel.a);
    };
    output.write(pixel.a > 0.0F ? restored() : pixel, position);
}

INSTANTIATE_KERNEL("apply_residual", reconstruct, 0);
INSTANTIATE_KERNEL("denoise_residual", reconstruct, 1);

[[kernel]] void cubic_upsample(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> input [[texture(1)]]) {
    const uint2 position = grid_position();
    const uint2 source = texture_extent(input);
    const uint2 target = texture_extent(output);
    const float2 pixel = (float2(position) + 0.5F) * (float2(source) / float2(target));
    output.write(cubic_bspline_pixel(input, pixel, source != target), position);
}
