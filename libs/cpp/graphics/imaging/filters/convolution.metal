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

constant uint tile_side [[function_constant(imaging_convolution_constant_side)]];
constant uint correlation_joining [[function_constant(imaging_convolution_constant_joining)]];
constant uint residual_denoised [[function_constant(imaging_residual_constant_denoised)]];
constexpr metal::sampler linear_uv(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
constexpr constant uint tile_texels = uint(imaging_convolution_tile_bytes) / sizeof(float4);

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Laid {
    imaging_convolution record;

    auto middle() const -> int2 { return int2(uint2(record.width, record.height) / 2U); }

    auto spreading(const float4 color) const -> float4 {
        const float4 held = present(color) ? color : float4(0.0F);
        return record.lanes == imaging_convolution_lanes_all ? held : float4(bright_light(held.rgb, record.threshold * held.a, 0.0F), held.a);
    }

    template <typename Picture>
    auto light(const Picture picture, const int2 at) const -> float4 {
        return spreading(texel(picture, at, record.across, record.down));
    }

    auto joined(const float4 center, const float4 spread) const -> float4 {
        const bool light = record.lanes == imaging_convolution_lanes_light;
        const float4 landed = light ? metal::max(spread, 0.0F) : spread;
        const float4 color = metal::fma(record.share, landed, center - record.share * spreading(center));
        return light ? float4(center.a > 0.0F ? color.rgb : float3(0.0F), center.a) : color;
    }
};

struct Line {
    uint side;
    uint2 local;
    Fourier_waves waves;

    static auto of(threadgroup float4* const scratch, const uint side, const uint2 local) -> Line { return {side, local, Fourier_line::storage(scratch, side, local.y)}; }

    template <typename Load>
    auto transformed(const float sense, const Load load) const -> Line {
        return {side, local, Fourier_line{side, Worker{local.x, side / uint(imaging_convolution_lane_samples)}}(waves, sense, load)};
    }

    template <typename Store>
    auto stored(const Store store) const -> void {
        each_share<uint(imaging_convolution_line_samples)>(side, Worker{local.x, side / uint(imaging_convolution_lane_samples)}, [&](const uint at) { store(at, waves(at)); });
    }
};

struct Tiles {
    imaging_convolution_tiles record;
    uint side;

    auto hop() const -> uint2 { return uint2(record.hop_across, record.hop_down); }

    auto blocks() const -> uint2 { return uint2(record.blocks_across, record.blocks_down); }

    auto lead() const -> uint2 { return side - hop(); }

    auto line(const uint place, const uint plane, const uint column) const -> uint { return ((2U * place + plane) * side + column) * side; }

    auto place(const uint2 tile) const -> uint { return tile.y % record.rows_held * record.pairs + tile.x; }

    auto spread_total() const -> uint { return line(record.blocks_across * record.blocks_down, 0U, 0U); }

    auto spread_tap(const uint2 block, const uint2 sample, const uint2 extent) const -> uint3 {
        const uint2 tap = block * hop() + sample;
        const bool2 owned = blocks() == 1U || sample < hop();
        return uint3(tap, uint(metal::all(owned && tap < extent)));
    }

    auto spread(const device float4* const landed, const uint2 position) const -> float4 {
        const uint2 tile = position / hop();
        const uint2 within = position % hop();
        const uint pair = (tile.y - record.first_row) * record.partner + tile.x % record.partner;
        const auto lanes = [&](const uint plane) {
            const float4 wave = landed[ulong((2U * pair + plane) * record.hop_down + within.y) * side + lead().x + within.x];
            return tile.x >= record.partner ? wave.yw : wave.xz;
        };
        return float4(lanes(0U), lanes(1U));
    }
};

struct Area_blur {
    imaging_deconvolution record;
    metal::texture2d<float> shares;

    auto over(const metal::texture2d<float> light, const uint2 position) const -> float3 {
        return metal::is_null_texture(shares)
                   ? along_path(light, position)
                   : gathered<float3>([&](const int2 way, const uint2 tap) { return share(tap, float2(position)) * texel(light, int2(position) - way, record.across, record.down).rgb; });
    }

    auto returned(const metal::texture2d<float> light, const uint2 position) const -> float3 {
        const auto evened = [&] {
            const auto sum = gathered<metal::float2x3>([&](const int2 way, const uint2 tap) {
                const int2 landed = int2(position) + way;
                const float3 weight = share(tap, float2(landed));
                return metal::float2x3(weight * texel(light, landed, record.across, record.down).rgb, weight);
            });
            return safe_div(sum[0], sum[1]);
        };
        return metal::is_null_texture(shares) ? along_path(light, position) : evened();
    }

private:
    auto areas() const -> uint2 { return uint2(record.columns, record.rows); }

    auto share(const uint2 tap, const float2 pixel) const -> float3 {
        const float2 place = (float2(uint2(record.origin.x, record.origin.y)) + pixel + 0.5F) / float2(uint2(record.whole.x, record.whole.y));
        const float2 among = record.corners > 0.0F ? place * float2(areas() - 1U) + 0.5F : place * float2(areas());
        return shares.sample(edge_linear, float2(tap * areas()) + metal::clamp(among, 0.5F, float2(areas()) - 0.5F)).rgb;
    }

    template <typename Sum, typename Landed>
    auto gathered(const Landed landed) const -> Sum {
        const uint2 extent(record.filter.width, record.filter.height);
        return fold(Steps<uint(imaging_convolution_tap_limit)>(extent.x * extent.y), Sum(0.0F), [&](const uint index, const Sum held) {
            const uint2 tap(index % extent.x, index / extent.x);
            return held + landed(int2(tap) - int2(extent / 2U), tap);
        });
    }

    auto along_path(const metal::texture2d<float> light, const uint2 position) const -> float3 {
        constexpr uint most = 2U * uint(imaging_deconvolution_most_taps);
        const float2 middle = 0.5F * float2(uint2(record.whole.x, record.whole.y)) - float2(uint2(record.origin.x, record.origin.y));
        const float2 from = graphics::shading::sample_position(position) - middle;
        const float2 shake = float2(record.shake);
        const Steps<most> steps(metal::ceil(metal::length(shake + record.turn * float2(-from.y, from.x))) + 1.0F);
        const float3 sum = fold(steps, float3(0.0F), [&](const uint step, const float3 held) {
            const float moment = (float(step) + 0.5F) / float(steps.count) - 0.5F;
            const metal::float2x2 half_turn = rotation(bearing(0.5F * record.turn * moment));
            return held + trilinear(light, middle + half_turn * (half_turn * from + moment * shake), 0.0F, record.across, record.down).rgb;
        });
        return sum / float(steps.count);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto weighed(const float3 weight) -> float4 { return float4(weight, (weight.r + weight.g + weight.b) / 3.0F); }

inline auto clipped(const float4 light, const float clipping) -> bool3 { return light.rgb >= clipping * light.a; }

inline auto tapered(const float2 offset, const float reach) -> float {
    const float2 fall = metal::cos(M_PI_2_F * offset / (reach + 1.0F));
    return fall.x * fall.x * fall.y * fall.y;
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
        float4 partial;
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
        constexpr uint block = 128U;
        static_assert(block * block == uint(imaging_convolution_tap_limit));
        const uint count = window.count * taps;
        const Answers all = fold(Steps<uint(imaging_convolution_tap_limit)>(count), Answers{}, [&](const uint index, const Answers state) {
            const uint tap = index % taps;
            const float4 partial = metal::fma(read(uint2(tap % width, tap / width)), float4(weights[index]), state.partial);
            const bool join = !summed && tap + 1U == taps;
            const float4 sum = state.sum + partial;
            const auto joined = [&] { return Answers{float4(0.0F), float4(0.0F), strongest ? metal::max(state.held, metal::abs(sum.rgb)) : metal::fma(sum.rgb, sum.rgb, state.held)}; };
            const bool flush = (index + 1U) % block == 0U || index + 1U == count;
            return join ? joined() : flush ? Answers{float4(0.0F), sum, state.held} : Answers{partial, state.sum, state.held};
        });
        return summed ? window.gain * all.sum : float4(window.gain * (strongest ? all.held : metal::fast::sqrt(all.held)), 1.0F);
    };
    const bool clamp = window.across == shading_texture_wrap_clamp && window.down == shading_texture_wrap_clamp;
    const auto seen = [&](const uint2 origin) {
        return [&, first = int2(origin) + int2(window.filter.left, window.filter.top)](
                   const uint2 tap) { return clamp ? clamped(input, first + int2(tap)) : texel(input, first + int2(tap), window.across, window.down); };
    };
    output.write(windowed(tile, size + uint2(width, window.filter.height) - 1U, position, local, size, seen, answered), position);
}

// --- [RESIDUALS]

[[kernel]] void imaging_residual_restored(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::sample> reference [[texture(2)]],
    metal::texture2d<float, metal::access::sample> estimate [[texture(3)]],
    constant imaging_detail& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 pixel = source.read(position);
    const float2 first = float2(uint2(record.origin.x, record.origin.y)) + 0.5F;
    const float2 whole = float2(metal::max(uint2(record.whole.x, record.whole.y), texture_extent(source)));
    const auto matched = [&](const metal::texture2d<float, metal::access::sample> image, const int2 at, const float coverage) {
        const float4 coarse = image.sample(linear_uv, (float2(at) + first) / whole);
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
    const Laid laid{record};
    const int2 first = int2(position) + laid.middle();
    const Landed landed = fold(Steps<uint(imaging_convolution_direct_taps)>(laid.record.width * laid.record.height), Landed{float4(0.0F), float4(0.0F)}, [&](const uint index, const Landed held) {
        const uint2 tap(index % laid.record.width, index / laid.record.width);
        const float4 share = weighed(spread.read(tap).rgb);
        return Landed{metal::fma(share, laid.light(picture, first - int2(tap)), held.light), held.total + share};
    });
    output.write(laid.joined(picture.read(position), safe_div(landed.light, landed.total)), position);
}

[[host_name("imaging_fourier_lines")]] [[kernel]] void fourier_lines(device float4* const lines [[buffer(0)]],
    constant imaging_fourier_lines& record [[buffer(1)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint2 size [[threads_per_threadgroup]],
    const uint2 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 scratch[2U * uint(imaging_convolution_line_samples)];
    const uint line = record.first + grid_group(group, size).x * size.y + local.y;
    device float4* const held = lines + ulong(line) * tile_side;
    Line::of(scratch, tile_side, local).transformed(record.sense, [&](const uint at) { return held[at]; }).stored([&](const uint at, const float4 wave) { held[at] = wave; });
}

[[kernel]] void imaging_convolution_spread(device float4* const spectrum [[buffer(0)]],
    metal::texture2d<float, metal::access::read> spread [[texture(0)]],
    constant imaging_convolution_tiles& record [[buffer(1)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint2 size [[threads_per_threadgroup]],
    const uint2 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 scratch[2U * uint(imaging_convolution_line_samples)];
    const Tiles tiles{record, tile_side};
    const uint2 at = grid_group(group, size);
    const uint index = at.x / 2U;
    const uint plane = at.x % 2U;
    const uint row = at.y * size.y + local.y;
    const uint2 block(index % record.blocks_across, index / record.blocks_across);
    const auto weight = [&](const uint column) {
        const uint3 tap = tiles.spread_tap(block, uint2(column, row), texture_extent(spread));
        const float4 share = weighed(tap.z != 0U ? spread.read(tap.xy).rgb : float3(0.0F));
        return plane == 0U ? float4(share.r, 0.0F, share.g, 0.0F) : float4(share.b, 0.0F, share.a, 0.0F);
    };
    Line::of(scratch, tile_side, local).transformed(1.0F, weight).stored([&](const uint column, const float4 wave) { spectrum[tiles.line(index, plane, column) + row] = wave; });
}

[[kernel]] void imaging_convolution_total(device float4* const spectrum [[buffer(0)]], constant imaging_convolution_tiles& record [[buffer(1)]]) {
    const Tiles tiles{record, tile_side};
    spectrum[tiles.spread_total()] = fold(Steps<uint(imaging_convolution_block_limit)>(record.blocks_across * record.blocks_down), float4(0.0F), [&](const uint index, const float4 sum) {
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
    threadgroup float4 scratch[2U * uint(imaging_convolution_line_samples)];
    const Laid laid{stated};
    const Tiles tiles{record, tile_side};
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
    Line::of(scratch, tile_side, local).transformed(1.0F, light).stored([&](const uint column, const float4 wave) { spectrum[tiles.line(place, plane, column) + row] = wave; });
}

[[kernel]] void imaging_convolution_product(device float4* const landed [[buffer(0)]],
    const device float4* const spectrum [[buffer(1)]],
    const device float4* const spread [[buffer(2)]],
    constant imaging_convolution_tiles& record [[buffer(3)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint2 size [[threads_per_threadgroup]],
    const uint2 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 scratch[2U * uint(imaging_convolution_line_samples)];
    const Tiles tiles{record, tile_side};
    const uint2 at = grid_group(group, size);
    const uint column = at.x * size.y + local.y;
    const uint pair = at.y / 2U;
    const uint plane = at.y % 2U;
    const uint2 past = uint2(pair % record.partner, record.first_row + pair / record.partner) + tiles.blocks() - 1U;
    const uint first = tiles.lead().y;
    const float4 total = spread[tiles.spread_total()];
    const float4 gain = safe_div(float4(1.0F), plane == 0U ? total.xxyy : total.zzww) / float(tile_side * tile_side);
    const auto product = [&](const uint row) {
        return fold(Steps<uint(imaging_convolution_block_limit)>(record.blocks_across * record.blocks_down), float4(0.0F), [&](const uint index, const float4 sum) {
            const uint2 block(index % record.blocks_across, index / record.blocks_across);
            return sum + complex_product(spectrum[tiles.line(tiles.place(past - block), plane, column) + row], gain * spread[tiles.line(index, plane, column) + row]);
        });
    };
    Line::of(scratch, tile_side, local).transformed(-1.0F, product).stored([&](const uint row, const float4 wave) {
        const auto kept = [&] { landed[ulong((2U * pair + plane) * record.hop_down + row - first) * tile_side + column] = wave; };
        row >= first ? kept() : static_cast<void>(0);
    });
}

[[kernel]] void imaging_convolution_join(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    const device float4* const landed [[buffer(0)]],
    constant imaging_convolution& stated [[buffer(1)]],
    constant imaging_convolution_tiles& record [[buffer(2)]]) {
    const uint2 position = grid_position();
    const Laid laid{stated};
    output.write(laid.joined(picture.read(position), Tiles{record, tile_side}.spread(landed, position)), position);
}

// --- [RESTORING]

[[kernel]] void imaging_shake_spread(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant packed_float2& way [[buffer(0)]]) {
    constexpr uint most = 2U * uint(imaging_deconvolution_most_taps);
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(output);
    const float2 place = float2(position) - float2(extent / 2U);
    const Steps<most> steps(2U * metal::max(extent.x, extent.y));
    const float landed = fold(steps, 0.0F, [&](const uint step, const float held) {
        const float2 share = metal::saturate(1.0F - metal::abs(place - float2(way) * ((float(step) + 0.5F) / float(steps.count) - 0.5F)));
        return held + share.x * share.y;
    });
    output.write(float4(float3(landed / float(steps.count)), 1.0F), position);
}

[[kernel]] void imaging_deconvolution_gain(device float4* const waves [[buffer(0)]], constant imaging_restoring_filter& record [[buffer(1)]]) {
    const uint2 position = grid_position();
    const uint2 sample(position.y % tile_side, position.x);
    const ulong at = ulong(position.y) * tile_side + position.x;
    const float4 total = waves[2U * tile_side * tile_side];
    const float4 passed = safe_div(waves[at], position.y < tile_side ? total.xxyy : total.zzww);
    const float2 cycles = float2(int2(sample) - int(tile_side) * int2(2U * sample > tile_side)) / float(tile_side);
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
    threadgroup float4 scratch[2U * uint(imaging_convolution_line_samples)];
    threadgroup float2 warm[uint(imaging_convolution_line_samples)];
    const int side = int(tile_side);
    const int reach = int(output.get_width() / 2U);
    const int2 middle = int2(uint2(record.width, record.height) / 2U);
    const uint row = grid_group(group, size).y * size.y + local.y;
    const int beside = int(row) - reach;
    const uint line = uint((beside - middle.y + 2 * side) % side);
    const auto across = [&](const uint plane) {
        return Line::of(scratch, tile_side, local).transformed(-1.0F, [&](const uint column) { return waves[ulong(plane * tile_side + column) * tile_side + line]; });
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
    metal::texture2d<float> strengths [[texture(5)]],
    constant imaging_deconvolution& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 light = picture.read(position);
    const float3 low = least.read(position).rgb;
    const float3 high = greatest.read(position).rgb;
    const float3 room = record.overshoot * (high - low);
    const float3 most = metal::select(high + room, float3(INFINITY), clipped(light, record.clipping));
    const float3 bounded = metal::clamp(restored.read(position).rgb, metal::max(low - room, 0.0F), most);
    const float strength = metal::is_null_texture(strengths) ? 1.0F : metal::saturate(strengths.sample(linear_uv, graphics::shading::sample_position(position) / float2(texture_extent(picture))).r);
    output.write(float4(strength < 1.0F ? metal::mix(light.rgb, bounded, strength) : bounded, light.a), position);
}

[[kernel]] void imaging_deconvolution_unclipped(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> spread [[texture(2)]],
    constant imaging_deconvolution& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 light = picture.read(position);
    output.write(float4(metal::select(light.rgb, metal::max(light.rgb, spread.read(position).rgb), clipped(light, record.clipping)), light.a), position);
}

// --- [RESTORING_BY_AREA]

[[kernel]] void imaging_corner_spreads(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant imaging_deconvolution& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint2 extent(record.filter.width, record.filter.height);
    const float2 whole = float2(uint2(record.whole.x, record.whole.y));
    const float2 from = (float2(position / extent) / float2(uint2(record.columns, record.rows) - 1U) - 0.5F) * whole;
    const float deviation = metal::max(4.0F * record.corners * metal::length_squared(from) / metal::length_squared(whole), 0.01F);
    const float2 way = float2(int2(position % extent) - int2(extent / 2U));
    output.write(float4(float3(metal::exp(-0.5F * metal::length_squared(way) / (deviation * deviation))), 1.0F), position);
}

[[kernel]] void imaging_area_totals(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> spreads [[texture(1)]], constant imaging_deconvolution& record [[buffer(0)]]) {
    const uint2 area = grid_position();
    const uint2 extent(record.filter.width, record.filter.height);
    const float3 total = fold(Steps<uint(imaging_convolution_tap_limit)>(extent.x * extent.y), float3(0.0F), [&](const uint index, const float3 held) {
        return held + spreads.read(area * extent + uint2(index % extent.x, index / extent.x)).rgb;
    });
    output.write(float4(total, 1.0F), area);
}

[[kernel]] void imaging_area_shares(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> spreads [[texture(1)]],
    metal::texture2d<float, metal::access::read> totals [[texture(2)]],
    constant imaging_deconvolution& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint2 areas(record.columns, record.rows);
    const uint2 area = position % areas;
    output.write(float4(safe_div(spreads.read(area * uint2(record.filter.width, record.filter.height) + position / areas).rgb, totals.read(area).rgb), 1.0F), position);
}

[[kernel]] void imaging_area_missing(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float> estimate [[texture(2)]],
    metal::texture2d<float> shares [[texture(3)]],
    constant imaging_deconvolution& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 light = picture.read(position);
    const float3 missing = light.rgb - Area_blur{record, shares}.over(estimate, position);
    output.write(float4(metal::select(missing, metal::max(missing, 0.0F), clipped(light, record.rounds > 1U ? record.clipping : INFINITY)), light.a), position);
}

[[kernel]] void imaging_area_advanced(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> estimate [[texture(1)]],
    metal::texture2d<float, metal::access::read> before [[texture(2)]],
    metal::texture2d<float> missing [[texture(3)]],
    metal::texture2d<float> shares [[texture(4)]],
    constant imaging_deconvolution& record [[buffer(0)]],
    constant imaging_area_step& step [[buffer(1)]]) {
    constexpr float square_of_turn = 4.0F * M_PI_F * M_PI_F;
    const uint2 position = grid_position();
    const int2 at = int2(position);
    const float4 light = estimate.read(position);
    const auto beside = [&](const int2 offset) { return texel(estimate, at + offset, record.across, record.down).rgb; };
    const float3 curved = 4.0F * light.rgb - beside(int2(-1, 0)) - beside(int2(1, 0)) - beside(int2(0, -1)) - beside(int2(0, 1));
    const float3 held = record.filter.noise * (light.rgb + record.filter.smoothness / square_of_turn * curved);
    const float3 residual = Area_blur{record, shares}.returned(missing, position) - held;
    output.write(float4(light.rgb + step.momentum * (light.rgb - before.read(position).rgb) + step.residual * residual, light.a), position);
}
