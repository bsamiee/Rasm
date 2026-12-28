#include <metal_stdlib>

#include "graphics/imaging/color/measures.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/textures.h"
#include "measurement.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint tile_side = measured_tile_side;
constexpr constant uint group_side = measured_group_side;
constexpr constant uint thread_side = tile_side / group_side;
constexpr constant uint group_size = group_side * group_side;
constexpr constant uint most_tiles = uint(grid_longest_side) / tile_side;
constexpr constant uint columns = measured_columns;
constexpr constant uint part_rows = uint(measured_part_words) / 4U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Measured_pixel {
    float4 value;
    float weight;
};

struct Measured_picture {
    metal::texture2d<float, metal::access::read> picture;
    metal::texture2d<float, metal::access::read> other;
    metal::texture2d<float, metal::access::sample> selection;
    metal::texture2d<float, metal::access::read> ranks;
    Imaging_measured settings;
    uint2 extent;

    static auto inside(const Sample_region region, const uint2 at) -> bool {
        const int2 place = int2(at);
        return metal::all(place >= int2(region.left, region.top) && place < int2(region.right, region.bottom));
    }

    auto first() const -> uint2 { return metal::min(uint2(metal::max(int2(settings.region.left, settings.region.top), int2(0))), extent); }

    auto end() const -> uint2 { return metal::clamp(uint2(metal::max(int2(settings.region.right, settings.region.bottom), int2(0))), first(), extent); }

    auto straight(const float4 texel) const -> float4 {
        const float4 color = straight_color(texel, settings.alpha);
        return color.a > 0.0F && present(color) ? color : float4(0.0F);
    }

    auto difference(const float3 color, const uint2 at) const -> float4 {
        const float4 reference = metal::all(at < texture_extent(other)) ? straight(other.read(at)) : float4(0.0F);
        const float3 error = metal::abs(color - reference.rgb);
        return present(float4(channel_range(error).y, error.r + error.g + error.b, metal::length_squared(error), metal::length_squared(reference.rgb)), reference.a > 0.0F);
    }

    auto slope(const uint2 at) const -> float4 {
        const auto beside = [&](const int2 offset) {
            const float4 color = straight(clamped(picture, int2(at), offset));
            return present(measured(settings.measures.x, settings.light, color), color.a > 0.0F);
        };
        const float2 rise = 0.5F * float2(beside(int2(1, 0)) - beside(int2(-1, 0)), beside(int2(0, -1)) - beside(int2(0, 1)));
        const float steepness = metal::length(rise);
        return float4(steepness * rise, steepness * steepness, metal::max(metal::abs(rise.x), metal::abs(rise.y)));
    }

    auto turned(const float4 held) const -> float4 { return float4(metal::cospi(2.0F * held.x), metal::sinpi(2.0F * held.x), held.zw); }

    auto value(const float4 color, const uint2 at) const -> float4 {
        const bool3 clipped = color.rgb < settings.limits[0] || color.rgb >= settings.limits[1];
        switch (settings.reading) {
        case imaging_reading_measures:
            return measured(settings.measures, settings.light, color);
        case imaging_reading_turns:
            return turned(measured(settings.measures, settings.light, color));
        case imaging_reading_clipping:
            return float4(float3(clipped), float(metal::any(clipped)));
        case imaging_reading_difference:
            return difference(color.rgb, at);
        case imaging_reading_slope:
            return slope(at);
        }
    }

    auto taken(const float4 value) const -> float4 {
        const bool logarithmic = settings.stops != 0U;
        const bool angular = settings.reading == imaging_reading_turns;
        return metal::select(value, metal::log2(metal::max(value, settings.floor)), bool4(bool2(logarithmic && !angular), bool2(logarithmic)));
    }

    auto band() const -> float2 {
        switch (settings.band) {
        case measured_band_none:
            return float2(-INFINITY, INFINITY);
        case measured_band_limits:
            return float2(settings.low, settings.high);
        case measured_band_ranks:
            return float2(ranks.read(uint2(settings.low_rank, 0U)).x, ranks.read(uint2(settings.high_rank, 0U)).x);
        }
    }

