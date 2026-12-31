#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/textures.h"

#include "cells.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace graphics::charts {

static inline auto stretched(const metal::texture2d<float, metal::access::read> picture, const float2 at, const float2 extent) -> float4 {
    constexpr shading_texture_wrap edge = shading_texture_wrap_clamp;
    const float2 cell = float2(texture_extent(picture)) / extent;
    return metal::any(cell > 1.0F) ? area_average(picture, at * cell, metal::max(cell, 1.0F)) : bilinear(picture, at * cell, edge, edge);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [COLORS]

[[kernel]] void chart_scaled_colors(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    const metal::texture2d<float, metal::access::read> covered [[texture(2)]],
    const metal::texture2d<float, metal::access::read> labels [[texture(3)]],
    const metal::texture2d<float, metal::access::read> tones [[texture(4)]],
    const metal::texture2d<float, metal::access::read> tints [[texture(5)]],
    const constant chart_scaled& settings [[buffer(0)]],
    const device field_knot* const knots [[buffer(1)]]) {
#pragma METAL fp math_mode(safe)
    constexpr float aligned = 0x1p-6F;
    const uint2 pixel = grid_position();
    const float2 at = graphics::shading::sample_position(pixel);
    const float2 extent = float2(texture_extent(output));
    const chart_frame frame = settings.frame;
    const chart_edge edge = settings.edge;
    const graphics::charts::Lattice lattice(settings.lattice);
    const Value_colors colors = Value_colors::of(settings.scale, settings.ranks, settings.colors, knots);
    const float2 shares = graphics::charts::shares_at(frame, at);
    const float2 place = lattice.place(frame, shares);
    const auto located = [&](const float2 step) { return lattice.place(frame, graphics::charts::shares_beside(frame, shares, at + step)); };
    const float2 span = metal::abs(located(float2(1.0F, 0.0F)) - place) + metal::abs(located(float2(0.0F, 1.0F)) - place);
    const bool hexagonal = settings.lattice.cell == chart_cell_hexagonal;
    const bool shaped = hexagonal || settings.sizing > 0.0F || metal::any(float4(edge.corners) > 0.0F) || metal::any(float2(edge.gap) > 0.0F);
    const bool open = metal::all(span < 1.0F);
    const auto tallied = [&](const uint2 cell) {
        const graphics::charts::Reading reading = graphics::charts::Reading::of(picture.read(lattice.texel(cell, picture.get_width())), settings);
        const bool held = metal::isfinite(reading.value);
        return reading.coverage > 0.0F ? reading.coverage * float3(held ? reading.value : 0.0F, float(held), 1.0F) : float3(0.0F);
    };
    const auto measured = [&](const float2 point) {
        const int2 nearest = lattice.cell(point);
        const auto alone = [&] { return lattice.contains(nearest) ? tallied(uint2(nearest)) : float3(0.0F); };
        const auto spread = [&] {
            const Footprint footprint(point, metal::max(span, settings.smoothing));
            return fold_footprint(
                footprint, uint2(settings.lattice.columns, settings.lattice.rows), float3(0.0F), [&](const uint2 cell, const float share, const float3 sum) { return sum + share * tallied(cell); });
        };
        const bool matched = metal::all(metal::abs(metal::fract(point) - 0.5F) < aligned && metal::abs(span - 1.0F) < aligned);
        return !present(point + span) ? float3(0.0F) : (open && (hexagonal || (shaped && settings.smoothing <= 0.0F))) || matched ? alone() : spread();
    };
    const float3 center = measured(place);
    const float value = center.x / center.y;
    const auto valued = [&] {
        const auto steep = [&](const float2 step) {
            const auto away = [&](const float2 toward) {
                const float3 beside = measured(located(toward));
                return beside.y > 0.0F ? shading_value_scale_rise(settings.scale, value, beside.x / beside.y) : NAN;
            };
            const float least = metal::precise::fmin(away(step), away(-step));
            return metal::isfinite(least) ? least : 0.0F;
        };
        const float2 slope(steep(float2(1.0F, 0.0F)), steep(float2(0.0F, 1.0F)));
        const float4 answered = colors.across(value, slope);
        const auto tinted = [&] {
            const int2 cell = metal::clamp(lattice.cell(place), int2(0), int2(lattice.counts) - 1);
            const float4 tint = tints.read(lattice.texel(uint2(cell), tints.get_width()));
            return float4(tint.rgb, tint.a * answered.a);
        };
        const float light = metal::is_null_texture(tones) ? 1.0F : metal::mix(settings.tones.x, settings.tones.y, graphics::charts::stretched(tones, at, extent)[uint(settings.tone) & 3U]);
        const float4 color = metal::is_null_texture(tints) ? answered : tinted();
        const auto smoothed = [&] {
            const auto rise = [&](const float2 step) {
                const float3 other = measured(located(step));
                const float next = other.y > 0.0F ? other.x / other.y : value;
                return shading_value_scale_delta(settings.scale, value, next);
            };
            const float a = rise(float2(-1, -1)) - rise(float2(1, 1));
            const float b = rise(float2(1, -1)) - rise(float2(-1, 1));
            return (float2(b - a, -a - b) + 2.0F * float2(rise(float2(1, 0)) - rise(float2(-1, 0)), rise(float2(0, 1)) - rise(float2(0, -1)))) / 8.0F;
        };
        const bool lit = settings.lines.interval > 0.0F && metal::any(float2(settings.lines.light) != 0.0F);
        const float4 ink = graphics::charts::isoline_ink(settings.lines, settings.scale, value, lit ? smoothed() : slope);
        const float kept = ink.w > 0.0F && !metal::is_null_texture(labels) ? 1.0F - metal::saturate(graphics::charts::stretched(labels, at, extent).r) : 1.0F;
        return source_over(premultiply(float4(color.rgb * light, color.a)), premultiply(ink, kept));
    };
    const auto missed = [&] {
        const metal::float2x2 step(float2(1.0F, 0.0F), float2(0.0F, -1.0F));
        const float hatched = settings.hatch_ink.w > 0.0F && settings.hatch.spacing > 0.0F ? hatch_coverage(settings.hatch, float2(at.x, -at.y), step, 1.0F, 0U) : 0.0F;
        return source_over(premultiply(float4(settings.missing)), premultiply(float4(settings.hatch_ink), hatched));
    };
    const auto drawn = [&] {
        const float held = center.y / center.z;
        const float shown = settings.sizing > 0.0F && held > 0.0F ? metal::mix(1.0F, metal::sqrt(metal::saturate(colors.share(value))), settings.sizing) : 1.0F;
        const float cell = shaped && open ? lattice.coverage(frame, at, lattice.cell(place), shown, edge) : 1.0F;
        const float mask = metal::is_null_texture(covered) ? 1.0F : metal::saturate(graphics::charts::stretched(covered, at, extent)[uint(settings.coverage) & 3U]);
        const float4 filled = (held > 0.0F ? held * valued() : float4(0.0F)) + (held < 1.0F ? (1.0F - held) * missed() : float4(0.0F));
        return display_encoded(filled * (metal::saturate(center.z) * cell * mask), settings.encoding);
    };
    output.write(center.z > 0.0F ? drawn() : float4(0.0F), pixel);
}

// --- [CELLS]

[[kernel]] void chart_cells_stored(const metal::texture2d<float, metal::access::write> picture [[texture(0)]], const constant chart_cells& settings [[buffer(0)]]) {
    const uint2 cell = grid_position();
    picture.write(float4(graphics::charts::column_value(settings.values, cell.y * settings.columns + cell.x)), cell + uint2(settings.left, settings.top));
}

[[kernel]] void chart_cell_read(device float4& found [[buffer(0)]], const metal::texture2d<float, metal::access::read> picture [[texture(0)]], const constant uint2& cell [[buffer(1)]]) {
    found = picture.read(cell);
}

// --- [RANKS]

[[kernel]] void chart_rank_counts(
    const metal::texture2d<float, metal::access::read> picture [[texture(0)]], device metal::atomic_uint* const counts [[buffer(0)]], const constant chart_scaled& settings [[buffer(1)]]) {
#pragma METAL fp math_mode(safe)
    const graphics::charts::Lattice lattice(settings.lattice);
    const graphics::charts::Reading reading = graphics::charts::Reading::of(picture.read(lattice.texel(grid_position(), picture.get_width())), settings);
    const uint bin = ordered_float(reading.value) / (~0U / chart_rank_bins + 1U);
    metal::isfinite(reading.value) && reading.coverage > 0.0F ? void(metal::atomic_fetch_add_explicit(&counts[bin], 1U, metal::memory_order_relaxed)) : void();
}

[[kernel]] void chart_rank_values(const metal::texture2d<float, metal::access::write> values [[texture(0)]], const device uint* const sums [[buffer(0)]], const constant uint& count [[buffer(1)]]) {
    constexpr uint width = ~0U / chart_rank_bins + 1U;
    const uint rank = grid_index().x;
    const uint total = sums[chart_rank_bins];
    const ulong intervals = count - 1U;
    const ulong wanted = ulong(total) * rank;
    const auto ranked = [&] {
        const ulong least = metal::max(wanted, 1UL);
        const uint bin = partition_point(0U, chart_rank_bins - 1U, [&](const uint index) { return intervals * sums[index + 1U] < least; });
        const float share = float(wanted - intervals * sums[bin]) / float(intervals * (sums[bin + 1U] - sums[bin]));
        const float low = float_of(metal::max(bin * width, ordered_float(-FLT_MAX)));
        const float high = float_of(bin * width + (width - 1U));
        return metal::mix(low, high, share);
    };
    values.write(float4(total > 0U ? ranked() : NAN), uint2(rank, 0U));
}

// --- [BINS]

[[kernel]] void chart_bins_add(device metal::atomic_uint* const bins [[buffer(0)]], const constant chart_binning& settings [[buffer(1)]]) {
#pragma METAL fp math_mode(safe)
    constexpr auto relaxed = metal::memory_order_relaxed;
    constexpr size_t words = sizeof(chart_bin) / sizeof(uint);
    const uint row = grid_index().x;
    const uint categories = settings.category.knots;
    const float number = graphics::charts::column_value(settings.value, row);
    const uint cell =
        metal::isfinite(number) ? chart_lattice_index(settings.lattice, graphics::charts::column_value(settings.rows.across, row), graphics::charts::column_value(settings.rows.up, row)) : ~0U;
    const auto added = [&] {
        device metal::atomic_uint* const bin = bins + size_t(cell) * words;
        const auto measured = [&] {
            const uint bits = ordered_float(number);
            metal::atomic_fetch_add_explicit(reinterpret_cast<device metal::atomic_float*>(&bin[1]), number, relaxed);
            metal::atomic_fetch_max_explicit(&bin[2], ~bits, relaxed);
            metal::atomic_fetch_max_explicit(&bin[3], bits, relaxed);
        };
        const auto counted = [&] {
            const float category = graphics::charts::column_value(settings.category.column, row);
            const size_t first = size_t(settings.lattice.columns) * settings.lattice.rows * words + size_t(cell) * categories;
            const bool named = category >= 0.0F && category < float(categories);
            named ? void(metal::atomic_fetch_add_explicit(&bins[first + uint(category)], 1U, relaxed)) : void();
        };
        metal::atomic_fetch_add_explicit(&bin[0], 1U, relaxed);
        settings.statistic != chart_statistic_count ? measured() : void();
        categories > 0U ? counted() : void();
    };
    cell != ~0U ? added() : void();
}

[[kernel]] void chart_bins_measured(
    const metal::texture2d<float, metal::access::write> output [[texture(0)]], const device chart_bin* const bins [[buffer(0)]], const constant chart_binning& settings [[buffer(1)]]) {
    const uint2 cell = grid_position();
    const chart_lattice lattice = settings.lattice;
    const chart_crowding crowding = settings.crowding;
    const chart_statistic statistic = settings.statistic;
    const bool rising = statistic == chart_statistic_least;
    const auto told = [&](const uint2 at) {
        const chart_bin bin = bins[size_t(at.y) * lattice.columns + at.x];
        return float4(float(bin.count > 0U), float(bin.count), bin.sum, bin.count > 0U ? float_of(rising ? ~bin.least : bin.most) : NAN);
    };
    const float4 tally = graphics::charts::merged(lattice, cell, told, [&](const float4 own, const float4 beside, const float share) {
        const float extreme = rising ? metal::precise::fmin(own.w, beside.w) : metal::precise::fmax(own.w, beside.w);
        const float3 joined(metal::max(own.x, beside.x), 0.5F * (own.yz + beside.yz));
        return float4(metal::mix(own.xyz, joined, share), present(own.w) ? metal::mix(own.w, extreme, share) : extreme);
    });
    const float2 whole = tally.yz * (lattice.area > 0.0F ? 1.0F / lattice.area : 1.0F);
    const auto measured = [&]() -> float {
        switch (statistic) {
        case chart_statistic_count:
            return whole.x;
        case chart_statistic_sum:
            return whole.y;
        case chart_statistic_mean:
            return tally.z / tally.y;
        case chart_statistic_least:
        case chart_statistic_most:
            return tally.w;
        }
    };
    const float shown = crowding.handover[1] > 0.0F ? chart_handover_share(crowding, whole.x) : 1.0F;
    output.write(tally.x > 0.0F ? float4(measured(), tally.x * shown, whole.x, 1.0F) : float4(NAN, 0.0F, 0.0F, 1.0F), cell);
}

[[kernel]] void chart_bins_mixed(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const device chart_bin* const bins [[buffer(0)]],
    const device field_knot* const knots [[buffer(1)]],
    const constant chart_binning& settings [[buffer(2)]]) {
    struct Tint {
        float4 sum;
        float count;
    };

    const uint2 cell = grid_position();
    const uint categories = settings.category.knots;
    const size_t cells = size_t(settings.lattice.columns) * settings.lattice.rows;
    const auto told = [&](const uint2 at) {
        const device uint* const counts = reinterpret_cast<const device uint*>(bins + cells) + (size_t(at.y) * settings.lattice.columns + at.x) * categories;
        return fold(Steps<chart_most_categories>(categories), Tint{float4(0.0F), 0.0F}, [&](const uint category, const Tint held) {
            const float count = float(counts[category]);
            return count > 0.0F ? Tint{held.sum + premultiply(float4(knots[size_t(settings.category.first) + category].value), count), held.count + count} : held;
        });
    };
    const Tint tint = graphics::charts::merged(settings.lattice, cell, told, [](const Tint own, const Tint beside, const float share) {
        return Tint{metal::mix(own.sum, beside.sum, 0.5F * share), metal::mix(own.count, beside.count, 0.5F * share)};
    });
    output.write(tint.sum.a > 0.0F && tint.count > 0.0F ? float4(tint.sum.rgb / tint.sum.a, tint.sum.a / tint.count) : float4(0.0F), cell);
}
