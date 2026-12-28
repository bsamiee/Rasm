#include <metal_stdlib>

#include "convolution.h"
#include "edges.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/fourier.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint tile_side [[function_constant(convolution_constant_side)]];
constant uint residual_denoised [[function_constant(residual_constant_denoised)]];

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Tile_line {
    static constexpr constant uint side = uint(fourier_tile_side);
    static constexpr constant uint lanes = side / uint(fourier_samples_per_lane);
    static constexpr constant uint count = side * uint(fourier_lines_per_group);

    Fourier_waves waves;
    uint lane;

    static auto of(threadgroup float4* const scratch, const uint3 local) -> Tile_line { return {Fourier_line::storage(scratch, side, local.y), local.x}; }

    template <typename Load>
    auto transformed(const float sense, const Load load) const -> Tile_line {
        return {Fourier_line{side, Worker{lane, lanes}}(waves, sense, load), lane};
    }

    template <typename Store>
    auto stored(const Store store) const -> void {
        each(Steps<uint(fourier_samples_per_lane)>(), [&](const uint turn) { store(lane + turn * lanes, waves(lane + turn * lanes)); });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TAPS]

inline auto window_of(const Convolution record) -> Convolution { return record; }

inline auto window_of(const Convolution_edges record) -> Convolution { return record.window; }

template <typename Read>
[[gnu::always_inline]] inline auto convolved(const Convolution window, const Read read, const device float* weights) -> float4 {
    return fold(Steps<uint(convolution_tap_limit)>(window.width * window.height), float4(0.0F), [&](const uint tap, const float4 sum) {
        return metal::fma(read(uint2(tap % window.width, tap / window.width)), float4(weights[tap]), sum);
    });
}

template <typename Read>
[[gnu::always_inline]] inline auto convolved(const Convolution_edges record, const Read read, const device float* weights) -> float4 {
    struct Responses {
        float3 sum;
        float3 held;
    };

    const uint taps = record.window.width * record.window.height;
    const auto responded = [&](const uint index, const Responses state) {
        const uint tap = index % taps;
        const float3 sum = metal::fma(read(uint2(tap % record.window.width, tap / record.window.width)).rgb, float3(weights[index]), state.sum);
        return tap + 1U < taps ? Responses{sum, state.held} : Responses{float3(0.0F), edge_folded(state.held, sum, record.response.strongest)};
    };
    return edge_resolved(fold(Steps<uint(convolution_tap_limit)>(record.count * taps), Responses{float3(0.0F), float3(0.0F)}, responded).held, record.response);
}

// --- [TILES]

inline auto tile_step(const Fourier_tiles record) -> uint { return Tile_line::side - 2U * record.support; }

inline auto tile_origin(const Fourier_tiles record, const uint tile, const uint width) -> uint2 {
    const uint columns = 1U + (width - 1U) / tile_step(record);
    const uint index = record.first + tile;
    return uint2(index % columns, index / columns) * tile_step(record);
}

inline auto paired(const float3 real, const float3 imaginary, const uint slice) -> float4 {
    return slice == 0U ? float4(real.r, imaginary.r, real.g, imaginary.g) : float4(real.b, imaginary.b, 0.0F, 0.0F);
}

inline auto spreading_light(const Fourier_tiles record, const float4 color) -> float3 { return bright_light(color.rgb, record.threshold * color.a, 0.0F); }

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [TAPS]

template <typename Record>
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
    const Convolution window = window_of(record);
    const uint2 span = size + uint2(window.width, window.height) - 1U;
    const bool clamp = window.across == metal_wrap_mode_code_clamp && window.down == metal_wrap_mode_code_clamp;
    const auto seen = [&](const uint2 origin) {
        return [&, first = int2(origin) + int2(window.origin_x, window.origin_y)](
                   const uint2 tap) { return clamp ? clamped(input, first + int2(tap)) : texel(input, first + int2(tap), window.across, window.down); };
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
        return convolved(record, [&](const uint2 tap) { return tile[(local.y + tap.y) * span.x + local.x + tap.x]; }, weights);
    };
    output.write(ulong(span.x) * span.y <= capacity ? shared() : convolved(record, seen(position), weights), position);
}

INSTANTIATE("convolution", kernel, convolution, Convolution);
INSTANTIATE("convolution_edges", kernel, convolution, Convolution_edges);

