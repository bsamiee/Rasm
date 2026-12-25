#include <metal_stdlib>

#include "graphics/imaging/filters/convolution.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/numerics/fourier.h"
#include "graphics/shading/sampling.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

using Weights = const device float*;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <uint... Filter, typename Read>
[[gnu::always_inline]] inline auto convolved(const Read read, const uint2 extent, const Weights weights) {
    const ulong taps = ulong(extent.x) * extent.y;
    return fold(Steps<uint(convolution_tap_limit)>(uint(taps)), metal::array<float4, sizeof...(Filter)>{}, [&](const uint tap, const auto sum) {
        const float4 sample = read(uint2(tap % extent.x, tap / extent.x));
        return decltype(sum){{metal::fma(sample, float4(weights[Filter * taps + tap]), sum[Filter])...}};
    });
}

struct Weighted_sum {
    static auto window(const Convolution record) -> Convolution { return record; }

    template <typename Read>
    static auto response(const Convolution, const uint2 extent, const Weights weights, const Read read) -> float4 {
        return convolved<0U>(read, extent, weights)[0];
    }
};

struct Structure_tensor {
    static auto window(const Convolution record) -> Convolution { return record; }

    template <typename Read>
    static auto response(const Convolution, const uint2 extent, const Weights weights, const Read read) -> float4 {
        const auto slopes = convolved<0U, 1U>(read, extent, weights);
        return float4(metal::length_squared(slopes[0].rgb), metal::dot(slopes[0].rgb, slopes[1].rgb), metal::length_squared(slopes[1].rgb), 0.0F);
    }
};

struct Edge_strength {
    static auto window(const Convolution_edges record) -> Convolution { return record.window; }

