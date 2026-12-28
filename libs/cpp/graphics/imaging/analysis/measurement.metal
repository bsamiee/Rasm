#include <metal_stdlib>

#include "graphics/imaging/color/dither.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "measurement.h"
#include "measurement.hpp"
#include "sorting.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint tile_side = measured_tile_side;
constexpr constant uint group_side = measured_group_side;
constexpr constant uint thread_side = tile_side / group_side;
constexpr constant uint group_size = group_side * group_side;
constexpr constant uint most_tiles = uint(grid_longest_side) / tile_side;
constexpr constant uint columns = measured_columns;
constexpr constant uint part_rows = uint(measured_part_words) / 4U;
constexpr constant uint most_colors = imaging_palette_limit;
constexpr constant float palette_steps = 0x1p19F;
constexpr constant uint scope_planes = imaging_scope_planes;
constexpr constant uint scope_group_bins = 1U << 10U;
constexpr constant uint scope_overlap = 8U;
constexpr constant uint tone_bins = 64U;
constexpr constant float tone_gamma = 2.2F;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [READINGS]

struct Color_reading {
    Imaging_measured settings;

    auto scaled(const float4 value) const -> float4 {
        const bool logarithmic = settings.stops != 0U;
        const bool angular = settings.reading == imaging_reading_turns;
        return metal::select(value, metal::log2(metal::max(value, settings.floor)), bool4(bool2(logarithmic && !angular), bool2(logarithmic)) && !metal::isnan(value));
    }