[[kernel]] void adaptive_sharpen(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> input [[texture(1)]],
    constant Adaptive_sharpen_parameters& record [[buffer(0)]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position();
    output.write(adaptively_sharpened(input.read(position), record, [&](const float2 offset) { return input.sample(linear, float2(position) + 0.5F + offset); }), position);
}

// --- [RESIDUALS]

[[kernel]] void imaging_residual_restored(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::sample> reference [[texture(2)]],
    metal::texture2d<float, metal::access::sample> estimate [[texture(3)]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position();
    const float4 pixel = source.read(position);
    const float2 extent = float2(texture_extent(output));
    const auto matched = [&](const metal::texture2d<float, metal::access::sample> image, const int2 at, const float coverage) {
        const float4 coarse = image.sample(linear, (float2(at) + 0.5F) / extent);
        return residual_denoised != 0U && coarse.a > 0.0F ? coarse.rgb * (coverage / coarse.a) : coarse.rgb;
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
    const auto restored = [&] { return float4(matched(estimate, int2(position), pixel.a) + (residual_denoised != 0U ? filtered() : detail), pixel.a); };
    output.write(pixel.a > 0.0F ? restored() : pixel, position);
}

[[kernel]] void cubic_upsample(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> input [[texture(1)]]) {
    const uint2 position = grid_position();
    const float2 scale = float2(texture_extent(input)) / float2(texture_extent(output));
    output.write(cubic_bspline(input, (float2(position) + 0.5F) * scale, scale != 1.0F), position);
}

// --- [SPREADS]

[[kernel]] void imaging_convolution_taps(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> spread [[texture(2)]],
    constant imaging_convolution& record [[buffer(0)]]) {
    struct Landed {
        float4 light;
        float4 total;
    };

    const uint2 position = grid_position();
    const convolution::Laid laid{record};
    const int2 first = int2(position) + laid.middle();
    const Landed landed = fold(Steps<uint(convolution_direct_taps)>(laid.record.width * laid.record.height), Landed{float4(0.0F), float4(0.0F)}, [&](const uint index, const Landed held) {
        const uint2 tap(index % laid.record.width, index / laid.record.width);
        const float4 share = convolution::weighed(spread.read(tap).rgb);
        return Landed{metal::fma(share, laid.light(picture, first - int2(tap)), held.light), held.total + share};
    });
    output.write(laid.joined(picture.read(position), safe_div(landed.light, landed.total)), position);
}

[[kernel]] void imaging_fourier_lines(device float4* const lines [[buffer(0)]],
    constant imaging_fourier_lines& record [[buffer(1)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint2 size [[threads_per_threadgroup]],
    const uint2 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 scratch[2U * uint(convolution_line_samples)];
    const uint line = record.first + grid_group(group, size).x * size.y + local.y;
    device float4* const held = lines + ulong(line) * tile_side;
    convolution::Line::of(scratch, tile_side, local).transformed(record.sense, [&](const uint at) { return held[at]; }).stored([&](const uint at, const float4 wave) { held[at] = wave; });
}

[[kernel]] void imaging_convolution_spread(device float4* const spectrum [[buffer(0)]],
    metal::texture2d<float, metal::access::read> spread [[texture(0)]],
    constant imaging_convolution_tiles& record [[buffer(1)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint2 size [[threads_per_threadgroup]],
    const uint2 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 scratch[2U * uint(convolution_line_samples)];
    const convolution::Tiles tiles{record, tile_side};
    const uint2 at = grid_group(group, size);
    const uint index = at.x / 2U;
    const uint plane = at.x % 2U;
    const uint row = at.y * size.y + local.y;
    const uint2 block(index % record.blocks_across, index / record.blocks_across);
    const auto weight = [&](const uint column) {
        const uint3 tap = tiles.spread_tap(block, uint2(column, row), texture_extent(spread));
        const float4 share = convolution::weighed(tap.z != 0U ? spread.read(tap.xy).rgb : float3(0.0F));
        return plane == 0U ? float4(share.r, 0.0F, share.g, 0.0F) : float4(share.b, 0.0F, share.a, 0.0F);
    };
    convolution::Line::of(scratch, tile_side, local).transformed(1.0F, weight).stored([&](const uint column, const float4 wave) { spectrum[tiles.line(index, plane, column) + row] = wave; });
}

[[kernel]] void imaging_convolution_total(device float4* const spectrum [[buffer(0)]], constant imaging_convolution_tiles& record [[buffer(1)]]) {
    const convolution::Tiles tiles{record, tile_side};
    spectrum[tiles.spread_total()] = fold(Steps<uint(convolution_block_limit)>(record.blocks_across * record.blocks_down), float4(0.0F), [&](const uint index, const float4 sum) {
        return sum + float4(spectrum[tiles.line(index, 0U, 0U)].xz, spectrum[tiles.line(index, 1U, 0U)].xz);
    });
}

[[kernel]] void imaging_convolution_rows(device float4* const spectrum [[buffer(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(0)]],
    constant imaging_convolution& stated [[buffer(1)]],
    constant imaging_convolution_tiles& record [[buffer(2)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint2 size [[threads_per_threadgroup]],
    const uint2 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 scratch[2U * uint(convolution_line_samples)];
    const convolution::Laid laid{stated};
    const convolution::Tiles tiles{record, tile_side};
    const uint2 at = grid_group(group, size);
    const uint plane = at.x % 2U;
    const uint line = at.y * size.y + local.y;
    const uint2 tile(at.x / 2U, record.first_row + line / tile_side);
    const uint row = line % tile_side;
    const int2 origin = (int2(tile) - int2(tiles.blocks() - 1U)) * int2(tiles.hop()) - int2(tiles.lead()) + laid.middle();
    const auto light = [&](const uint column) {
        const int2 first = origin + int2(uint2(column, row));
        const float4 real = laid.light(picture, first);
        const float4 imaginary = laid.light(picture, first + int2(int(record.partner * record.hop_across), 0));
        return plane == 0U ? float4(real.r, imaginary.r, real.g, imaginary.g) : float4(real.b, imaginary.b, real.a, imaginary.a);
    };
    const uint place = tiles.place(tile);
    convolution::Line::of(scratch, tile_side, local).transformed(1.0F, light).stored([&](const uint column, const float4 wave) { spectrum[tiles.line(place, plane, column) + row] = wave; });
}

[[kernel]] void imaging_convolution_product(device float4* const landed [[buffer(0)]],
    const device float4* const spectrum [[buffer(1)]],
    const device float4* const spread [[buffer(2)]],
    constant imaging_convolution_tiles& record [[buffer(3)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint2 size [[threads_per_threadgroup]],
    const uint2 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 scratch[2U * uint(convolution_line_samples)];
    const uint2 at = grid_group(group, size);
    convolution::Tiles{record, tile_side}.landed(
        scratch, spectrum, spread, landed, uint2(at.x * size.y + local.y, at.y), local, [](const float4 light, const float4 taps, const float2) { return complex_product(light, taps); });
}

[[kernel]] void imaging_convolution_join(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    const device float4* const landed [[buffer(0)]],
    constant imaging_convolution& stated [[buffer(1)]],
    constant imaging_convolution_tiles& record [[buffer(2)]]) {
    const uint2 position = grid_position();
    const convolution::Laid laid{stated};
    output.write(laid.joined(picture.read(position), convolution::Tiles{record, tile_side}.spread(landed, position)), position);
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

#define FOURIER_GROUP required_threads_per_threadgroup(fourier_tile_side / fourier_samples_per_lane, fourier_lines_per_group, 1)

[[kernel, FOURIER_GROUP]] void fourier_spread_rows(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> spread [[texture(1)]],
    const uint3 element [[thread_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 scratch[2U * Tile_line::count];
    const int middle = int(spread.get_width() / 2U);
    const auto wrapped = [](const uint at) { return at <= Tile_line::side / 2U ? int(at) : int(at) - int(Tile_line::side); };
    const auto halo = [&](const uint column) {
        const int2 offset(wrapped(column), wrapped(element.y));
        const bool inside = metal::all(metal::abs(offset) <= middle) && metal::any(offset != 0);
        return paired(inside ? spread.read(uint2(offset + middle)).rgb : float3(0.0F), float3(0.0F), element.z);
    };
    Tile_line::of(scratch, local).transformed(1.0F, halo).stored([&](const uint column, const float4 wave) { output.write(wave, uint2(column, element.y), element.z); });
}

[[kernel, FOURIER_GROUP]] void fourier_spread_columns(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> rows [[texture(1)]],
    const uint3 element [[thread_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 scratch[2U * Tile_line::count];
    const auto read = [&](const uint column) { return [&, column](const uint row) { return rows.read(uint2(column, row), element.z); }; };
    const float4 whole = fold(Steps<Tile_line::side>(), float4(0.0F), [&, first = read(0U)](const uint row, const float4 sum) { return sum + first(row); });
    const float4 gain = safe_div(float4(1.0F / float(Tile_line::side * Tile_line::side)), whole.xxzz);
    Tile_line::of(scratch, local).transformed(1.0F, read(element.y)).stored([&](const uint row, const float4 wave) { output.write(wave * gain, uint2(element.y, row), element.z); });
}

[[kernel, FOURIER_GROUP]] void fourier_tile_rows(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant Fourier_tiles& record [[buffer(0)]],
    const uint3 group [[threadgroup_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 scratch[2U * Tile_line::count];
    const uint row = group.y * uint(fourier_lines_per_group) + local.y;
    const auto light = [&](const uint tile) {
        return [&, origin = int2(tile_origin(record, 2U * group.x + tile, source.get_width())) - int(record.support)](const uint column) {
            const int2 at = origin + int2(uint2(column, row));
            return metal::all(at >= 0 && at < int2(texture_extent(source))) ? spreading_light(record, source.read(uint2(at))) : float3(0.0F);
        };
    };
    const auto pair = [&, first = light(0U), second = light(1U)](const uint column) { return paired(first(column), second(column), group.z); };
    Tile_line::of(scratch, local).transformed(1.0F, pair).stored([&](const uint column, const float4 wave) { output.write(wave, uint2(group.x * Tile_line::side + column, row), group.z); });
}

[[kernel, FOURIER_GROUP]] void fourier_tile_columns(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> rows [[texture(1)]],
    metal::texture2d_array<float, metal::access::read> spread [[texture(2)]],
    const uint3 group [[threadgroup_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 scratch[2U * Tile_line::count];
    const uint column = group.x * uint(fourier_lines_per_group) + local.y;
    const Tile_line light = Tile_line::of(scratch, local).transformed(1.0F, [&](const uint row) { return rows.read(uint2(column, row), group.z); });
    const auto product = [&](const uint row) { return complex_product(light.waves(row), spread.read(uint2(column % Tile_line::side, row), group.z)); };
    light.transformed(-1.0F, product).stored([&](const uint row, const float4 wave) { output.write(wave, uint2(column, row), group.z); });
}

[[kernel, FOURIER_GROUP]] void fourier_tile_resolve(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d_array<float, metal::access::read> columns [[texture(2)]],
    constant Fourier_tiles& record [[buffer(0)]],
    const uint3 group [[threadgroup_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 scratch[2U * Tile_line::count];
    threadgroup float4 warm[Tile_line::count];
    const uint step = tile_step(record);
    const uint row = group.y * uint(fourier_lines_per_group) + local.y;
    const auto restored = [&](const uint slice) {
        const uint2 first(group.x * Tile_line::side, metal::min(record.support + row, Tile_line::side - 1U));
        return Tile_line::of(scratch, local).transformed(-1.0F, [&](const uint column) { return columns.read(first + uint2(column, 0U), slice); });
    };
    const auto lit = [&](const uint tile, const uint column, const float3 halo) {
        const uint2 inside(column - record.support, row);
        const uint2 at = tile_origin(record, 2U * group.x + tile, output.get_width()) + inside;
        const auto written = [&] {
            const float4 center = source.read(at);
            const float3 change = record.intensity * (metal::max(halo, 0.0F) - spreading_light(record, center));
            output.write(float4(center.a > 0.0F ? center.rgb + change : float3(0.0F), center.a), at);
        };
        metal::all(inside < step && at < texture_extent(output)) ? written() : static_cast<void>(0);
    };
    const auto resolved = [&](const uint column, const float4 wave) {
        const float4 warmer = warm[local.y * Tile_line::side + column];
        lit(0U, column, float3(warmer.xz, wave.x));
        lit(1U, column, float3(warmer.yw, wave.y));
    };
    restored(0U).stored([&](const uint column, const float4 wave) { warm[local.y * Tile_line::side + column] = wave; });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    restored(1U).stored(resolved);
}