    auto weight(const float4 color, const uint2 at) const -> float {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const float2 range = channel_range(color.rgb);
        const float level = measured(settings.ranged, settings.light, color);
        const float2 kept = band();
        const bool2 beyond(level >= kept.x, level <= kept.y);
        const bool within = kept.x <= kept.y ? metal::all(beyond) : metal::any(beyond);
        const float2 exponent(settings.ranged_power, settings.chroma_power);
        const float2 power = metal::select(metal::powr(metal::max(float2(level, range.y - range.x), 0.0F), exponent), float2(1.0F), exponent == 0.0F);
        const float even = settings.gain == 0.0F && settings.offset == 0.0F ? 1.0F : metal::max(metal::fma(settings.gain, power.x * power.y, settings.offset), 0.0F);
        const float above = settings.excess != 0U && settings.band != measured_band_none ? metal::max(level - kept.x, 0.0F) : 1.0F;
        const float placed = inside(settings.center, at) ? 1.0F : 1.0F - settings.surround;
        const float selected = metal::is_null_texture(selection) ? 1.0F : metal::saturate(selection.sample(linear, shading::sample_position(at) / float2(extent)).r);
        const float covered = settings.coverage != 0U ? metal::saturate(color.a) : 1.0F;
        return present(level) && within ? even * above * placed * selected * covered : 0.0F;
    }

    auto operator()(const uint2 at) const -> Measured_pixel {
        const float4 color = straight(picture.read(at));
        const float4 held = value(color, at);
        const float4 read = taken(held);
        const float share = color.a > 0.0F ? weight(color, at) : 0.0F;
        return present(held) && present(read) && share > 0.0F && metal::isfinite(share) ? Measured_pixel{read, share} : Measured_pixel{float4(0.0F), 0.0F};
    }
};

struct Measured_part {
    float4 sum;
    float4 squares;
    float4 least;
    float4 greatest;
    float4 place;
    float4 amount;
    uint4 tally;

    static auto none() -> Measured_part { return {float4(0.0F), float4(0.0F), float4(INFINITY), float4(-INFINITY), float4(0.0F), float4(0.0F, -INFINITY, 0.0F, 0.0F), uint4(0U, ~0U, 0U, 0U)}; }

    static auto of(const Measured_pixel pixel, const uint2 at) -> Measured_part {
        const float4 value = pixel.value;
        return {
            pixel.weight * value,
            float4(0.0F),
            value,
            value,
            float4(pixel.weight * shading::sample_position(at), 0.0F, 0.0F),
            float4(pixel.weight, value.x, pixel.weight, 0.0F),
            uint4(1U, (at.y << 16U) | at.x, 0U, 0U)
        };
    }

    static auto held(coherent(device) device uint4* const rows) -> Measured_part {
        const auto real = [&](const uint row) { return as_type<float4>(uint4(rows[row])); };
        return {real(0U), real(1U), real(2U), real(3U), real(4U), real(5U), uint4(rows[6])};
    }

    auto keep(coherent(device) device uint4* const rows) const -> void {
        const metal::array<uint4, part_rows> words{
            {as_type<uint4>(sum), as_type<uint4>(squares), as_type<uint4>(least), as_type<uint4>(greatest), as_type<uint4>(place), as_type<uint4>(amount), tally}
        };
        each(Steps<part_rows>(), [&](const uint row) { rows[row] = words[row]; });
    }

