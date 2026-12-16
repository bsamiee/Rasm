#include <metal_stdlib>

#include "graphics/imaging/optics/convolution.h"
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
        const auto row = [&, line = read(y), start = y * extent.x](const auto& next, const Sum sum, const uint x)
                             __attribute__((always_inline)) -> Sum { return x < extent.x ? next(next, add(sum, line(x), start + x), x + 1U) : sum; };
        const Sum total = row(row, held, 0U);
        return y + 1U < extent.y ? self(self, total, y + 1U) : total;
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

template <typename Read>
inline auto convolved_pair(const Read read, const uint2 extent, const device float* const weights) -> metal::float2x3 {
    return swept(read, extent, metal::float2x3(0.0F), [&, area = extent.x * extent.y](const metal::float2x3 sum, const float4 sample, const uint tap) {
        return metal::float2x3(metal::fma(sample.rgb, float3(weights[tap]), sum[0]), metal::fma(sample.rgb, float3(weights[tap + area]), sum[1]));
    });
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

[[stitchable]] auto sharpen(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Sharpen_parameters parameters = parameters_of<Sharpen_parameters>(step);
    const auto sharpened = [&] {
        const auto gated = [&] {
            const float2 rise = parameters.rise.read(position).xy;
            return metal::max(1.0F - parameters.scale * metal::max(rise.x, rise.y), 0.0F);
        };
        const float gain = -(metal::is_null_texture(parameters.rise) || parameters.scale == 0.0F ? 1.0F : gated()) * parameters.amount / 6.0F;
        return gain != 0.0F ? float4(metal::fma(parameters.laplacian.read(position).rgb, float3(gain), color.rgb), color.a) : color;
    };
    return color.a > 0.0F && parameters.amount != 0.0F ? sharpened() : color;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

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
        const metal::float2x3 slopes = convolved_pair(read, extent, weights);
        return float4(metal::dot(slopes[0], slopes[0]), metal::dot(slopes[0], slopes[1]), metal::dot(slopes[1], slopes[1]), 0.0F);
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
                const metal::float2x3 pair = convolved_pair(read, extent, kernel_weights);
                return edge_folded(edge_folded(held, pair[0], parameters.response), pair[1], parameters.response);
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
