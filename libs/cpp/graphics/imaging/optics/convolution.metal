#include <metal_stdlib>

#include "graphics/imaging/optics/convolution.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

#pragma METAL fp math_mode(relaxed)

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant uint convolution_tile_capacity = 16384U / sizeof(float4);

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Effect>
inline auto gathered(const metal::texture2d<float, metal::access::read> input, const Convolution parameters, const int2 first, const uint2 span, const Effect effect) {
    const auto direct = [&](const uint y) { return [&, y](const uint x) { return input.read(uint2(first) + uint2(x, y)); }; };
    const auto wrapped = [&](const uint y) { return [&, y](const uint x) { return texel(input, first + int2(uint2(x, y)), parameters.across, parameters.down); }; };
    return metal::simd_all(metal::all(first >= 0) && metal::all(first + int2(span) <= int2(texture_extent(input)))) ? effect(direct) : effect(wrapped);
}

template <typename Read, typename Sum, typename Add>
inline auto swept(const Read read, const uint2 extent, const Sum initial, const Add add) -> Sum {
    const auto rows = [&](const auto& self, const Sum held, const uint y) -> Sum {
        const auto row = [&, line = read(y), start = y * extent.x](const auto& next, const Sum sum, const uint x) -> Sum {
            if (x == extent.x) {
                return sum;
            }
            [[clang::musttail]] return next(next, add(sum, line(x), start + x), x + 1U);
        };
        const Sum total = row(row, held, 0U);
        if (y + 1U == extent.y) {
            return total;
        }
        [[clang::musttail]] return self(self, total, y + 1U);
    };
    return rows(rows, initial, 0U);
}

template <typename Read>
inline auto convolved(const Read read, const uint2 extent, const device float* const weights) -> float4 {
    return swept(read, extent, float4(0.0F), [&](const float4 sum, const float4 sample, const uint tap) { return metal::fma(sample, float4(weights[tap]), sum); });
}

template <typename Read>
inline auto convolved_rgb(const Read read, const uint2 extent, const device float* const weights) -> float3 {
    return swept(read, extent, float3(0.0F), [&](const float3 sum, const float4 sample, const uint tap) { return metal::fma(sample.rgb, float3(weights[tap]), sum); });
}