    auto joined(const Measured_part other) const -> Measured_part {
        const float2 weights(amount.x, other.amount.x);
        const float2 inverse = safe_div(float2(1.0F), weights);
        const float shared = safe_div(weights.x * weights.y, weights.x + weights.y);
        const float4 gap = inverse.y * other.sum - inverse.x * sum;
        const float2 drift = inverse.y * other.place.xy - inverse.x * place.xy;
        const bool higher = other.amount.y > amount.y || (other.amount.y == amount.y && other.tally.y < tally.y);
        return {
            sum + other.sum,
            squares + other.squares + shared * gap * gap,
            metal::min(least, other.least),
            metal::max(greatest, other.greatest),
            place + other.place + float4(float2(0.0F), shared * drift * drift),
            float4(weights.x + weights.y, higher ? other.amount.yz : amount.yz, 0.0F),
            uint4(tally.x + other.tally.x, higher ? other.tally.y : tally.y, 0U, 0U)
        };
    }

    auto across() const -> Measured_part {
        const float weight = metal::simd_sum(amount.x);
        const float4 total = metal::simd_sum(sum);
        const float2 middle = metal::simd_sum(place.xy);
        const float2 inverse = safe_div(float2(1.0F), float2(amount.x, weight));
        const float4 gap = inverse.x * sum - inverse.y * total;
        const float2 drift = inverse.x * place.xy - inverse.y * middle;
        const float peak = metal::simd_max(amount.y);
        const uint at = metal::simd_min(amount.y == peak ? tally.y : ~0U);
        return {
            total,
            metal::simd_sum(squares + amount.x * gap * gap),
            metal::simd_min(least),
            metal::simd_max(greatest),
            float4(middle, metal::simd_sum(place.zw + amount.x * drift * drift)),
            float4(weight, peak, metal::simd_max(tally.y == at ? amount.z : 0.0F), 0.0F),
            uint4(metal::simd_sum(tally.x), at, 0U, 0U)
        };
    }

    auto column(const Measured_column which, const float2 extent, const float pixels) const -> float4 {
        const auto shared = [&](const float4 total) { return safe_div(total, float4(amount.x)); };
        switch (which) {
        case measured_column_mean:
            return shared(sum);
        case measured_column_deviation:
            return metal::sqrt(shared(squares));
        case measured_column_least:
            return least;
        case measured_column_greatest:
            return greatest;
        case measured_column_amount:
            return float4(amount.x, float(tally.x), safe_div(float(tally.x), pixels), 0.0F);
        case measured_column_place:
            return float4(shared(place).xy, metal::sqrt(shared(place).zw)) / extent.xyxy;
        case measured_column_peak:
            return float4(shading::sample_position(uint2(tally.y & 0xFFFFU, tally.y >> 16U)) / extent, amount.yz);
        }
    }
};

