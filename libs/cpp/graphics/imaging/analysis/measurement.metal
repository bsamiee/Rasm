#include <metal_stdlib>

#include "differences.h"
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
#include "measurement.hxx"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constant bool stated_whole [[function_constant(quantities_constant_whole)]];
constexpr constant uint tile_side = measured_tile_side;
constexpr constant uint group_side = measured_group_side;
constexpr constant uint thread_side = tile_side / group_side;
constexpr constant uint group_size = group_side * group_side;
constexpr constant uint most_tiles = uint(shading_grid_longest_side) / tile_side;
constexpr constant uint columns = imaging_measured_columns;
constexpr constant uint part_rows = measured_part_rows;
constexpr constant uint most_colors = imaging_palette_limit;
constexpr constant float palette_steps = 0x1p19F;
constexpr constant uint scope_planes = imaging_scope_planes;
constexpr constant uint scope_group_bins = 1U << 10U;
constexpr constant uint scope_overlap = 8U;
constexpr constant uint tone_steps MEANING("Of display code from black to white") = 63U;
constexpr constant uint tone_bins MEANING("Steps in all, up to 100 times the light of white") = 512U;
constexpr constant float tone_gamma = 2.2F;

}

// --- [TYPES] ---------------------------------------------------------------------------

struct Palette_sums {
    uint words[palette_lanes][2];
};

static_assert(sizeof(Palette_sums) == palette_lanes * sizeof(ulong));

namespace {

// --- [READINGS]

struct Color_reading {
    imaging_measured settings;

    auto scaled(const float4 value) const -> float4 {
        const bool logarithmic = settings.stops != 0U;
        const bool angular = settings.reading == imaging_reading_turns;
        return metal::select(value, metal::log2(metal::max(value, settings.floor)), bool4(bool2(logarithmic && !angular), bool2(logarithmic)) && !metal::isnan(value));
    }

    template <typename Compared>
    auto of(const float4 color, const Compared compared) const -> float4 {
        const auto turned = [&] {
            const float4 held = measured(settings.measures, settings.light, color);
            return float4(metal::cospi(2.0F * held.x), metal::sinpi(2.0F * held.x), held.zw);
        };
        const bool3 clipped = color.rgb < settings.limits[0] || color.rgb >= settings.limits[1];
        switch (settings.reading) {
        case imaging_reading_measures:
            return scaled(measured(settings.measures, settings.light, color));
        case imaging_reading_turns:
            return scaled(turned());
        case imaging_reading_clipping:
            return scaled(float4(float3(clipped), float(metal::any(clipped))));
        case imaging_reading_difference:
        case imaging_reading_errors:
        case imaging_reading_slope:
            return scaled(compared());
        }
    }

    auto operator()(const float4 color) const -> float4 {
        return of(color, [&] { return measured(settings.measures, settings.light, color); });
    }
};

struct Measured_pixel {
    float4 value;
    float weight;
};

struct Measured_picture {
    metal::array<metal::texture2d<float, metal::access::read>, 3U> pictures;
    metal::texture2d<float> selection;
    imaging_measured settings;
    Measured_place place;
    uint2 extent;

    [[gnu::always_inline]] static auto of(const metal::array<metal::texture2d<float, metal::access::read>, 3U> pictures, const metal::texture2d<float> selection, const Placed_reading reading)
        -> Measured_picture {
        return {pictures, selection, reading.settings, reading.place, texture_extent(pictures[0])};
    }

    auto bounds() const -> Pixel_bounds { return Pixel_bounds::of(settings.region, extent); }

    auto origin() const -> uint2 { return uint2(place.origin.x, place.origin.y); }

    auto whole() const -> uint2 { return uint2(place.whole.x, place.whole.y); }

    auto share(const uint2 at) const -> float2 { return graphics::shading::sample_position(origin() + at) / float2(whole()); }

    auto straight(const float4 texel) const -> float4 {
        const float4 color = straight_color(texel, settings.alpha);
        return color.a > 0.0F && present(color) ? color : float4(0.0F);
    }

    auto selected(const uint2 at) const -> float {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        return metal::is_null_texture(selection) ? 1.0F : metal::saturate(selection.sample(linear, share(at)).r);
    }

    auto difference(const float3 color, const uint2 at) const -> float4 {
        const metal::float3x2 alignment = transform(place.alignment);
        const bool elsewhere = metal::any(alignment[0] != 0.0F || alignment[1] != 0.0F);
        const auto beside = [&] { return metal::all(at < texture_extent(pictures[1])) ? pictures[1].read(at) : float4(0.0F); };
        const float4 reference = straight(elsewhere ? graphics::imaging::aligned(pictures[1], alignment, share(at), float2(whole())) : beside());
        const float3 error = metal::abs(color - reference.rgb);
        const float amount = channel_range(metal::max(metal::abs(color), metal::abs(reference.rgb))).y;
        const float4 joined(channel_range(error).y, error.r + error.g + error.b, metal::length_squared(error), metal::length_squared(reference.rgb));
        return present(settings.reading == imaging_reading_errors ? float4(error, amount) : joined, reference.a > 0.0F);
    }

