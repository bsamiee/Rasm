#include <metal_stdlib>

#include "convolution.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/fourier.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint tile_side [[function_constant(convolution_constant_side)]];
constant uint correlation_joining [[function_constant(convolution_constant_joining)]];
constant uint residual_denoised [[function_constant(residual_constant_denoised)]];
constexpr constant uint tile_texels = uint(convolution_tile_bytes) / sizeof(float4);

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto clipped(const float4 light, const float clipping) -> bool3 { return light.rgb >= clipping * light.a; }

inline auto tapered(const float2 offset, const float reach) -> float {
    const float2 fall = metal::cos(M_PI_2_F * offset / (reach + 1.0F));
    return fall.x * fall.x * fall.y * fall.y;
}

template <typename Fold>
[[gnu::always_inline]] inline auto windowed(threadgroup float4* const tile,
    const imaging_correlation_window window,
    const metal::texture2d<float, metal::access::read> input,
    const uint2 position,
    const uint2 local,
    const uint2 size,
    const Fold folded) -> float4 {
    const uint2 span = size + uint2(window.filter.width, window.filter.height) - 1U;
    const bool clamp = window.across == metal_wrap_mode_code_clamp && window.down == metal_wrap_mode_code_clamp;
    const auto seen = [&](const uint2 origin) {
        return [&, first = int2(origin) + int2(window.filter.left, window.filter.top)](
                   const uint2 tap) { return clamp ? clamped(input, first + int2(tap)) : texel(input, first + int2(tap), window.across, window.down); };
    };
    const auto shared = [&] {
        const auto read = seen(position - local);
        const uint lanes = size.x * size.y;
        const uint lane = local.y * size.x + local.x;
        const uint texels = span.x * span.y;
        each(Steps<tile_texels>((texels + lanes - 1U - lane) / lanes), [&](const uint turn) {
            const uint index = lane + turn * lanes;
            tile[index] = read(uint2(index % span.x, index / span.x));
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        return folded([&](const uint2 tap) { return tile[(local.y + tap.y) * span.x + local.x + tap.x]; });
    };
    return ulong(span.x) * span.y <= tile_texels ? shared() : folded(seen(position));
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [TAPS]

[[kernel]] void imaging_correlation_taps(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant imaging_correlation_window& window [[buffer(0)]],
    const device float* weights [[buffer(1)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    struct Answers {
        float4 sum;
        float3 held;
    };

    threadgroup float4 tile[tile_texels];
    const uint2 position = grid_position();
    const uint width = window.filter.width;
    const uint taps = width * window.filter.height;
    const bool summed = correlation_joining == uint(imaging_correlation_joining_sum);
    const bool strongest = correlation_joining == uint(imaging_correlation_joining_strongest);
    const auto answered = [&](const auto read) {
        const Answers all = fold(Steps<uint(convolution_tap_limit)>(window.count * taps), Answers{float4(0.0F), float3(0.0F)}, [&](const uint index, const Answers state) {
            const uint tap = index % taps;
            const float4 sum = metal::fma(read(uint2(tap % width, tap / width)), float4(weights[index]), state.sum);
            const auto joined = [&] { return Answers{float4(0.0F), strongest ? metal::max(state.held, metal::abs(sum.rgb)) : metal::fma(sum.rgb, sum.rgb, state.held)}; };
            return summed || tap + 1U < taps ? Answers{sum, state.held} : joined();
        });
        return summed ? window.gain * all.sum : float4(window.gain * (strongest ? all.held : metal::fast::sqrt(all.held)), 1.0F);
    };
    output.write(windowed(tile, window, input, position, local, size, answered), position);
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

[[kernel]] void imaging_cubic_upsample(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> input [[texture(1)]]) {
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

[[host_name("imaging_fourier_lines")]] [[kernel]] void fourier_lines(device float4* const lines [[buffer(0)]],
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

// --- [RESTORING]

[[kernel]] void imaging_deconvolution_gain(device float4* const waves [[buffer(0)]], constant imaging_restoring_filter& record [[buffer(1)]]) {
    const uint2 position = grid_position();
    const uint2 sample(position.y % tile_side, position.x);
    const ulong at = ulong(position.y) * tile_side + position.x;
    const float4 total = waves[2U * tile_side * tile_side];
    const float4 passed = safe_div(waves[at], position.y < tile_side ? total.xxyy : total.zzww);
    const float2 cycles = convolution::Tiles{{}, tile_side}.frequency(sample);
    const float noise = record.noise * (1.0F + record.smoothness * metal::length_squared(cycles));
    const float2 power(metal::length_squared(passed.xy), metal::length_squared(passed.zw));
    waves[at] = passed * float4(1.0F, -1.0F, 1.0F, -1.0F) / (power + noise).xxyy;
}

[[kernel]] void imaging_deconvolution_taps(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const device float4* const waves [[buffer(0)]],
    constant imaging_restoring_filter& record [[buffer(1)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint2 size [[threads_per_threadgroup]],
    const uint2 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 scratch[2U * uint(convolution_line_samples)];
    threadgroup float2 warm[uint(convolution_line_samples)];
    const int side = int(tile_side);
    const int reach = int(output.get_width() / 2U);
    const int2 middle = int2(uint2(record.width, record.height) / 2U);
    const uint row = grid_group(group, size).y * size.y + local.y;
    const int beside = int(row) - reach;
    const uint line = uint((beside - middle.y + 2 * side) % side);
    const auto across = [&](const uint plane) {
        return convolution::Line::of(scratch, tile_side, local).transformed(-1.0F, [&](const uint column) { return waves[ulong(plane * tile_side + column) * tile_side + line]; });
    };
    across(0U).stored([&](const uint at, const float4 wave) { warm[local.y * tile_side + at] = wave.xz; });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    across(1U).stored([&](const uint at, const float4 wave) {
        const int along = (int(at) + middle.x + side / 2) % side - side / 2;
        const auto kept = [&] {
            const float share = tapered(float2(int2(along, beside)), float(reach));
            output.write(share * float4(warm[local.y * tile_side + at], wave.xz), uint2(uint(along + reach), row));
        };
        metal::abs(along) <= reach ? kept() : static_cast<void>(0);
    });
}

[[kernel]] void imaging_deconvolution_bounded(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> restored [[texture(2)]],
    metal::texture2d<float, metal::access::read> least [[texture(3)]],
    metal::texture2d<float, metal::access::read> greatest [[texture(4)]],
    constant imaging_deconvolution& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 light = picture.read(position);
    const float3 low = least.read(position).rgb;
    const float3 high = greatest.read(position).rgb;
    const float3 room = record.overshoot * (high - low);
    const float3 most = metal::select(high + room, float3(INFINITY), clipped(light, record.clipping));
    output.write(float4(metal::clamp(restored.read(position).rgb, metal::max(low - room, 0.0F), most), light.a), position);
}

[[kernel]] void imaging_deconvolution_unclipped(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> spread [[texture(2)]],
    constant imaging_deconvolution& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 light = picture.read(position);
    output.write(float4(metal::select(light.rgb, metal::max(light.rgb, spread.read(position).rgb), clipped(light, record.clipping)), light.a), position);
}