    auto operator()(const float4 color) const -> float4 {
        const float4 held = measured(settings.measures, settings.light, color);
        const bool3 clipped = color.rgb < settings.limits[0] || color.rgb >= settings.limits[1];
        switch (settings.reading) {
        case imaging_reading_measures:
        case imaging_reading_difference:
        case imaging_reading_slope:
        case imaging_reading_errors:
            return scaled(held);
        case imaging_reading_turns:
            return scaled(float4(metal::cospi(2.0F * held.x), metal::sinpi(2.0F * held.x), held.zw));
        case imaging_reading_clipping:
            return scaled(float4(float3(clipped), float(metal::any(clipped))));
        }
    }
};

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
        const float amount = channel_range(metal::max(metal::abs(color), metal::abs(reference.rgb))).y;
        const float4 joined(channel_range(error).y, error.r + error.g + error.b, metal::length_squared(error), metal::length_squared(reference.rgb));
        return present(settings.reading == imaging_reading_errors ? float4(error, amount) : joined, reference.a > 0.0F);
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

    auto lanes(const float4 color, const uint2 at) const -> float4 {
        const Color_reading reading{settings};
        switch (settings.reading) {
        case imaging_reading_measures:
        case imaging_reading_turns:
        case imaging_reading_clipping:
            return reading(color);
        case imaging_reading_difference:
        case imaging_reading_errors:
            return reading.scaled(difference(color.rgb, at));
        case imaging_reading_slope:
            return reading.scaled(slope(at));
        }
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
        return within ? even * above * placed * selected * covered : 0.0F;
    }

    auto level(const uint2 at) const -> float {
        const float4 color = straight(picture.read(at));
        return present(measured(settings.ranged, settings.light, color), color.a > 0.0F && weight(color, at) > 0.0F);
    }

    auto operator()(const uint2 at) const -> Measured_pixel {
        const float4 color = straight(picture.read(at));
        const float4 held = lanes(color, at);
        const float share = color.a > 0.0F ? weight(color, at) : 0.0F;
        return present(held) && share > 0.0F && metal::isfinite(share) ? Measured_pixel{held, share} : Measured_pixel{float4(0.0F), 0.0F};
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

// --- [RANKS]

struct Share_search {
    Ranks_turn turn;

    auto counts(const float4 pixel) const -> bool { return pixel.a > 0.0F && present(pixel); }

    auto key(const float4 pixel) const -> uint { return ordered_float(turn.order == imaging_ranks_order_greatest ? metal::max3(pixel.r, pixel.g, pixel.b) : pixel.r); }

    auto first_alike(const device Ranks_found* const found, const uint digits) const -> uint {
        return partition_point(0U, turn.count, [&](const uint at) { return found[at].key < digits; });
    }
};

struct Located {
    uint index;
    uint before;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RANKS]

inline auto float_of(const uint key) -> float {
    constexpr uint sign = 1U << 31U;
    return as_type<float>((key & sign) != 0U ? key ^ sign : 0U - key);
}

template <uint Most, typename Read>
[[gnu::always_inline]] inline auto located(const uint count, const uint wanted, const Read read) -> Located {
    uint2 found(0U);
    static_cast<void>(simd_scan<Most>(count, read, [&](const uint index, const uint through) {
        const uint before = through - read(index);
        found = through > wanted && before <= wanted ? uint2(index, wanted - before) : found;
    }));
    const uint2 shared = metal::simd_max(found);
    return {shared.x, shared.y};
}

// --- [PALETTES]

inline auto counted(const float4 pixel) -> bool { return pixel.a > 0.0F && present(pixel); }

inline auto seen(const imaging_palette palette, const float4 color) -> float4 { return palette.perceived != 0U ? float4(rgb_to_oklab(color.rgb, palette.gamut), color.a) : color; }

inline auto stepped(const float amount) -> long { return long(metal::rint(metal::clamp(amount, -HALF_MAX, HALF_MAX) * palette_steps)); }

// --- [SCOPES]

inline auto scope_level(const imaging_scope_levels levels, const float value) -> float {
    const auto logarithmic = [&] {
        const float positive = metal::max(value, 0.0F);
        return metal::fma(levels.toe, metal::min(positive, levels.start) / levels.start, metal::log2(metal::max(positive, levels.start)) - metal::log2(levels.start));
    };
    return present(levels.bins * (levels.stops != 0U ? logarithmic() : value - levels.start), !metal::isnan(value));
}

inline auto scope_place(const thread imaging_scope& scope, const float4 color, const float value, const float2 share) -> float2 {
    const float2 bins(float(scope.columns), float(scope.rows));
    const float level = scope_level(scope.levels, value);
    const auto mapped = [&] {
        const float4 at = transform(scope.to_plane) * float4(color.rgb, 1.0F);
        return present(bins * at.xy / at.w, at.w > 0.0F);
    };
    switch (scope.kind) {
    case imaging_scope_kind_histogram:
        return float2(level, (1.0F - share.y) * bins.y);
    case imaging_scope_kind_waveform:
        return float2(share.x * bins.x, level);
    case imaging_scope_kind_plane:
        return mapped();
    }
}

inline auto scope_bin(const thread imaging_scope& scope, const float4 color, const float4 values, const float2 share, const uint plane) -> int {
    const float2 bins(float(scope.columns), float(scope.rows));
    const float2 place = color.a > 0.0F ? scope_place(scope, color, values[plane], share) : float2(NAN);
    const bool plotted = plane < scope.planes && !metal::any(metal::isnan(place)) && (scope.kind != imaging_scope_kind_plane || metal::all(place >= 0.0F && place <= bins));
    const uint2 bin = plotted ? uint2(metal::clamp(metal::floor(place), float2(0.0F), bins - 1.0F)) : uint2(0U);
    return plotted ? int(bin.y * scope.columns + bin.x) : -1;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [READINGS]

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
    const Measured_picture pixels{picture, other, selection, ranks, settings, texture_extent(picture)};
    const uint2 first = pixels.first();
    const uint2 end = pixels.end();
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
        const Measured_pixel pixel = metal::all(at < end) ? pixels(at) : Measured_pixel{float4(0.0F), 0.0F};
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
        const auto column = [&](const Measured_column which) { return result.amount.x > 0.0F ? result.column(which, float2(pixels.extent), span.x * span.y) : float4(0.0F); };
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
    const Measured_picture pixels{picture, other, selection, ranks, settings, texture_extent(picture)};
    const Measured_pixel pixel = metal::all(position >= pixels.first() && position < pixels.end()) ? pixels(position) : Measured_pixel{float4(0.0F), 0.0F};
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

// --- [RANKS]

[[kernel]] void imaging_ranks_count(device metal::atomic_uint* const counts [[buffer(0)]],
    metal::texture2d<float, metal::access::read> quantities [[texture(0)]],
    const device Ranks_found* const found [[buffer(1)]],
    constant Ranks_turn& turn [[buffer(2)]]) {
    const Share_search ranked{turn};
    const float4 pixel = quantities.read(grid_position());
    const uint digits = ranked.key(pixel) >> turn.shift;
    const uint first = ranked.first_alike(found, digits >> uint(ranks_digit_bits));
    const bool held = ranked.counts(pixel) && first < turn.count && found[metal::min(first, turn.count - 1U)].key == digits >> uint(ranks_digit_bits);
    static_cast<void>(histogram_vote(counts, held ? first * uint(ranks_digits) + digits % uint(ranks_digits) : 0U, uint(held)));
}

[[kernel]] void imaging_ranks_find(device Ranks_found* const next [[buffer(0)]],
    const device uint* const counts [[buffer(1)]],
    const device Ranks_found* const found [[buffer(2)]],
    constant Ranks_turn& turn [[buffer(3)]],
    constant Ranked_share* const shares [[buffer(4)]],
    const uint index [[threadgroup_position_in_grid]]) {
    const Ranks_found held = found[index];
    const device uint* const row = counts + Share_search{turn}.first_alike(found, held.key) * uint(ranks_digits);
    const auto tally = [&](const uint digit) { return row[digit]; };
    const bool opens = turn.shift + uint(ranks_digit_bits) == uint(sizeof(uint) * CHAR_BIT);
    const uint total = opens ? simd_scan<uint(ranks_digits)>(uint(ranks_digits), tally, [](const uint, const uint) {}) : held.total;
    const Located digit = located<uint(ranks_digits)>(uint(ranks_digits), opens ? nearest_rank(total, shares[index].share) - 1U : held.before, tally);
    const Ranks_found refined{(held.key << uint(ranks_digit_bits)) | digit.index, digit.before, total};
    metal::simd_is_first() ? static_cast<void>(next[index] = refined) : static_cast<void>(0);
}

[[kernel]] void imaging_ranks_values(metal::texture2d<float, metal::access::write> table [[texture(0)]],
    const device Ranks_found* const found [[buffer(0)]],
    constant Ranked_share* const shares [[buffer(1)]],
    const uint index [[thread_position_in_grid]]) {
    const Ranks_found held = found[index];
    table.write(held.total > 0U ? float4(float3(float_of(held.key)), float(held.total)) : float4(0.0F), uint2(shares[index].column, 0U));
}

[[kernel]] void imaging_ranks_rows(device metal::atomic_uint* const rows [[buffer(0)]],
    metal::texture2d<float, metal::access::read> quantities [[texture(0)]],
    const device Ranks_found* const found [[buffer(1)]],
    constant Ranks_turn& turn [[buffer(2)]]) {
    const Share_search ranked{turn};
    const uint2 position = grid_position();
    const float4 pixel = quantities.read(position);
    const uint first = ranked.first_alike(found, ranked.key(pixel));
    const bool held = ranked.counts(pixel) && first < turn.count && found[metal::min(first, turn.count - 1U)].key == ranked.key(pixel);
    static_cast<void>(histogram_vote(rows, held ? first * quantities.get_height() + position.y : 0U, uint(held)));
}

[[kernel]] void imaging_ranks_colors(metal::texture2d<float, metal::access::write> table [[texture(0)]],
    metal::texture2d<float, metal::access::read> quantities [[texture(1)]],
    const device uint* const rows [[buffer(0)]],
    const device Ranks_found* const found [[buffer(1)]],
    constant Ranks_turn& turn [[buffer(2)]],
    constant Ranked_share* const shares [[buffer(3)]],
    const uint index [[threadgroup_position_in_grid]]) {
    constexpr uint most = uint(grid_longest_side) / least_lanes;
    const Share_search ranked{turn};
    const Ranks_found held = found[index];
    const device uint* const alike = rows + ranked.first_alike(found, held.key) * quantities.get_height();
    const Located row = located<most>(quantities.get_height(), held.before, [&](const uint y) { return alike[y]; });
    const Located column = located<most>(quantities.get_width(), row.before, [&](const uint x) {
        const float4 pixel = quantities.read(uint2(x, row.index));
        return uint(ranked.counts(pixel) && ranked.key(pixel) == held.key);
    });
    const float4 color(quantities.read(uint2(column.index, row.index)).rgb, float(held.total));
    metal::simd_is_first() ? table.write(held.total > 0U ? color : float4(0.0F), uint2(shares[index].column, 0U)) : static_cast<void>(0);
}

// --- [SCORES]

[[kernel]] void imaging_score_keys(device uint2* const pairs [[buffer(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(0)]],
    metal::texture2d<float, metal::access::read> other [[texture(1)]],
    constant Imaging_measured& settings [[buffer(1)]],
    constant Scored_lane& record [[buffer(2)]]) {
    const uint2 position = grid_position();
    const uint index = position.y * picture.get_width() + position.x;
    const Measured_picture pixels{picture, other, {}, {}, settings, texture_extent(picture)};
    const float value = pixels.lanes(pixels.straight(picture.read(position)), position)[record.lane];
    pairs[index] = uint2(ordered_float(metal::isnan(value) ? -INFINITY : value), index);
}

[[kernel]] void imaging_score_runs(device uint* const starts [[buffer(0)]], const device uint2* const pairs [[buffer(1)]], const uint index [[thread_position_in_grid]]) {
    starts[index] = uint(index == 0U || pairs[index].x != pairs[metal::max(index, 1U) - 1U].x);
}

[[kernel]] void imaging_score_ranks(device float* const scores [[buffer(0)]],
    const device uint2* const pairs [[buffer(1)]],
    const device uint* const runs [[buffer(2)]],
    const device uint* const firsts [[buffer(3)]],
    constant Scored_lane& record [[buffer(4)]],
    const uint index [[thread_position_in_grid]]) {
    const uint next = runs[index + 1U];
    const uint first = firsts[next - 1U];
    const uint last = next < runs[record.count] ? firsts[next] - 1U : record.count - 1U;
    const uint twice = first + last + 1U;
    const int tail = twice < record.count ? -int(twice) : int(2U * record.count - twice);
    scores[4U * pairs[index].y + record.lane] = normal_quantile_from_tail(float(tail) / (2.0F * float(record.count)));
}

[[kernel]] void imaging_score_picture(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device float4* const scores [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(scores[position.y * output.get_width() + position.x], position);
}

// --- [PALETTES]

[[kernel]] void imaging_palette_samples(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> quantities [[texture(1)]]) {
    const uint2 position = grid_position();
    const float2 scale = float2(texture_extent(quantities)) / float2(texture_extent(output));
    output.write(quantities.read(metal::min(uint2(shading::sample_position(position) * scale), texture_extent(quantities) - 1U)), position);
}

[[kernel]] void imaging_palette_gather(device Palette_sums* const sums [[buffer(0)]],
    metal::texture2d<float, metal::access::read> samples [[texture(0)]],
    metal::texture2d<float, metal::access::read> palette [[texture(1)]],
    constant imaging_palette& record [[buffer(1)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 held[most_colors];
    const imaging_palette settings = record;
    const auto entry = cached_table(held, palette, {index, size.x * size.y}, [=](const float4 color) { return seen(settings, color); });
    const uint2 position = grid_position();
    const float4 pixel = samples.read(position);
    const float3 color = seen(settings, pixel).rgb;
    const uint nearest = nearest_entry<most_colors>(settings.count, [&](const uint at) { return metal::distance_squared(color, entry(at).rgb); });
    const float2 place = shading::sample_position(position) / float2(texture_extent(samples));
    const metal::array<float, uint(palette_lanes)> amounts{{pixel.r, pixel.g, pixel.b, place.x, place.y, 1.0F}};
    each(Steps<uint(palette_lanes)>(counted(pixel) ? uint(palette_lanes) : 0U), [&](const uint lane) { add_wide(sums[nearest].words[lane], stepped(pixel.a * amounts[lane])); });
}

[[kernel]] void imaging_palette_means(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> palette [[texture(1)]],
    const device Palette_sums* const sums [[buffer(0)]],
    constant imaging_palette& record [[buffer(1)]]) {
    const uint2 position = grid_position();
    const device auto& own = sums[position.x].words;
    const auto amount = [&](const uint lane) { return float(wide_sum(own[lane])); };
    const float weight = amount(5U);
    const auto mean = [&](const uint lane) { return amount(lane) / weight; };
    const auto color = [&] {
        const long total = fold(Steps<most_colors>(record.count), 0L, [&](const uint at, const long held) { return held + wide_sum(sums[at].words[5]); });
        return weight > 0.0F ? float4(mean(0U), mean(1U), mean(2U), weight / float(total)) : float4(palette.read(uint2(position.x, 0U)).rgb, 0.0F);
    };
    output.write(position.y == 0U ? color() : weight > 0.0F ? float4(mean(3U), mean(4U), 0.0F, weight / palette_steps) : float4(0.0F), position);
}

[[kernel]] void imaging_palette_entries(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> palette [[texture(1)]], constant imaging_palette& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 own = palette.read(uint2(position.x, 0U));
    const uint largest = nearest_entry<most_colors>(record.count, [&](const uint at) { return -palette.read(uint2(at, 0U)).a; });
    output.write(float4(own.a > 0.0F ? own.rgb : palette.read(uint2(largest, 0U)).rgb, 1.0F), position);
}

[[kernel]] void imaging_palette_labels(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> quantities [[texture(1)]],
    metal::texture2d<float, metal::access::read> palette [[texture(2)]],
    constant imaging_palette& record [[buffer(0)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 held[most_colors];
    const imaging_palette settings = record;
    const auto entry = cached_table(held, palette, {index, size.x * size.y}, [=](const float4 color) { return seen(settings, color); });
    const uint2 position = grid_position();
    const float4 pixel = quantities.read(position);
    const float3 color = seen(settings, pixel).rgb;
    const auto distance = [&](const uint at) {
        const float4 center = entry(at);
        return center.a > 0.0F ? metal::distance_squared(color, center.rgb) : INFINITY;
    };
    const uint nearest = nearest_entry<most_colors>(settings.count, distance);
    const bool found = counted(pixel) && metal::isfinite(distance(nearest));
    output.write(found ? float4(float(nearest), shading::sample_position(position) / float2(texture_extent(output)), 1.0F) : float4(-1.0F, 0.0F, 0.0F, 0.0F), position);
}

// --- [SCOPES]

[[kernel]] void imaging_scope_tally(metal::texture2d<float, metal::access::read> picture [[texture(0)]],
    metal::texture2d<float, metal::access::read> other [[texture(1)]],
    metal::texture2d<float, metal::access::sample> selection [[texture(2)]],
    metal::texture2d<float, metal::access::read> ranks [[texture(3)]],
    constant imaging_scope& settings [[buffer(0)]],
    device metal::atomic_uint* const bins [[buffer(2)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    constexpr float most_votes = 65535.0F;
    threadgroup metal::atomic_uint held[scope_group_bins];
    const imaging_scope scope = settings;
    const uint2 position = grid_position();
    const Measured_picture pixels{picture, other, selection, ranks, scope.pixels, texture_extent(picture)};
    const float4 color = straight_color(picture.read(position), scope.pixels.alpha);
    const float4 values = pixels.lanes(color, position);
    const float2 share = shading::sample_position(position) / float2(pixels.extent);
    const float weight = color.a > 0.0F && metal::isfinite(color.a) ? pixels.weight(color, position) : 0.0F;
    const float wanted = weight > 0.0F ? metal::min(weight, most_votes) : 0.0F;
    const uint votes = uint(wanted) + uint(metal::fract(wanted) > unit_draws(position.x, position.y, scope.seed).x);
    const uint cells = scope.columns * scope.rows;
    const auto voted = [&](const auto tallies) {
        return each(Steps<scope_planes>(scope.planes), [&](const uint plane) {
            const int bin = votes > 0U ? scope_bin(scope, color, values, share, plane) : -1;
            return bin >= 0 ? histogram_vote(tallies, plane * cells + uint(bin), votes) : 0U;
        });
    };
    (scope.planes * cells <= scope_group_bins) ? add_tallies(bins, held, scope.planes * cells, {index, size.x * size.y}, voted) : voted(bins);
}

[[kernel]] void imaging_scope_cells(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> picture [[texture(1)]], constant imaging_scope& settings [[buffer(0)]]) {
    const uint2 position = grid_position();
    const imaging_scope scope = settings;
    const float2 share = shading::sample_position(position) / float2(texture_extent(picture));
    const float4 color = straight_color(picture.read(position), scope.pixels.alpha);
    const float4 values = Color_reading{scope.pixels}(color);
    const auto cell = [&](const uint plane) { return float(scope_bin(scope, color, values, share, plane)); };
    output.write(float4(cell(0U), cell(1U), cell(2U), cell(3U)), position);
}

[[kernel]] void imaging_scope_tallies(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant imaging_scope& scope [[buffer(0)]], const device uint* const bins [[buffer(2)]]) {
    const uint2 position = grid_position();
    const uint cell = position.y * scope.columns + position.x;
    const auto tally = [&](const uint plane) { return plane < scope.planes ? float(bins[plane * scope.columns * scope.rows + cell]) : 0.0F; };
    output.write(float4(tally(0U), tally(1U), tally(2U), tally(3U)), position);
}

[[kernel]] void imaging_scope_drawn(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    constant imaging_scope_drawing& drawing [[buffer(0)]],
    constant imaging_scope_mark* const marks [[buffer(1)]],
    const device uint* const tallies [[buffer(2)]]) {
    constexpr uint most_bins = 2U * uint(scope_overlap) + 1U;
    const imaging_scope scope = drawing.scope;
    const uint2 position = grid_position();
    const uint2 bins(scope.columns, scope.rows);
    const uint cells = bins.x * bins.y;
    const uint planes = metal::min(scope.planes, scope_planes);
    const auto inked = [&](const uint plane) { return plane < planes && drawing.inks[plane][3] > 0.0F; };
    const uint4 used(uint(inked(0U)), uint(inked(1U)), uint(inked(2U)), uint(inked(3U)));
    const uint4 before(0U, used.x, used.x + used.y, used.x + used.y + used.z);
    const uint panels = drawing.apart != 0U ? metal::max(before.w + used.w, 1U) : 1U;
    const float2 panel(float(output.get_width()) / float(panels), float(output.get_height()));
    const float2 point(shading::sample_position(position).x, panel.y - shading::sample_position(position).y);
    const uint place = metal::min(uint(point.x / panel.x), panels - 1U);
    const float2 inside(point.x - float(place) * panel.x, point.y);
    const float2 density = float2(bins) / panel;
    const float even = metal::max(drawing.pixels, 1.0F) / float(cells);
    const auto spread = [&](const uint plane, const float2 at, const bool2 axes) {
        const float2 reach = metal::min(metal::max(density, 1.0F), float(scope_overlap));
        const int2 first = int2(metal::ceil(at - 0.5F - reach));
        const uint2 count = metal::select(uint2(1U), uint2(int2(metal::floor(at - 0.5F + reach)) - first) + 1U, axes);
        const auto summed = [&](const uint index, const float2 held) {
            const int2 bin = metal::select(int2(0), first + int2(uint2(index % count.x, index / count.x)), axes);
            const float2 share = metal::select(float2(1.0F), metal::max(1.0F - metal::abs(float2(bin) + 0.5F - at) / reach, 0.0F), axes);
            const bool counted = metal::all(bin >= 0 && bin < int2(bins));
            return counted ? held + share.x * share.y * float2(float(tallies[plane * cells + uint(bin.y) * bins.x + uint(bin.x)]), 1.0F) : held;
        };
        const float2 sum = fold(Steps<most_bins * most_bins>(count.x * count.y), float2(0.0F), summed);
        return safe_div(sum.x, sum.y) / even;
    };
    const auto traced = [&](const uint plane) { return -expm1(-drawing.gain * spread(plane, inside * density, bool2(true))); };
    const auto curved = [&](const uint plane) {
        const auto height = [&](const float across) { return panel.y * metal::saturate(drawing.gain * spread(plane, float2(across * density.x, 0.0F), bool2(true, false))); };
        const float2 ends(height(inside.x - 0.5F), height(inside.x + 0.5F));
        const float low = metal::min(ends.x, ends.y) - 0.5F * drawing.width;
        const float high = metal::max(ends.x, ends.y) + 0.5F * drawing.width;
        const float line = drawing.width > 0.0F ? metal::saturate(metal::min(high, inside.y + 0.5F) - metal::max(low, inside.y - 0.5F)) : 0.0F;
        return metal::max(line, drawing.fill * metal::saturate(0.5F * (ends.x + ends.y) - inside.y + 0.5F));
    };
    const auto over = [](const float4 under, const float4 ink) { return ink + (1.0F - ink.a) * under; };
    const auto added = [](const float4 under, const float4 ink) { return float4(under.rgb + ink.rgb, ink.a + (1.0F - ink.a) * under.a); };
    const float4 trace = fold(Steps<scope_planes>(planes), float4(0.0F), [&](const uint plane, const float4 held) {
        const bool shown = inked(plane) && (drawing.apart == 0U || before[plane] == place);
        return shown ? added(held, (scope.kind == imaging_scope_kind_histogram ? curved(plane) : traced(plane)) * float4(drawing.inks[plane])) : held;
    });
    const uint own = drawing.apart != 0U
                         ? fold(Steps<scope_planes>(planes), metal::max(planes, 1U) - 1U, [&](const uint plane, const uint held) { return inked(plane) && before[plane] == place ? plane : held; })
                         : metal::max(planes, 1U) - 1U;
    const auto marked = [&](const uint index, const float4 under) {
        const imaging_scope_mark mark = marks[index];
        const auto placed = [&](const float3 color, const float2 share) { return scope_place(scope, float4(color, 1.0F), Color_reading{scope.pixels}(float4(color, 1.0F))[own], share) / density; };
        const float2 from = placed(float3(mark.from), float2(mark.from_place));
        const float2 to = placed(float3(mark.to), float2(mark.to_place));
        const float reach = 0.5F * mark.width - metal::length(segment_offset(inside, from, to));
        const float covered = present(from) && present(to) ? metal::saturate(metal::min(reach + 0.5F, mark.width)) : 0.0F;
        return over(under, covered * float4(mark.ink));
    };
    const float4 plot = over(float4(drawing.ground), trace);
    output.write(fold(Steps<uint(imaging_scope_most_marks)>(drawing.marks), plot, marked), position);
}

// --- [CELLS]

[[kernel, max_total_threads_per_threadgroup(imaging_tile_threads)]] void imaging_tile_tones(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> other [[texture(2)]],
    metal::texture2d<float, metal::access::sample> selection [[texture(3)]],
    metal::texture2d<float, metal::access::read> ranks [[texture(4)]],
    constant Imaging_measured& settings [[buffer(0)]],
    constant imaging_tiles& tiles [[buffer(1)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    threadgroup metal::atomic_uint counts[tone_bins];
    threadgroup uint cumulative[tone_bins];
    threadgroup float2 extrema[group_waves];
    threadgroup float2 merged;
    const Measured_picture pixels{picture, other, selection, ranks, settings, texture_extent(picture)};
    const uint2 tile = grid_group(group, size);
    const uint2 first = pixels.first();
    const auto boundary = [&](const uint2 at) { return first + at * (pixels.end() - first) / uint2(tiles.columns, tiles.rows); };
    const uint2 start = boundary(tile);
    const uint2 span = boundary(tile + 1U) - start;
    const Worker worker{index, size.x * size.y};
    const auto over_levels = [&](const auto initial, const auto accumulate) {
        constexpr uint samples_per_thread = (uint(imaging_tile_most_pixels) + uint(imaging_tile_threads) - 1U) / uint(imaging_tile_threads);
        return fold_share<samples_per_thread>(span.x * span.y, worker, initial, [&](const uint offset, const auto held) __attribute__((always_inline)) {
            const float level = pixels.level(start + uint2(offset % span.x, offset / span.x));
            return present(level) ? accumulate(held, metal::saturate(level)) : held;
        });
    };
    const auto ends = [&] {
        const float2 none(-INFINITY);
        const float2 own = over_levels(none, [](const float2 held, const float level) { return metal::max(held, float2(-level, level)); });
        const float2 most = group_reduced(
            own, none, extrema, merged, {wave, waves}, [](const float2 value) { return metal::simd_max(value); }, [](const float2 left, const float2 right) { return metal::max(left, right); });
        return float2(-most.x, most.y);
    };
    const auto ranked = [&] {
        cumulative_histogram(counts, cumulative, worker, wave, [&](const auto vote) {
            return over_levels(0U, [&](const uint, const float level) { return vote(uint(metal::powr(level, 1.0F / tone_gamma) * float(tone_bins - 1U) + 0.5F), 1U); });
        });
        const auto quantile = [&](const float share) {
            return metal::powr(float(histogram_rank(tone_bins, share, [&](const uint at) { return cumulative[at]; })) / float(tone_bins - 1U), tone_gamma);
        };
        return index == 0U && cumulative[tone_bins - 1U] > 0U ? float2(quantile(tiles.low), quantile(tiles.high)) : float2(NAN);
    };
    const float2 tones = tiles.low == 0.0F && tiles.high == 1.0F ? ends() : ranked();
    index == 0U ? output.write(present(tones) ? float4(tones, 0.0F, 1.0F) : float4(0.0F), tile) : void();
}

[[kernel]] void imaging_patch_means(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> other [[texture(2)]],
    metal::texture2d<float, metal::access::sample> selection [[texture(3)]],
    metal::texture2d<float, metal::access::read> ranks [[texture(4)]],
    constant Imaging_measured& settings [[buffer(0)]],
    constant imaging_patches& patches [[buffer(1)]]) {
    constexpr uint most_taps = imaging_patch_most_taps;
    const uint2 position = grid_position();
    const Measured_picture pixels{picture, other, selection, ranks, settings, texture_extent(picture)};
    const float2 low = float2(pixels.first());
    const float2 high = float2(pixels.end());
    const float2 wanted = float2(int2(patches.taps_across, patches.taps_down));
    const uint2 taps = uint2(metal::clamp(wanted, 1.0F, float(most_taps)));
    const float2 center = shading::sample_position(position) / float2(uint2(patches.columns, patches.rows));
    const metal::float4x4 homography = transform(patches.homography);
    const float4 sum = fold(Steps<most_taps * most_taps>(taps.x * taps.y), float4(0.0F), [&](const uint index, const float4 held) {
        const float2 share = shading::sample_position(uint2(index % taps.x, index / taps.x)) / float2(taps) - 0.5F;
        const float4 mapped = homography * float4(center + share * wanted / float2(patches.sides), 0.0F, 1.0F);
        const float2 point = mapped.xy / mapped.w;
        const Measured_pixel pixel = metal::all(point >= low && point < high) ? pixels(uint2(point)) : Measured_pixel{float4(0.0F), 0.0F};
        return held + pixel.weight * float4(pixel.value.rgb, 1.0F);
    });
    output.write(float4(safe_div(sum.rgb, float3(sum.a)), sum.a), position);
}

// --- [SUMS]

[[host_name("imaging_running_sum")]] [[kernel]] void running_sum(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant imaging_running_sum& record [[buffer(0)]],
    const uint2 group [[threadgroup_position_in_grid]]) {
    const uint2 along(uint(record.upright == 0U), uint(record.upright != 0U));
    const uint2 start = group.y * along.yx;
    const uint axis = along.y;
    const uint count = texture_extent(input)[axis];
    const bool whole = record.whole != 0U;
    const uint behind = uint(record.exclusive != 0U && !whole);
    const auto read = [&](const uint at) { return at >= behind ? input.read(start + (at - behind) * along) : float4(0.0F); };
    const float4 total = simd_scan<uint(grid_longest_side) / least_lanes>(count, read, [&](const uint at, const float4 through) { whole ? void() : output.write(through, start + at * along); });
    (whole && metal::simd_is_first()) ? output.write(total, start) : void();
}

[[kernel]] void imaging_digest(metal::texture2d<float, metal::access::read> picture [[texture(0)]],
    device metal::atomic_uint* const digest [[buffer(0)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    constexpr uint words = imaging_digest_words;
    threadgroup metal::atomic_uint sums[words];
    const uint2 position = grid_position();
    const uint4 place = pcg(uint4(position, texture_extent(picture)));
    const uint4 partial = metal::simd_sum(pcg(as_type<uint4>(picture.read(position)) ^ place));
    add_tallies(digest, sums, words, {index, size.x * size.y}, [&](const auto held) {
        return each(Steps<words>(metal::simd_is_first() ? words : 0U), [&](const uint word) { return metal::atomic_fetch_add_explicit(&held[word], partial[word], metal::memory_order_relaxed); });
    });
}