    auto slope(const uint2 at) const -> float4 {
        const Pixel_bounds held = Pixel_bounds::of(place.region, whole());
        const auto beside = [&](const int2 offset) {
            const uint2 next = uint2(metal::clamp(int2(at) + offset, int2(0), int2(extent) - 1));
            const float4 color = straight(pictures[0].read(held.holds(origin() + next) && selected(next) > 0.0F ? next : at));
            return present(measured(settings.measures.x, settings.light, color), color.a > 0.0F);
        };
        const float2 rise = 0.5F * float2(beside(int2(1, 0)) - beside(int2(-1, 0)), beside(int2(0, -1)) - beside(int2(0, 1)));
        const float steepness = metal::length(rise);
        return float4(steepness * rise, steepness * steepness, metal::max(metal::abs(rise.x), metal::abs(rise.y)));
    }

    auto lanes(const float4 color, const uint2 at) const -> float4 {
        return Color_reading{settings}.of(color, [&] { return settings.reading == imaging_reading_slope ? slope(at) : difference(color.rgb, at); });
    }

    auto band() const -> float2 {
        switch (settings.band) {
        case imaging_measured_band_none:
            return float2(-INFINITY, INFINITY);
        case imaging_measured_band_limits:
            return float2(settings.low, settings.high);
        case imaging_measured_band_ranks:
            return float2(pictures[2].read(uint2(settings.low_rank, 0U)).x, pictures[2].read(uint2(settings.high_rank, 0U)).x);
        }
    }

    auto weight(const float4 color, const uint2 at) const -> float {
        const float2 range = channel_range(color.rgb);
        const float level = measured(settings.ranged, settings.light, color);
        const float2 kept = band();
        const bool2 beyond(level >= kept.x, level <= kept.y);
        const bool within = kept.x <= kept.y ? metal::all(beyond) : metal::any(beyond);
        const float2 exponent(settings.ranged_power, settings.chroma_power);
        const float2 power = metal::select(metal::powr(metal::max(float2(level, range.y - range.x), 0.0F), exponent), float2(1.0F), exponent == 0.0F);
        const float even = settings.gain == 0.0F && settings.offset == 0.0F ? 1.0F : metal::max(metal::fma(settings.gain, power.x * power.y, settings.offset), 0.0F);
        const float above = settings.excess != 0U && settings.band != imaging_measured_band_none ? metal::max(level - kept.x, 0.0F) : 1.0F;
        const float placed = Pixel_bounds::of(settings.center, whole()).holds(origin() + at) ? 1.0F : 1.0F - settings.surround;
        const float covered = settings.coverage != 0U ? metal::saturate(color.a) : 1.0F;
        return within ? even * above * placed * selected(at) * covered : 0.0F;
    }

    auto level(const uint2 at) const -> float {
        const float4 color = straight(pictures[0].read(at));
        return present(measured(settings.ranged, settings.light, color), color.a > 0.0F && weight(color, at) > 0.0F);
    }

    auto operator()(const uint2 at) const -> Measured_pixel {
        const float4 color = straight(pictures[0].read(at));
        const float4 held = lanes(color, at);
        const float share = color.a > 0.0F ? weight(color, at) : 0.0F;
        return present(held) && share > 0.0F && metal::isfinite(share) ? Measured_pixel{held, share} : Measured_pixel{float4(0.0F), 0.0F};
    }

    auto at(const uint2 pixel) const -> Measured_pixel { return bounds().holds(pixel) ? operator()(pixel) : Measured_pixel{float4(0.0F), 0.0F}; }
};

struct Scoped_pixel {
    float4 color;
    float4 values;
    float2 share;
    float weight;