static_assert(sizeof(Measured_part) == uint(measured_part_words) * sizeof(uint));

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel, required_threads_per_threadgroup(measured_group_side, measured_group_side, 1)]] void imaging_measured(metal::texture2d<float, metal::access::write> table [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> other [[texture(2)]],
    metal::texture2d<float, metal::access::sample> selection [[texture(3)]],
    metal::texture2d<float, metal::access::read> ranks [[texture(4)]],
    constant Imaging_measured& settings [[buffer(0)]],
    coherent(device) device uint4* const scratch [[buffer(2)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint2 cell [[thread_position_in_threadgroup]],
    const uint index [[thread_index_in_threadgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    threadgroup Measured_part subtotals[group_size / least_lanes];
    threadgroup Measured_part total;
    threadgroup uint finished;
    const Measured_picture measured{picture, other, selection, ranks, settings, texture_extent(picture)};
    const uint2 first = measured.first();
    const uint2 end = measured.end();
    const uint2 tiles = metal::max((end - first + tile_side - 1U) / tile_side, 1U);
    const uint count = tiles.x * tiles.y;
    const uint2 tile = grid_group(group, uint2(group_side));
    const bool counted = metal::all(tile < tiles);
    const auto joined = [&](const Measured_part own) {
        return group_reduced(
            own,
            Measured_part::none(),
            subtotals,
            total,
            {wave, waves},
            [](const Measured_part part) { return part.across(); },
            [](const Measured_part held, const Measured_part part) { return held.joined(part); });
    };
    const uint2 origin = first + tile * tile_side + cell * thread_side;
    const Measured_part whole = joined(fold(Steps<thread_side * thread_side>(), Measured_part::none(), [&](const uint step, const Measured_part held) {
        const uint2 at = origin + uint2(step % thread_side, step / thread_side);
        const Measured_pixel pixel = metal::all(at < end) ? measured(at) : Measured_pixel{float4(0.0F), 0.0F};
        return pixel.weight > 0.0F ? held.joined(Measured_part::of(pixel, at)) : held;
    }));
    coherent(device) device uint4* const parts = scratch + 1;
    const auto handed = [&] {
        whole.keep(parts + part_rows * (tile.y * tiles.x + tile.x));
        return metal::atomic_fetch_add_explicit(reinterpret_cast<coherent(device) device metal::atomic_uint*>(scratch), 1U, metal::memory_order_acq_rel, metal::mem_flags::mem_device) + 1U;
    };
    index == 0U ? void(finished = counted ? handed() : 0U) : void();
    metal::threadgroup_barrier(metal::mem_flags::mem_device | metal::mem_flags::mem_threadgroup);
    each(Steps<1U>(uint(finished == count)), [&](const uint) {
        const Measured_part result = joined(fold_share<most_tiles * most_tiles>(
            count, {index, group_size}, Measured_part::none(), [&](const uint part, const Measured_part held) { return held.joined(Measured_part::held(parts + part_rows * part)); }));
        const float2 span = float2(end - first);
        const auto column = [&](const Measured_column which) { return result.amount.x > 0.0F ? result.column(which, float2(measured.extent), span.x * span.y) : float4(0.0F); };
        const auto written = [&] { return each(Steps<columns>(), [&](const uint at) { table.write(column(Measured_column(at)), uint2(at, settings.row)); }); };
        const auto single = [&] { table.write(float4(column(settings.column).rgb, result.amount.x), uint2(0U, settings.row)); };
        index == 0U ? table.get_width() == 1U ? single() : void(written()) : void();
    });
}

[[kernel]] void imaging_quantities(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> other [[texture(2)]],
    metal::texture2d<float, metal::access::sample> selection [[texture(3)]],
    metal::texture2d<float, metal::access::read> ranks [[texture(4)]],
    constant Imaging_measured& settings [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Measured_picture measured{picture, other, selection, ranks, settings, texture_extent(picture)};
    const Measured_pixel pixel = metal::all(position >= measured.first() && position < measured.end()) ? measured(position) : Measured_pixel{float4(0.0F), 0.0F};
    output.write(float4(pixel.value.rgb, pixel.weight), position);
}

[[kernel]] void imaging_followed(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> table [[texture(1)]],
    metal::texture2d<float, metal::access::read> previous [[texture(2)]],
    constant Imaging_followed& settings [[buffer(0)]]) {
    const uint2 position = grid_position();
    const bool single = settings.picture != 0U || table.get_width() == 1U;
    const bool started = !metal::is_null_texture(previous);
    const auto weight = [&](const metal::texture2d<float, metal::access::read> readings) {
        return single ? readings.read(position).a : readings.read(uint2(uint(measured_column_amount), position.y)).x;
    };
    const float4 seen = table.read(position);
    const float4 held = started ? previous.read(position) : float4(0.0F);
    const bool limited = single || position.x == uint(measured_column_mean) || position.x == uint(measured_column_least) || position.x == uint(measured_column_greatest);
    const float4 wanted = limited ? metal::clamp(seen, settings.least, settings.most) : seen;
    const float4 seconds = metal::select(float4(settings.fall), float4(settings.rise), wanted > held);
    const float4 kept = metal::select(metal::exp(-settings.elapsed / metal::max(seconds, FLT_MIN)), float4(0.0F), seconds <= 0.0F);
    const bool steady = settings.elapsed > 0.0F && started && weight(previous) > 0.0F && present(held) && position.x != uint(measured_column_amount);
    const float4 next = steady ? metal::mix(wanted, held, kept) : wanted;
    output.write(weight(table) > 0.0F ? single ? float4(next.rgb, seen.a) : next : held, position);
}