template <typename Read, typename Finish>
inline auto convolved_pair(const Read read, const uint2 extent, const device float* const weights, const Finish finish) {
    const uint area = extent.x * extent.y;
    const auto fold = [&](const auto& self, const uint tap, const float3 x, const float3 y) -> decltype(finish(x, y)) {
        const float3 color = read(tap / extent.x)(tap % extent.x).rgb;
        const float3 across = metal::fma(color, float3(weights[tap]), x);
        const float3 down = metal::fma(color, float3(weights[tap + area]), y);
        return tap + 1U < area ? self(self, tap + 1U, across, down) : finish(across, down);
    };
    return fold(fold, 0U, float3(0.0F), float3(0.0F));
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
        const auto filled = [&](const auto& self, const uint2 at) -> uint2 {
            tile[at.y * span.x + at.x] = read(at.y)(at.x);
            const uint2 next = metal::select(at + uint2(size.x, 0U), uint2(local.x, at.y + size.y), bool2(at.x + size.x >= span.x));
            return next.y < span.y ? self(self, next) : next;
        };
        filled(filled, local);
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    return evaluate([&](const uint y) { return [tile, base = (local.y + y) * span.x + local.x](const uint x) { return tile[base + x]; }; }, extent);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void adaptive_sharpen(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> input [[texture(1)]],
    constant Adaptive_sharpen_parameters& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 at = float2(position) + 0.5F;
    output.write(adaptively_sharpened(input.read(position), parameters, [&](const float2 offset) { return input.sample(linear, at + offset); }), position);
}

[[kernel, max_total_threads_per_threadgroup(256)]] void convolution_tiled(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Convolution& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const device float* weights [[buffer(2)]],
    const uint2 within [[thread_position_in_grid]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 tile[convolution_tile_capacity];
    const uint2 position = grid_position(within, origin);
    output.write(convolve_tiled(input, parameters, position, local, size, tile, [&](const auto read, const uint2 extent) { return convolved(read, extent, weights); }), position);
}

[[kernel, max_total_threads_per_threadgroup(256)]] void convolution_tensor_tiled(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Convolution& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const device float* weights [[buffer(2)]],
    const uint2 within [[thread_position_in_grid]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 tile[convolution_tile_capacity];
    const uint2 position = grid_position(within, origin);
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
    const uint2 within [[thread_position_in_grid]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 tile[convolution_tile_capacity];
    const uint2 position = grid_position(within, origin);
    const auto response = [&](const auto read, const uint2 extent) {
        const auto folded = [&](const float3 held, const uint index) {
            const device float* const kernel_weights = weights + ulong(index) * (extent.x * extent.y);
            const auto paired = [&] {
                return convolved_pair(read, extent, kernel_weights, [&](const float3 x, const float3 y) { return edge_folded(edge_folded(held, x, parameters.response), y, parameters.response); });
            };
            return index + 1U < parameters.count ? paired() : edge_folded(held, convolved_rgb(read, extent, kernel_weights), parameters.response);
        };
        const auto fold = [&](const auto& self, const float3 held, const uint index) -> float3 { return index < parameters.count ? self(self, folded(held, index), index + 2U) : held; };
        return edge_resolved(fold(fold, float3(0.0F), 0U), parameters.response);
    };
    output.write(convolve_tiled(input, parameters.window, position, local, size, tile, response), position);
}

[[kernel]] void convolution(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Convolution& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const device float* weights [[buffer(2)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const uint2 extent = uint2(parameters.width, parameters.height);
    output.write(gathered(input, parameters, int2(position) + int2(parameters.origin_x, parameters.origin_y), extent, [&](const auto read) { return convolved(read, extent, weights); }), position);
}

template <int Stride>
[[kernel]] void reconstruct(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::sample> reference [[texture(2)]],
    metal::texture2d<float, metal::access::sample> estimate [[texture(3)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const float2 uv = (float2(position) + 0.5F) / float2(texture_extent(output));
    const float4 pixel = source.read(position);
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float3 base = reference.sample(linear, uv).rgb;
    const float3 clean = estimate.sample(linear, uv).rgb;
    const float3 detail = pixel.rgb - base;
    const auto filtered = [&] {
        const auto residual = [&](const int x, const int y) { return clamped(source, int2(position) + int2(x, y) * Stride).rgb - base; };
        const float3 horizontal = residual(-1, 0) + residual(1, 0);
        const float3 vertical = residual(0, -1) + residual(0, 1);
        const float3 mean = (horizontal + vertical) * 0.25F;
        const float noise = metal::length_squared(detail - mean);
        const float signal = metal::max(0.0F, metal::dot(detail, mean));
        return pixel.a > 0.0F ? clean + metal::mix(mean, detail, safe_div(signal, signal + noise)) : pixel.rgb;
    };
    output.write(float4(Stride == 0 ? clean + detail : filtered(), pixel.a), position);
}

INSTANTIATE_KERNEL("apply_residual", reconstruct, 0);
INSTANTIATE_KERNEL("denoise_residual", reconstruct, 1);

[[kernel]] void cubic_upsample(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> input [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
    const uint2 source = texture_extent(input);
    const uint2 target = texture_extent(output);
    const auto axis = [](const uint at, const uint from, const uint into) -> float4 {
        const float point = (float(at) + 0.5F) * (float(from) / float(into)) - 0.5F;
        const float whole = metal::floor(point);
        const float share = point - whole;
        const float rest = 1.0F - share;
        const float a = rest * rest * rest;
        const float b = 4.0F + share * share * (3.0F * share - 6.0F);
        const float c = 4.0F + rest * rest * (3.0F * rest - 6.0F);
        const float d = share * share * share;
        const float near = a + b;
        const float far = c + d;
        return from == into ? float4(float(at) + 0.5F, float(at) + 0.5F, 1.0F, 0.0F) : float4(whole - 0.5F + b / near, whole + 1.5F + d / far, near * (1.0F / 6.0F), far * (1.0F / 6.0F));
    };
    const float4 across = axis(position.x, source.x, target.x);
    const float4 down = axis(position.y, source.y, target.y);
    const auto row = [&](const float y) __attribute__((always_inline)) {
        const float4 first = input.sample(linear, float2(across.x, y));
        return across.w > 0.0F ? across.z * first + across.w * input.sample(linear, float2(across.y, y)) : first;
    };
    const float4 upper = row(down.x);
    output.write(down.w > 0.0F ? down.z * upper + down.w * row(down.y) : upper, position);
}