    static auto of(const Measured_picture& picture, const float4 texel, const uint2 at) -> Scoped_pixel {
        const float4 color = straight_color(texel, picture.settings.alpha);
        const bool counts = picture.bounds().holds(at) && color.a > 0.0F && metal::isfinite(color.a);
        return {color, picture.lanes(color, at), picture.share(at), counts ? metal::max(picture.weight(color, at), 0.0F) : 0.0F};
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

    static auto none(const uint read = 0U) -> Measured_part {
        return {float4(0.0F), float4(0.0F), float4(INFINITY), float4(-INFINITY), float4(0.0F), float4(0.0F, -INFINITY, 0.0F, 0.0F), uint4(0U, ~0U, read, 0U)};
    }

    static auto of(const Measured_pixel pixel, const uint2 at) -> Measured_part {
        const float4 value = pixel.value;
        return {
            pixel.weight * value,
            float4(0.0F),
            value,
            value,
            float4(pixel.weight * graphics::shading::sample_position(at), 0.0F, 0.0F),
            float4(pixel.weight, value.x, pixel.weight, 0.0F),
            uint4(1U, (at.y << 16U) | at.x, 0U, 0U)
        };
    }

    static auto held(coherent(device) device uint4* const rows) -> Measured_part {
        const auto real = [&](const uint row) { return as_type<float4>(uint4(rows[row])); };
        const uint4 tally(rows[6]);
        return tally.x > 0U ? Measured_part{real(0U), real(1U), real(2U), real(3U), real(4U), real(5U), tally} : none(tally.z);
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
            uint4(tally.x + other.tally.x, higher ? other.tally.y : tally.y, tally.z + other.tally.z, 0U)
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

    auto column(const imaging_measured_column which, const float2 extent, const float pixels) const -> float4 {
        const auto shared = [&](const float4 total) { return safe_div(total, float4(amount.x)); };
        switch (which) {
        case imaging_measured_column_mean:
            return shared(sum);
        case imaging_measured_column_deviation:
            return metal::sqrt(shared(squares));
        case imaging_measured_column_least:
            return least;
        case imaging_measured_column_greatest:
            return greatest;
        case imaging_measured_column_amount:
            return float4(amount.x, float(tally.x), safe_div(float2(tally.xz), float2(pixels)));
        case imaging_measured_column_place:
            return float4(shared(place).xy, metal::sqrt(shared(place).zw)) / extent.xyxy;
        case imaging_measured_column_peak:
            return float4(graphics::shading::sample_position(uint2(tally.y & 0xFFFFU, tally.y >> 16U)) / extent, amount.yz);
        }
    }
};

static_assert(sizeof(Measured_part) == part_rows * sizeof(uint4));

// --- [RANKS]

struct Share_search {
    Ranks_turn turn;

    auto key(const float4 value, const uint place) const -> ulong {
        return (ulong(ordered_float(turn.order == imaging_ranks_order_greatest ? metal::max3(value.r, value.g, value.b) : value.r)) << 32) | ulong(place);
    }

    auto first_alike(const device Ranks_found* const found, const ulong digits) const -> uint {
        return partition_point(0U, turn.count, [&](const uint at) { return found[at].key < digits; });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READINGS]

inline auto last_tile(coherent(device) device metal::atomic_uint* const handed, threadgroup bool& last, const uint index, const bool leads, const uint count) -> bool {
    index == 0U ? void(last = leads && metal::atomic_fetch_add_explicit(handed, 1U, metal::memory_order_acq_rel, metal::mem_flags::mem_device) + 1U == count) : void();
    metal::threadgroup_barrier(metal::mem_flags::mem_device | metal::mem_flags::mem_threadgroup);
    return last;
}

// --- [PALETTES]

inline auto seen(const imaging_palette palette, const float4 color) -> float4 { return palette.perceived != 0U ? float4(rgb_to_oklab(color.rgb, palette.gamut), color.a) : color; }

inline auto stepped(const float amount) -> long { return long(metal::rint(metal::clamp(amount, -float(HALF_MAX), float(HALF_MAX)) * palette_steps)); }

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

inline auto scope_bin(const thread imaging_scope& scope, const thread Scoped_pixel& pixel, const uint plane) -> int {
    const float2 bins(float(scope.columns), float(scope.rows));
    const float2 place = pixel.weight > 0.0F ? scope_place(scope, pixel.color, pixel.values[plane], pixel.share) : float2(NAN);
    const bool plotted = plane < scope.planes && !metal::any(metal::isnan(place)) && (scope.kind != imaging_scope_kind_plane || metal::all(place >= 0.0F && place <= bins));
    const uint2 bin = plotted ? uint2(metal::clamp(metal::floor(place), float2(0.0F), bins - 1.0F)) : uint2(0U);
    return plotted ? int(bin.y * scope.columns + bin.x) : -1;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [READINGS]

[[host_name("imaging_measured")]] [[kernel, required_threads_per_threadgroup(measured_group_side, measured_group_side, 1)]] void measured_kernel(metal::texture2d<float, metal::access::write> table
    [[texture(0)]],
    const metal::array<metal::texture2d<float, metal::access::read>, 3U> pictures [[texture(1)]],
    metal::texture2d<float> selection [[texture(4)]],
    constant Placed_reading* const rows [[buffer(0)]],
    constant Measured_batch& batch [[buffer(1)]],
    coherent(device) device metal::atomic_uint* const handed [[buffer(2)]],
    coherent(device) device uint4* const parts [[buffer(3)]],
    coherent(device) device uint4* const kept [[buffer(4)]],
    coherent(device) device uint4* const earlier [[buffer(5)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint2 cell [[thread_position_in_threadgroup]],
    const uint index [[thread_index_in_threadgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    threadgroup Measured_part subtotals[group_size / least_lanes];
    threadgroup Measured_part total;
    threadgroup bool last;
    const uint2 extent = texture_extent(pictures[0]);
    const Pixel_bounds whole = Pixel_bounds::of(batch.region, extent);
    const uint2 tiles = metal::max((whole.size() + tile_side - 1U) / tile_side, 1U);
    const uint count = tiles.x * tiles.y;
    const uint2 tile = grid_group(group, uint2(group_side));
    const uint2 origin = whole.first + tile * tile_side;
    const bool leads = index == 0U && metal::all(tile < tiles);
    const auto joined = [&](const Measured_part own) {
        return group_reduced(
            own,
            Measured_part::none(),
            subtotals,
            total,
            {wave, waves},
            [](const Measured_part part) { return part.across(); },
            [](const Measured_part& held, const Measured_part part) { return held.joined(part); });
    };
    each(Steps<uint(measured_batch_rows)>(batch.count), [&](const uint row) {
        const Measured_picture picture = Measured_picture::of(pictures, selection, rows[row]);
        const Pixel_bounds bounds = picture.bounds();
        const bool meets = metal::all(origin < bounds.end && origin + tile_side > bounds.first);
        const Measured_part part = joined(fold(Steps<thread_side * thread_side>(meets ? thread_side * thread_side : 0U), Measured_part::none(), [&](const uint step, const Measured_part held) {
            const uint2 at = origin + cell * thread_side + uint2(step % thread_side, step / thread_side);
            const Measured_pixel pixel = picture.at(at);
            return pixel.weight > 0.0F ? held.joined(Measured_part::of(pixel, picture.origin() + at)) : held;
        }));
        leads ? part.keep(parts + part_rows * ((row * tiles.y + tile.y) * tiles.x + tile.x)) : void();
    });
    const bool finished = last_tile(handed, last, index, leads, count);
    each(Steps<uint(measured_batch_rows)>(finished ? batch.count : 0U), [&](const uint row) {
        const Placed_reading reading = rows[row];
        const uint2 span = Pixel_bounds::of(reading.settings.region, extent).size();
        const Measured_part own = joined(fold_share<most_tiles * most_tiles>(
            count, {index, group_size}, Measured_part::none(), [&](const uint part, const Measured_part held) { return held.joined(Measured_part::held(parts + part_rows * (row * count + part))); }));
        const uint line = batch.first + row;
        const Measured_part result = Measured_part::held(earlier + part_rows * line).joined(own).joined(Measured_part::none(span.x * span.y));
        const auto column = [&](const imaging_measured_column which) {
            const float2 sides(float(reading.place.whole.x), float(reading.place.whole.y));
            return result.amount.x > 0.0F || which == imaging_measured_column_amount ? result.column(which, sides, float(reading.place.pixels)) : float4(0.0F);
        };
        const auto written = [&] { return each(Steps<columns>(), [&](const uint at) { table.write(column(imaging_measured_column(at)), uint2(at, line)); }); };
        const auto single = [&] { table.write(float4(column(reading.settings.column).rgb, result.amount.x), uint2(0U, line)); };
        index == 0U ? result.keep(kept + part_rows * line) : void();
        index == 0U ? table.get_width() == 1U ? single() : void(written()) : void();
    });
}

[[kernel]] void imaging_quantities(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::array<metal::texture2d<float, metal::access::read>, 3U> pictures [[texture(1)]],
    metal::texture2d<float> selection [[texture(4)]],
    metal::texture2d<float, metal::access::read> earlier [[texture(5)]],
    constant Placed_reading& reading [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Measured_picture picture = Measured_picture::of(pictures, selection, reading);
    const uint2 chosen = (2U * position + 1U) * picture.whole() / (2U * texture_extent(output)) - picture.origin();
    const auto read = [&] {
        const Measured_pixel pixel = picture.at(chosen);
        const bool whole = is_function_constant_defined(stated_whole) && stated_whole;
        return whole ? pixel.value : float4(pixel.value.rgb, pixel.weight);
    };
    output.write(picture.bounds().holds(chosen) ? read() : read_or(earlier, position, float4(0.0F)), position);
}

[[host_name("imaging_followed")]] [[kernel]] void followed_kernel(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> table [[texture(1)]],
    metal::texture2d<float, metal::access::read> previous [[texture(2)]],
    constant imaging_followed& settings [[buffer(0)]]) {
    const uint2 position = grid_position();
    const bool single = settings.picture != 0U || table.get_width() == 1U;
    const bool started = !metal::is_null_texture(previous);
    const auto weight = [&](const metal::texture2d<float, metal::access::read> readings) {
        return single ? readings.read(position).a : readings.read(uint2(uint(imaging_measured_column_amount), position.y)).x;
    };
    const float4 seen = table.read(position);
    const float4 held = started ? previous.read(position) : float4(0.0F);
    const bool limited = single || position.x == uint(imaging_measured_column_mean) || position.x == uint(imaging_measured_column_least) || position.x == uint(imaging_measured_column_greatest);
    const float4 wanted = limited ? metal::clamp(seen, settings.least, settings.most) : seen;
    const float4 seconds = metal::select(float4(settings.fall), float4(settings.rise), wanted > held);
    const float4 kept = metal::select(metal::exp(-settings.elapsed / metal::max(seconds, FLT_MIN)), float4(0.0F), seconds <= 0.0F);
    const bool steady = settings.elapsed > 0.0F && started && weight(previous) > 0.0F && present(held) && position.x != uint(imaging_measured_column_amount);
    const float4 next = steady ? metal::mix(wanted, held, kept) : wanted;
    output.write(weight(table) > 0.0F ? single ? float4(next.rgb, seen.a) : next : held, position);
}

// --- [RANKS]

[[kernel]] void imaging_ranks_count(device metal::atomic_uint* const counts [[buffer(0)]],
    const metal::array<metal::texture2d<float, metal::access::read>, 3U> pictures [[texture(0)]],
    metal::texture2d<float> selection [[texture(3)]],
    const device Ranks_found* const found [[buffer(1)]],
    constant Placed_reading& reading [[buffer(2)]],
    constant Ranks_turn& turn [[buffer(3)]]) {
    const Share_search ranked{turn};
    const uint2 position = grid_position();
    const Measured_picture picture = Measured_picture::of(pictures, selection, reading);
    const Measured_pixel pixel = picture.at(position);
    const ulong digits = ranked.key(pixel.value, position.y * picture.extent.x + position.x) >> turn.shift;
    const ulong before = digits >> turn.bits;
    const uint first = ranked.first_alike(found, before);
    const bool held = pixel.weight > 0.0F && first < turn.count && found[metal::min(first, turn.count - 1U)].key == before;
    static_cast<void>(histogram_vote(counts, held ? (first << turn.bits) + (uint(digits) & ((1U << turn.bits) - 1U)) : 0U, uint(held)));
}

[[kernel]] void imaging_ranks_find(device Ranks_found* const next [[buffer(0)]],
    const device uint* const counts [[buffer(1)]],
    const device Ranks_found* const found [[buffer(2)]],
    constant Ranks_turn& turn [[buffer(3)]],
    constant Ranked_share* const shares [[buffer(4)]],
    const uint index [[threadgroup_position_in_grid]]) {
    const Ranks_found held = found[index];
    const device uint* const row = counts + (Share_search{turn}.first_alike(found, held.key) << turn.bits);
    const auto scanned = [&](const auto visit) { return simd_scan<uint(ranks_most_digits)>(1U << turn.bits, [&](const uint digit) { return row[digit]; }, visit); };
    const bool opens = turn.shift + turn.bits == uint(sizeof(ulong) * CHAR_BIT);
    const uint total = opens ? scanned([](const uint, const uint) {}) : held.total;
    const uint wanted = opens ? nearest_rank(total, shares[index].share) - 1U : held.before;
    uint2 reached(0U);
    static_cast<void>(scanned([&](const uint digit, const uint through) {
        const uint before = through - row[digit];
        reached = through > wanted && before <= wanted ? uint2(digit, wanted - before) : reached;
    }));
    const uint2 digit = metal::simd_max(reached);
    const Ranks_found refined{(held.key << turn.bits) | ulong(digit.x), digit.y, total};
    metal::simd_is_first() ? static_cast<void>(next[index] = refined) : static_cast<void>(0);
}

[[kernel]] void imaging_ranks_values(metal::texture2d<float, metal::access::write> table [[texture(0)]],
    const metal::array<metal::texture2d<float, metal::access::read>, 3U> pictures [[texture(1)]],
    metal::texture2d<float> selection [[texture(4)]],
    const device Ranks_found* const found [[buffer(0)]],
    constant Placed_reading& reading [[buffer(1)]],
    constant Ranks_turn& turn [[buffer(2)]],
    constant Ranked_share* const shares [[buffer(3)]],
    const uint index [[thread_position_in_grid]]) {
    const Measured_picture picture = Measured_picture::of(pictures, selection, reading);
    const Ranks_found held = found[index];
    const uint place = uint(held.key);
    const float3 value = turn.shift == 0U ? picture.at(uint2(place % picture.extent.x, place / picture.extent.x)).value.rgb : float3(float_of(uint((held.key << turn.shift) >> 32U)));
    table.write(held.total > 0U ? float4(value, float(held.total)) : float4(0.0F), uint2(shares[index].column, 0U));
}

[[kernel]] void imaging_tallies_joined(
    device uint* const joined [[buffer(0)]], const device uint* const own [[buffer(1)]], const device uint* const earlier [[buffer(2)]], const uint index [[thread_position_in_grid]]) {
    joined[index] = own[index] + earlier[index];
}

// --- [PALETTES]

[[kernel]] void imaging_palette_gather(device Palette_sums* const sums [[buffer(0)]],
    device metal::atomic_uint* const farthest [[buffer(1)]],
    const metal::array<metal::texture2d<float, metal::access::read>, 3U> pictures [[texture(0)]],
    metal::texture2d<float> selection [[texture(3)]],
    metal::texture2d<float, metal::access::read> palette [[texture(4)]],
    constant Placed_reading& reading [[buffer(2)]],
    constant imaging_palette& record [[buffer(3)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 held[most_colors];
    const imaging_palette settings = record;
    const auto entry = cached_table(held, palette, {index, size.x * size.y}, [=](const float4 color) { return seen(settings, color); });
    const uint2 position = grid_position();
    const Measured_picture picture = Measured_picture::of(pictures, selection, reading);
    const Measured_pixel pixel = picture.at(position);
    const float3 color = seen(settings, pixel.value).rgb;
    const uint nearest = nearest_entry<most_colors>(settings.count, [&](const uint at) { return metal::distance_squared(color, entry(at).rgb); });
    const float2 place = picture.share(position);
    const metal::array<float, uint(palette_lanes)> amounts{{pixel.value.r, pixel.value.g, pixel.value.b, place.x, place.y, 1.0F}};
    each(Steps<uint(palette_lanes)>(pixel.weight > 0.0F ? uint(palette_lanes) : 0U), [&](const uint lane) { add_wide(sums[nearest].words[lane], stepped(pixel.weight * amounts[lane])); });
    const float apart = metal::distance(color, entry(nearest).rgb);
    const uint step = pixel.weight > 0.0F ? uint(apart / (1.0F + apart) * float(USHRT_MAX)) : 0U;
    const uint row = (position.y * picture.extent.x + position.x) / palette_slots;
    const uint slot = (position.y * picture.extent.x + position.x) % palette_slots;
    static_cast<void>(step > 0U && row <= USHRT_MAX ? metal::atomic_fetch_max_explicit(farthest + slot, (step << 16U) | row, metal::memory_order_relaxed) : 0U);
}

[[kernel]] void imaging_palette_means(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::array<metal::texture2d<float, metal::access::read>, 3U> pictures [[texture(1)]],
    metal::texture2d<float> selection [[texture(4)]],
    metal::texture2d<float, metal::access::read> palette [[texture(5)]],
    const device Palette_sums* const sums [[buffer(0)]],
    const device uint* const farthest [[buffer(1)]],
    constant Placed_reading& reading [[buffer(2)]],
    constant imaging_palette& record [[buffer(3)]]) {
    const uint2 position = grid_position();
    const device auto& own = sums[position.x].words;
    const auto amount = [&](const uint lane) { return float(wide_sum(own[lane])); };
    const float weight = amount(5U);
    const auto mean = [&](const uint lane) { return amount(lane) / weight; };
    const auto moved = [&] {
        const float3 stood = palette.read(uint2(position.x, 0U)).rgb;
        const uint2 most = fold(Steps<palette_slots>(), uint2(0U), [&](const uint slot, const uint2 held) { return farthest[slot] > held.x ? uint2(farthest[slot], slot) : held; });
        const Measured_picture picture = Measured_picture::of(pictures, selection, reading);
        const uint place = (most.x & uint(USHRT_MAX)) * palette_slots + most.y;
        return most.x > 0U ? picture.at(uint2(place % picture.extent.x, place / picture.extent.x)).value.rgb : stood;
    };
    const bool first_empty = fold(Steps<most_colors>(position.x), true, [&](const uint at, const bool held) { return held && wide_sum(sums[at].words[5]) != 0L; });
    const auto color = [&] {
        const long total = fold(Steps<most_colors>(record.count), 0L, [&](const uint at, const long held) { return held + wide_sum(sums[at].words[5]); });
        return weight > 0.0F ? float4(mean(0U), mean(1U), mean(2U), weight / float(total)) : float4(first_empty ? moved() : palette.read(uint2(position.x, 0U)).rgb, 0.0F);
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
    const metal::array<metal::texture2d<float, metal::access::read>, 3U> pictures [[texture(1)]],
    metal::texture2d<float> selection [[texture(4)]],
    metal::texture2d<float, metal::access::read> palette [[texture(5)]],
    constant Placed_reading& reading [[buffer(0)]],
    constant imaging_palette& record [[buffer(1)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 held[most_colors];
    const imaging_palette settings = record;
    const auto entry = cached_table(held, palette, {index, size.x * size.y}, [=](const float4 color) { return seen(settings, color); });
    const uint2 position = grid_position();
    const Measured_picture picture = Measured_picture::of(pictures, selection, reading);
    const Measured_pixel pixel = picture.at(position);
    const float3 color = seen(settings, pixel.value).rgb;
    const auto distance = [&](const uint at) {
        const float4 center = entry(at);
        return center.a > 0.0F ? metal::distance_squared(color, center.rgb) : INFINITY;
    };
    const uint nearest = nearest_entry<most_colors>(settings.count, distance);
    const bool found = pixel.weight > 0.0F && metal::isfinite(distance(nearest));
    output.write(found ? float4(float(nearest), picture.share(position), 1.0F) : float4(-1.0F, 0.0F, 0.0F, 0.0F), position);
}

// --- [SCOPES]

[[kernel]] void imaging_scope_tally(const metal::array<metal::texture2d<float, metal::access::read>, 3U> pictures [[texture(0)]],
    metal::texture2d<float> selection [[texture(3)]],
    constant Placed_scope* const scopes [[buffer(0)]],
    constant Scope_batch& batch [[buffer(1)]],
    device metal::atomic_uint* const bins [[buffer(2)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    constexpr float most_votes = 65535.0F;
    threadgroup metal::atomic_uint held[scope_group_bins];
    const uint2 position = grid_position();
    const float4 texel = pictures[0].read(position);
    const auto voted = [&](const auto tallies) {
        return each(Steps<uint(imaging_scope_limit)>(batch.count), [&](const uint at) {
            const Placed_scope placed = scopes[at];
            const imaging_scope scope = placed.scope;
            const Scoped_pixel pixel = Scoped_pixel::of(Measured_picture::of(pictures, selection, {scope.pixels, placed.place}), texel, position);
            const float wanted = metal::min(pixel.weight, most_votes);
            const uint votes = uint(wanted) + uint(metal::fract(wanted) > unit_draws(placed.place.origin.x + position.x, placed.place.origin.y + position.y, scope.seed).x);
            return each(Steps<scope_planes>(scope.planes), [&](const uint plane) {
                const int bin = votes > 0U ? scope_bin(scope, pixel, plane) : -1;
                return bin >= 0 ? histogram_vote(tallies, placed.first + plane * scope.columns * scope.rows + uint(bin), votes) : 0U;
            });
        });
    };
    (batch.bins <= scope_group_bins) ? add_tallies(bins, held, batch.bins, {index, size.x * size.y}, voted) : voted(bins);
}

[[kernel]] void imaging_scope_cells(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::array<metal::texture2d<float, metal::access::read>, 3U> pictures [[texture(1)]],
    metal::texture2d<float> selection [[texture(4)]],
    constant Placed_scope& placed [[buffer(0)]]) {
    const uint2 position = grid_position();
    const imaging_scope scope = placed.scope;
    const Scoped_pixel pixel = Scoped_pixel::of(Measured_picture::of(pictures, selection, {scope.pixels, placed.place}), pictures[0].read(position), position);
    const auto cell = [&](const uint plane) { return float(scope_bin(scope, pixel, plane)); };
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
    const float2 point(graphics::shading::sample_position(position).x, panel.y - graphics::shading::sample_position(position).y);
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
        const auto height = [&](const float across)
                                __attribute__((always_inline)) { return panel.y * metal::saturate(drawing.gain * spread(plane, float2(across * density.x, 0.0F), bool2(true, false))); };
        const float2 ends(height(inside.x - 0.5F), height(inside.x + 0.5F));
        const float low = metal::min(ends.x, ends.y) - 0.5F * drawing.width;
        const float high = metal::max(ends.x, ends.y) + 0.5F * drawing.width;
        const float line = drawing.width > 0.0F ? metal::saturate(metal::min(high, inside.y + 0.5F) - metal::max(low, inside.y - 0.5F)) : 0.0F;
        return metal::max(line, drawing.fill * metal::saturate(0.5F * (ends.x + ends.y) - inside.y + 0.5F));
    };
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
        return source_over(under, covered * float4(mark.ink));
    };
    const float4 plot = source_over(float4(drawing.ground), trace);
    output.write(fold(Steps<uint(imaging_scope_most_marks)>(drawing.marks), plot, marked), position);
}

// --- [CELLS]

[[kernel, max_total_threads_per_threadgroup(imaging_tile_threads)]] void imaging_tile_tones(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::array<metal::texture2d<float, metal::access::read>, 3U> pictures [[texture(1)]],
    metal::texture2d<float> selection [[texture(4)]],
    constant Placed_reading& reading [[buffer(0)]],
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
    const Measured_picture picture = Measured_picture::of(pictures, selection, reading);
    const uint2 tile = grid_group(group, size);
    const Pixel_bounds bounds = picture.bounds();
    const auto boundary = [&](const uint2 at) { return bounds.first + at * bounds.size() / uint2(tiles.columns, tiles.rows); };
    const uint2 start = boundary(tile);
    const uint2 span = boundary(tile + 1U) - start;
    const Worker worker{index, size.x * size.y};
    const auto over_levels = [&](const auto initial, const auto accumulate) {
        constexpr uint samples_per_thread = (uint(imaging_tile_most_pixels) + uint(imaging_tile_threads) - 1U) / uint(imaging_tile_threads);
        return fold_share<samples_per_thread>(span.x * span.y, worker, initial, [&](const uint offset, const auto held) __attribute__((always_inline)) {
            const float level = picture.level(start + uint2(offset % span.x, offset / span.x));
            return present(level) ? accumulate(held, metal::max(level, 0.0F)) : held;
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
            return over_levels(0U, [&](const uint, const float level) { return vote(uint(metal::min(metal::powr(level, 1.0F / tone_gamma) * float(tone_steps) + 0.5F, float(tone_bins - 1U))), 1U); });
        });
        const auto quantile = [&](const float share) { return metal::powr(float(histogram_rank(tone_bins, share, [&](const uint at) { return cumulative[at]; })) / float(tone_steps), tone_gamma); };
        return index == 0U && cumulative[tone_bins - 1U] > 0U ? float2(quantile(tiles.low), quantile(tiles.high)) : float2(NAN);
    };
    const float2 tones = tiles.low == 0.0F && tiles.high == 1.0F ? ends() : ranked();
    index == 0U ? output.write(present(tones) ? float4(tones, 0.0F, 1.0F) : float4(0.0F), tile) : void();
}

[[kernel]] void imaging_patch_means(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::array<metal::texture2d<float, metal::access::read>, 3U> pictures [[texture(1)]],
    metal::texture2d<float> selection [[texture(4)]],
    metal::texture2d<float, metal::access::read> earlier [[texture(5)]],
    constant Placed_reading& reading [[buffer(0)]],
    constant imaging_patches& patches [[buffer(1)]]) {
    constexpr uint most_taps = imaging_patch_most_taps;
    const uint2 position = grid_position();
    const Measured_picture picture = Measured_picture::of(pictures, selection, reading);
    const float4 before = read_or(earlier, position, float4(0.0F));
    const float2 wanted = float2(int2(patches.taps_across, patches.taps_down));
    const uint2 taps = uint2(metal::clamp(wanted, 1.0F, float(most_taps)));
    const float2 center = graphics::shading::sample_position(position) / float2(uint2(patches.columns, patches.rows));
    const metal::float4x4 homography = transform(patches.homography);
    const float4 sum = fold(Steps<most_taps * most_taps>(taps.x * taps.y), float4(before.a * before.rgb, before.a), [&](const uint index, const float4 held) {
        const float2 share = graphics::shading::sample_position(uint2(index % taps.x, index / taps.x)) / float2(taps) - 0.5F;
        const float4 mapped = homography * float4(center + share * wanted / float2(patches.sides), 0.0F, 1.0F);
        const float2 point = mapped.xy / mapped.w;
        const Measured_pixel pixel = graphics::shading::inside_extent(point, picture.whole()) ? picture.at(uint2(point) - picture.origin()) : Measured_pixel{float4(0.0F), 0.0F};
        return held + pixel.weight * float4(pixel.value.rgb, 1.0F);
    });
    output.write(float4(safe_div(sum.rgb, float3(sum.a)), sum.a), position);
}

// --- [SUMS]

[[host_name("imaging_running_sum")]] [[kernel]] void running_sum(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> earlier [[texture(2)]],
    constant imaging_running_sum& record [[buffer(0)]],
    constant Placed_reading& reading [[buffer(1)]],
    const uint2 group [[threadgroup_position_in_grid]]) {
    const uint2 along(uint(record.upright == 0U), uint(record.upright != 0U));
    const uint axis = along.y;
    const uint2 line = group.y * along.yx;
    const uint2 place = group.y % uint(shading_grid_longest_side) * along.yx + group.y / uint(shading_grid_longest_side) * along;
    const Pixel_bounds bounds = Pixel_bounds::of(reading.settings.region, texture_extent(input));
    const uint2 start = bounds.first * along + line - uint2(reading.place.origin.x, reading.place.origin.y) * along.yx;
    const bool whole = record.whole != 0U;
    const uint behind = uint(record.exclusive != 0U && !whole);
    const auto read = [&](const uint at) { return at >= behind ? input.read(start + (at - behind) * along) : float4(0.0F); };
    const float4 total = simd_scan<uint(shading_grid_longest_side) / least_lanes>(
        bounds.holds(start) ? bounds.size()[axis] : 0U, read, [&](const uint at, const float4 through) { whole ? void() : output.write(through, start + at * along); });
    (whole && metal::simd_is_first()) ? output.write(total + read_or(earlier, place, float4(0.0F)), place) : void();
}

[[kernel]] void imaging_digest(metal::texture2d<float, metal::access::read> picture [[texture(0)]],
    device metal::atomic_uint* const digest [[buffer(0)]],
    constant Placed_reading& reading [[buffer(1)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    constexpr uint words = imaging_digest_words;
    threadgroup metal::atomic_uint sums[words];
    const uint2 position = grid_position();
    const Measured_place place = reading.place;
    const uint4 key = pcg(uint4(place.origin.x + position.x, place.origin.y + position.y, place.whole.x, place.whole.y));
    const bool counts = Pixel_bounds::of(reading.settings.region, texture_extent(picture)).holds(position);
    const uint4 partial = metal::simd_sum(counts ? pcg(as_type<uint4>(picture.read(position)) ^ key) : uint4(0U));
    add_tallies(digest, sums, words, {index, size.x * size.y}, [&](const auto held) {
        return each(Steps<words>(metal::simd_is_first() ? words : 0U), [&](const uint word) { return metal::atomic_fetch_add_explicit(&held[word], partial[word], metal::memory_order_relaxed); });
    });
}
