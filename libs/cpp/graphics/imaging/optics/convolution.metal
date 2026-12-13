#include <metal_stdlib>

#include "graphics/imaging/optics/convolution.h"
#include "graphics/imaging/optics/kuwahara.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant uint convolution_tile_capacity = 16384U / sizeof(float4);

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Effect>
inline auto gathered(const metal::texture2d<float, metal::access::read> input, const Convolution parameters, const int2 first, const uint2 span, const Effect effect) {
    const int2 bounds = int2(uint2(input.get_width(), input.get_height()));
    const auto direct = [&](const uint y) { return [&, row = uint(first.y) + y](const uint x) { return input.read(uint2(uint(first.x) + x, row)); }; };
    const auto wrapped = [&](const uint y) {
        return
            [&, line = wrapped_index(parameters.down, first.y + int(y), bounds.y)](const uint x) { return fetched(input, int2(wrapped_index(parameters.across, first.x + int(x), bounds.x), line)); };
    };
    return metal::simd_all(metal::all(first >= 0) && metal::all(first + int2(span) <= bounds)) ? effect(direct) : effect(wrapped);
}

template <typename Rows, typename Sum, typename Add>
inline auto swept(const Rows read, const uint2 extent, const Sum initial, const Add add) -> Sum {
    const auto row = [&](const auto& self, const Sum sum, const auto line, const uint2 tap) -> Sum { return tap.x < extent.x ? self(self, add(sum, line(tap.x), tap.y), line, tap + 1U) : sum; };
    const auto rows = [&](const auto& self, const Sum sum, const uint y) -> Sum { return y < extent.y ? self(self, row(row, sum, read(y), uint2(0U, y * extent.x)), y + 1U) : sum; };
    return rows(rows, initial, 0U);
}

template <typename Rows>
inline auto convolved(const Rows read, const uint2 extent, const device float* const weights) -> float4 {
    return swept(read, extent, float4(0.0F), [&](const float4 sum, const float4 sample, const uint tap) { return sum + sample * weights[tap]; });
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
        const auto fill_rows = [&](const auto& self_y, const uint y) -> void {
            if (y < span.y) {
                const auto row = read(y);
                const auto fill_cols = [&](const auto& self_x, const uint x) -> void {
                    if (x < span.x) {
                        tile[y * span.x + x] = row(x);
                        [[clang::musttail]] return self_x(self_x, x + size.x);
                    }
                };
                fill_cols(fill_cols, local.x);
                [[clang::musttail]] return self_y(self_y, y + size.y);
            }
        };
        fill_rows(fill_rows, local.y);
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto read = [&](const uint y) { return [tile, base = (local.y + y) * span.x + local.x](const uint x) { return tile[base + x]; }; };
    return evaluate(read, extent);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel, max_total_threads_per_threadgroup(256)]] void convolution_tiled(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Convolution& parameters [[buffer(0)]],
    constant rasm_metal_grid_origin& origin [[buffer(1)]],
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
    constant rasm_metal_grid_origin& origin [[buffer(1)]],
    const device float* weights [[buffer(2)]],
    const uint2 within [[thread_position_in_grid]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 tile[convolution_tile_capacity];
    const uint2 position = grid_position(within, origin);
    const auto tensor = [&](const auto read, const uint2 extent) {
        const uint area = extent.x * extent.y;
        const auto derivatives = swept(read, extent, metal::float2x3(0.0F), [&](const metal::float2x3 sum, const float4 sample, const uint tap) {
            return metal::float2x3(sum[0] + sample.rgb * weights[tap], sum[1] + sample.rgb * weights[tap + area]);
        });
        return structure_tensor_of(derivatives[0], derivatives[1]);
    };
    output.write(convolve_tiled(input, parameters, position, local, size, tile, tensor), position);
}

[[kernel, max_total_threads_per_threadgroup(256)]] void convolution_edges_tiled(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Convolution_edges& parameters [[buffer(0)]],
    constant rasm_metal_grid_origin& origin [[buffer(1)]],
    const device float* weights [[buffer(2)]],
    const uint2 within [[thread_position_in_grid]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 tile[convolution_tile_capacity];
    const uint2 position = grid_position(within, origin);
    const auto response = [&](const auto read, const uint2 extent) {
        const uint area = extent.x * extent.y;
        const bool strongest = parameters.response.strongest != 0U;
        const auto fold = [&](const auto& self, const float3 held, const uint index) -> float3 {
            return index < parameters.count ? self(self, edge_folded(held, convolved(read, extent, weights + ulong(index) * area).rgb, strongest), index + 1U) : held;
        };
        return edge_resolved(fold(fold, float3(0.0F), 0U), parameters.response);
    };
    output.write(convolve_tiled(input, parameters.window, position, local, size, tile, response), position);
}

[[kernel]] void convolution(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Convolution& parameters [[buffer(0)]],
    constant rasm_metal_grid_origin& origin [[buffer(1)]],
    const device float* weights [[buffer(2)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const uint2 extent = uint2(parameters.width, parameters.height);
    output.write(gathered(input, parameters, int2(position) + int2(parameters.origin_x, parameters.origin_y), extent, [&](const auto read) { return convolved(read, extent, weights); }), position);
}
