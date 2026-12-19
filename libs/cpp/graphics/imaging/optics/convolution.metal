#include <metal_stdlib>

#include "graphics/imaging/grid.h"
#include "graphics/imaging/optics/convolution.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/sampling.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant uint convolution_tile_capacity = 16384U / sizeof(float4);

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Effect>
inline auto gathered(const metal::texture2d<float, metal::access::read> input, const Convolution parameters, const int2 first, const uint2 span, const Effect effect) {
    const bool clamp = parameters.across == metal_wrap_mode_code_clamp && parameters.down == metal_wrap_mode_code_clamp;
    const auto inside = [&] { return metal::simd_all(metal::all(first >= 0) && metal::all(first + int2(span) <= int2(texture_extent(input)))); };
    const auto direct = [&](const uint2 tap) { return input.read(uint2(first) + tap); };
    const auto clamped = [&](const uint2 tap) {
        constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
        return input.read(edge, first + int2(tap));
    };
    const auto wrapped = [&](const uint2 tap) { return texel(input, first + int2(tap), parameters.across, parameters.down); };
    return clamp ? effect(clamped) : inside() ? effect(direct) : effect(wrapped);
}

template <typename Read, typename Sum, typename Add>
inline auto swept(const Read read, const uint2 extent, const Sum initial, const Add add) -> Sum {
    return fold(0U, extent.y, 1U, initial, [&](const uint row, const Sum sum) {
        return fold(0U, extent.x, 1U, sum, [&](const uint column, const Sum held) { return add(held, read(uint2(column, row)), row * extent.x + column); });
    });
}

template <typename Read>
inline auto convolved(const Read read, const uint2 extent, const device float* const weights) -> float4 {
    return swept(read, extent, float4(0.0F), [&](const float4 sum, const float4 sample, const uint tap) { return metal::fma(sample, float4(weights[tap]), sum); });
}

template <typename Read, typename Finish>
inline auto convolved_pair(const Read read, const uint2 extent, const device float* const weights, const Finish finish) {
    const uint area = extent.x * extent.y;
    const auto pair = swept(read, extent, metal::float2x3(0.0F), [&](const metal::float2x3 sum, const float4 sample, const uint tap) {
        return metal::float2x3(metal::fma(sample.rgb, float3(weights[tap]), sum[0]), metal::fma(sample.rgb, float3(weights[tap + area]), sum[1]));
    });
    return finish(pair[0], pair[1]);
}

template <typename Evaluate>
inline auto convolve_tiled(const metal::texture2d<float, metal::access::read> input,
    const Convolution parameters,
    const uint2 position,
    const uint2 local,
    const uint2 size,
    threadgroup float4* const tile,
    const Evaluate evaluate) -> float4 {
    const uint2 extent = uint2(parameters.width, parameters.height);
    const uint2 span = size + extent - 1U;
    gathered(input, parameters, int2(position - local) + int2(parameters.origin_x, parameters.origin_y), span, [&](const auto read) {
        each(local.y, span.y, size.y, [&](const uint row) { each(local.x, span.x, size.x, [&](const uint column) { tile[row * span.x + column] = read(uint2(column, row)); }); });
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    return evaluate([&](const uint2 tap) { return tile[(local.y + tap.y) * span.x + local.x + tap.x]; }, extent);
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

[[kernel, max_total_threads_per_threadgroup(256)]] void convolution_tiled(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Convolution& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const device float* weights [[buffer(2)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 tile[convolution_tile_capacity];
    const uint2 position = grid_position(origin);
    output.write(convolve_tiled(input, parameters, position, local, size, tile, [&](const auto read, const uint2 extent) { return convolved(read, extent, weights); }), position);
}

[[kernel, max_total_threads_per_threadgroup(256)]] void convolution_tensor_tiled(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Convolution& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const device float* weights [[buffer(2)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 tile[convolution_tile_capacity];
    const uint2 position = grid_position(origin);
    const auto tensor = [&](const auto read, const uint2 extent) {
        return convolved_pair(read, extent, weights, [](const float3 x, const float3 y) { return float4(metal::dot(x, x), metal::dot(x, y), metal::dot(y, y), 0.0F); });
    };
    output.write(convolve_tiled(input, parameters, position, local, size, tile, tensor), position);
}

[[kernel, max_total_threads_per_threadgroup(256)]] void convolution_edges_tiled(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Convolution_edges& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const device float* weights [[buffer(2)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 tile[convolution_tile_capacity];
    const uint2 position = grid_position(origin);
    const auto response = [&](const auto read, const uint2 extent) {
        const auto folded = [&](const float3 held, const uint index) {
            const device float* const kernel_weights = weights + ulong(index) * (extent.x * extent.y);
            const auto paired = [&] {
                return convolved_pair(read, extent, kernel_weights, [&](const float3 x, const float3 y) { return edge_folded(edge_folded(held, x, parameters.response), y, parameters.response); });
            };
            return index + 1U < parameters.count ? paired() : edge_folded(held, convolved(read, extent, kernel_weights).rgb, parameters.response);
        };
        return edge_resolved(fold(0U, parameters.count, 2U, float3(0.0F), [&](const uint index, const float3 held) { return folded(held, index); }), parameters.response);
    };
    output.write(convolve_tiled(input, parameters.window, position, local, size, tile, response), position);
}

[[kernel]] void convolution(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Convolution& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const device float* weights [[buffer(2)]]) {
    const uint2 position = grid_position(origin);
    const uint2 extent = uint2(parameters.width, parameters.height);
    output.write(gathered(input, parameters, int2(position) + int2(parameters.origin_x, parameters.origin_y), extent, [&](const auto read) { return convolved(read, extent, weights); }), position);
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