    template <typename Read>
    static auto response(const Convolution_edges record, const uint2 extent, const Weights weights, const Read read) -> float4 {
        const auto folded = [&](const uint filter, const float3 held) {
            return edge_folded(held, convolved<0U>(read, extent, weights + ulong(filter) * extent.x * extent.y)[0].rgb, record.response.strongest);
        };
        return edge_resolved(fold(Steps<uint(convolution_filter_limit)>(record.count), float3(0.0F), folded), record.response);
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [TAPS]

template <typename Record, typename Filter>
[[kernel]] void convolution(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Record& record [[buffer(0)]],
    const device float* weights [[buffer(2)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]],
    const uint lane [[thread_index_in_threadgroup]]) {
    constexpr uint capacity = uint(convolution_tile_bytes) / sizeof(float4);
    threadgroup float4 tile[capacity];
    const uint2 position = grid_position();
    const Convolution window = Filter::window(record);
    const uint2 extent(window.width, window.height);
    const uint2 span = size + extent - 1U;
    const bool clamp = window.across == metal_wrap_mode_code_clamp && window.down == metal_wrap_mode_code_clamp;
    const auto seen = [&](const uint2 origin) {
        return [&, first = int2(origin) + int2(window.origin_x, window.origin_y)](const uint2 tap) { return clamp ? clamped(input, first + int2(tap)) : texel(input, first + int2(tap), window.across, window.down); };
    };
    const auto shared = [&] {
        const auto read = seen(position - local);
        const uint lanes = size.x * size.y;
        const uint texels = span.x * span.y;
        each(Steps<capacity>((texels + lanes - 1U - lane) / lanes), [&](const uint turn) {
            const uint index = lane + turn * lanes;
            tile[index] = read(uint2(index % span.x, index / span.x));
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        return Filter::response(record, extent, weights, [&](const uint2 tap) { return tile[(local.y + tap.y) * span.x + local.x + tap.x]; });
    };
    output.write(ulong(span.x) * span.y <= capacity ? shared() : Filter::response(record, extent, weights, seen(position)), position);
}

INSTANTIATE_KERNEL("convolution", convolution, Convolution, Weighted_sum);
INSTANTIATE_KERNEL("convolution_tensor", convolution, Convolution, Structure_tensor);
INSTANTIATE_KERNEL("convolution_edges", convolution, Convolution_edges, Edge_strength);

[[kernel]] void adaptive_sharpen(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> input [[texture(1)]],
    constant Adaptive_sharpen_parameters& record [[buffer(0)]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position();
    output.write(adaptively_sharpened(input.read(position), record, [&](const float2 offset) { return input.sample(linear, float2(position) + 0.5F + offset); }), position);
}

// --- [RESIDUALS]

template <bool Denoised>
[[kernel]] void reconstruct(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::sample> reference [[texture(2)]],
    metal::texture2d<float, metal::access::sample> estimate [[texture(3)]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position();
    const float4 pixel = source.read(position);
    const float2 extent = float2(texture_extent(output));
    const auto matched = [&](const metal::texture2d<float, metal::access::sample> image, const int2 at, const float coverage) {
        const float4 coarse = image.sample(linear, (float2(at) + 0.5F) / extent);
        return Denoised && coarse.a > 0.0F ? coarse.rgb * (coverage / coarse.a) : coarse.rgb;
    };
    const float3 detail = pixel.rgb - matched(reference, int2(position), pixel.a);
    const auto filtered = [&] {
        const auto tap = [&](const int2 offset) {
            const int2 at = metal::clamp(int2(position) + offset, 0, int2(texture_extent(source)) - 1);
            const float4 neighbor = source.read(uint2(at));
            const float weight = metal::max(0.0F, metal::min(pixel.a, neighbor.a));
            return weight > 0.0F ? float4((neighbor.rgb - matched(reference, at, neighbor.a)) * (weight / neighbor.a), weight) : float4(0.0F);
        };
        const float4 neighbors = tap(int2(-1, 0)) + tap(int2(1, 0)) + tap(int2(0, -1)) + tap(int2(0, 1));
        const float3 mean = neighbors.a > 0.0F ? neighbors.rgb * (pixel.a / neighbors.a) : detail;
        const float signal = metal::max(0.0F, metal::dot(detail, mean));
        return metal::mix(mean, detail, safe_div(signal, signal + metal::length_squared(detail - mean)));
    };
    const auto restored = [&] { return float4(matched(estimate, int2(position), pixel.a) + (Denoised ? filtered() : detail), pixel.a); };
    output.write(pixel.a > 0.0F ? restored() : pixel, position);
}

INSTANTIATE_KERNEL("apply_residual", reconstruct, false);
INSTANTIATE_KERNEL("denoise_residual", reconstruct, true);

[[kernel]] void cubic_upsample(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> input [[texture(1)]]) {
    const uint2 position = grid_position();
    const float2 scale = float2(texture_extent(input)) / float2(texture_extent(output));
    output.write(cubic_bspline_pixel(input, (float2(position) + 0.5F) * scale, scale != 1.0F), position);
}

// --- [FREQUENCIES]

[[kernel]] void spectral_gain(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Spectral_gain& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const int2 at = int2(position);
    const int2 size(record.width, int(output.get_height()));
    const float2 cycles = float2(metal::min(at, size - at)) / float2(size);
    const float lowest = 1.0F / float(metal::max(size.x, size.y));
    const float ratio = metal::length_squared(float3(cycles, record.knee)) / metal::length_squared(float2(lowest, record.knee));
    output.write(float4(metal::all(at == 0) ? 0.0F : metal::powr(ratio, -0.25F * record.exponent), record.coverage, 0.0F, 0.0F), position);
}

namespace {

constexpr constant uint tile_side = uint(fourier_tile_side);
constexpr constant uint tile_lines = uint(fourier_lines_per_group);
constexpr constant uint tile_scratch = 2U * tile_side * tile_lines;

inline auto tile_origin(const uint index, const uint width, const uint step) -> uint2 {
    const uint columns = 1U + (width - 1U) / step;
    return uint2(index % columns, index / columns) * step;
}

template <typename Load>
inline auto transformed(const uint lane, const Fourier_waves storage, const float sense, const Load load) -> Fourier_waves {
    return Fourier_line{tile_side, lane, tile_side / uint(fourier_samples_per_lane)}(storage, sense, load);
}

template <typename Store>
inline auto stored(const uint lane, const Store store) -> void {
    each(Steps<uint(fourier_samples_per_lane)>(), [&](const uint turn) { store(lane + turn * (tile_side / uint(fourier_samples_per_lane))); });
}

inline auto packed_channels(const float3 light, const uint slice) -> float4 { return slice == 0U ? float4(light.r, 0.0F, light.g, 0.0F) : float4(light.b, 0.0F, 0.0F, 0.0F); }

}

#define FOURIER_GROUP required_threads_per_threadgroup(fourier_tile_side / fourier_samples_per_lane, fourier_lines_per_group, 1)

[[kernel, FOURIER_GROUP]] void fourier_spread_rows(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> spread [[texture(1)]],
    const uint3 element [[thread_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 lines[tile_scratch];
    const int middle = int(spread.get_width() / 2U);
    const float3 spilled = 1.0F / metal::max(1.0F - spread.read(uint2(uint(middle))).rgb, FLT_EPSILON);
    const auto wrapped = [](const uint at) { return at <= tile_side / 2U ? int(at) : int(at) - int(tile_side); };
    const Fourier_waves waves = transformed(local.x, Fourier_line::storage(lines, tile_side, local.y), 1.0F, [&](const uint column) {
        const int2 offset(wrapped(column), wrapped(element.y));
        const bool inside = metal::all(metal::abs(offset) <= middle) && metal::any(offset != 0);
        return packed_channels(inside ? spread.read(uint2(offset + middle)).rgb * spilled : float3(0.0F), element.z);
    });
    stored(local.x, [&](const uint column) { output.write(waves(column), uint2(column, element.y), element.z); });
}

[[kernel, FOURIER_GROUP]] void fourier_spread_columns(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> rows [[texture(1)]],
    const uint3 element [[thread_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 lines[tile_scratch];
    const Fourier_waves waves = transformed(local.x, Fourier_line::storage(lines, tile_side, local.y), 1.0F, [&](const uint row) { return rows.read(uint2(element.y, row), element.z); });
    stored(local.x, [&](const uint row) { output.write(waves(row) / float(tile_side * tile_side), uint2(element.y, row), element.z); });
}

[[kernel, FOURIER_GROUP]] void fourier_tile_rows(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant Fourier_tiles& record [[buffer(0)]],
    const uint3 group [[threadgroup_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]]) {
    constexpr metal::sampler outside(metal::coord::pixel, metal::address::clamp_to_zero);
    threadgroup float4 lines[tile_scratch];
    const uint row = group.y * tile_lines + local.y;
    const int2 origin = int2(tile_origin(record.first + group.x, source.get_width(), tile_side - 2U * record.support)) - int(record.support);
    const Fourier_waves waves = transformed(local.x, Fourier_line::storage(lines, tile_side, local.y), 1.0F, [&](const uint column) {
        const float4 light = source.read(outside, origin + int2(uint2(column, row)));
        return packed_channels(bright_light(light.rgb, record.threshold * light.a, 0.0F), group.z);
    });
    stored(local.x, [&](const uint column) { output.write(waves(column), uint2(group.x * tile_side + column, row), group.z); });
}

[[kernel, FOURIER_GROUP]] void fourier_tile_columns(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> rows [[texture(1)]],
    metal::texture2d_array<float, metal::access::read> spread [[texture(2)]],
    const uint3 group [[threadgroup_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 lines[tile_scratch];
    const uint column = group.x * tile_lines + local.y;
    const Fourier_waves light = transformed(local.x, Fourier_line::storage(lines, tile_side, local.y), 1.0F, [&](const uint row) { return rows.read(uint2(column, row), group.z); });
    const Fourier_waves waves = transformed(local.x, light, -1.0F, [&](const uint row) { return complex_product(light(row), spread.read(uint2(column % tile_side, row), group.z)); });
    stored(local.x, [&](const uint row) { output.write(waves(row), uint2(column, row), group.z); });
}

[[kernel, FOURIER_GROUP]] void fourier_tile_resolve(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d_array<float, metal::access::read> columns [[texture(2)]],
    constant Fourier_tiles& record [[buffer(0)]],
    const uint3 group [[threadgroup_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 lines[tile_scratch];
    threadgroup float2 warm[tile_side * tile_lines];
    const Fourier_waves storage = Fourier_line::storage(lines, tile_side, local.y);
    const uint step = tile_side - 2U * record.support;
    const uint row = group.y * tile_lines + local.y;
    const auto restored = [&](const uint slice) {
        return transformed(local.x, storage, -1.0F, [&](const uint column) { return columns.read(uint2(group.x * tile_side + column, metal::min(record.support + row, tile_side - 1U)), slice); });
    };
    const Fourier_waves first = restored(0U);
    stored(local.x, [&](const uint column) { warm[local.y * tile_side + column] = first(column).xz; });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const Fourier_waves second = restored(1U);
    const uint2 origin = tile_origin(record.first + group.x, output.get_width(), step);
    stored(local.x, [&](const uint column) {
        const uint2 at = origin + uint2(column - record.support, row);
        const bool inside = row < step && column >= record.support && column < record.support + step && metal::all(at < texture_extent(output));
        const auto written = [&] {
            const float4 center = source.read(at);
            const float3 halo = metal::max(float3(warm[local.y * tile_side + column], second(column).x), 0.0F);
            const float3 light = center.rgb + record.intensity * (halo - bright_light(center.rgb, record.threshold * center.a, 0.0F));
            output.write(float4(center.a > 0.0F ? light : float3(0.0F), center.a), at);
        };
        inside ? written() : static_cast<void>(0);
    });
}
