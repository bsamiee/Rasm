#include <metal_stdlib>

#include "cells.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace charts {

static inline auto stretched(const metal::texture2d<float, metal::access::read> picture, const float2 at, const float2 extent) -> float4 {
    constexpr metal_wrap_mode_code edge = metal_wrap_mode_code_clamp;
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
    constexpr float aligned = 0x1p-6F;
    const uint2 pixel = grid_position();
    const float2 at = shading::sample_position(pixel);
    const float2 extent = float2(texture_extent(output));
    const chart_frame frame = settings.frame;
    const chart_edge edge = settings.edge;
    const charts::Lattice lattice(settings.lattice);
    const Value_colors colors = Value_colors::of(settings.scale, settings.ranks, settings.colors, knots);
    const float2 shares = charts::shares_at(frame, at);
    const float2 place = lattice.place(frame, shares);
    const auto located = [&](const float2 step) { return lattice.place(frame, charts::shares_beside(frame, shares, at + step)); };
    const float2 span = metal::abs(located(float2(1.0F, 0.0F)) - place) + metal::abs(located(float2(0.0F, 1.0F)) - place);
    const bool hexagonal = settings.lattice.cell == chart_cell_hexagonal;
    const bool shaped = hexagonal || settings.sizing > 0.0F || metal::any(float4(edge.corners) > 0.0F) || metal::any(float2(edge.gap) > 0.0F);
    const bool open = metal::all(span < 1.0F);
    const auto tallied = [&](const uint2 cell) {
        const charts::Reading reading = charts::Reading::of(picture.read(lattice.texel(cell)), settings);
        const bool held = !metal::isnan(reading.value);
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
        return (open && (hexagonal || (shaped && settings.smoothing <= 0.0F))) || matched ? alone() : spread();
    };
    const float3 center = measured(place);
    const float value = center.x / center.y;
    const auto valued = [&] {
        const float level = value_scale_coordinate(settings.scale, value);
        const float turn = settings.scale.period > 0.0F ? value_scale_coordinate(settings.scale, settings.scale.period) : 0.0F;
        const auto steep = [&](const float2 step) {
            const auto away = [&](const float2 toward) {
                const float3 beside = measured(located(toward));
                const float rise = metal::abs(value_scale_coordinate(settings.scale, beside.x / beside.y) - level);
                return beside.y > 0.0F ? (turn > 0.0F ? metal::min(rise, metal::abs(turn - rise)) : rise) : NAN;
            };
            const float least = metal::precise::fmin(away(step), away(-step));
            return metal::isfinite(least) ? least : 0.0F;
        };
        const float2 slope(steep(float2(1.0F, 0.0F)), steep(float2(0.0F, 1.0F)));
        const float half_step = 0.5F * (slope.x + slope.y);
        const auto change = [&] { return value_scale_at_coordinate(settings.scale, level + half_step) - value_scale_at_coordinate(settings.scale, level - half_step); };
        const float4 answered = colors.at(value, half_step > 0.0F ? change() : 0.0F);
        const auto tinted = [&] {
            const int2 cell = metal::clamp(lattice.cell(place), int2(0), int2(lattice.counts) - 1);
            const float4 tint = tints.read(lattice.texel(uint2(cell)));
            return float4(tint.rgb, tint.a * answered.a);
        };
        const float light = metal::is_null_texture(tones) ? 1.0F : metal::mix(settings.tones.x, settings.tones.y, charts::stretched(tones, at, extent)[uint(settings.tone) & 3U]);
        const float4 color = metal::is_null_texture(tints) ? answered : tinted();
        const float ink = charts::isoline_ink(settings.lines, settings.scale, level, slope);
        const float kept = ink > 0.0F && !metal::is_null_texture(labels) ? 1.0F - metal::saturate(charts::stretched(labels, at, extent).r) : 1.0F;
        return source_over(premultiply(float4(color.rgb * light, color.a)), premultiply(float4(settings.lines.ink), ink * kept));
    };
    const auto missed = [&] {
        const metal::float2x2 step(float2(1.0F, 0.0F), float2(0.0F, -1.0F));
        const float hatched = settings.hatch_ink.w > 0.0F && settings.hatch.spacing > 0.0F ? shading::hatch_coverage(settings.hatch, float2(at.x, -at.y), step, 1.0F, 0U) : 0.0F;
        return source_over(premultiply(float4(settings.missing)), premultiply(float4(settings.hatch_ink), hatched));
    };
    const auto drawn = [&] {
        const float held = center.y / center.z;
        const float shown = settings.sizing > 0.0F && held > 0.0F ? metal::mix(1.0F, metal::sqrt(metal::saturate(colors.share(value))), settings.sizing) : 1.0F;
        const float cell = shaped && open ? lattice.contour(frame, lattice.cell(place), edge, shown, at).area() : 1.0F;
        const float mask = metal::is_null_texture(covered) ? 1.0F : metal::saturate(charts::stretched(covered, at, extent)[uint(settings.coverage) & 3U]);
        const float4 filled = (held > 0.0F ? held * valued() : float4(0.0F)) + (held < 1.0F ? (1.0F - held) * missed() : float4(0.0F));
        return display_encoded(filled * (metal::saturate(center.z) * cell * mask), settings.encoding);
    };
    output.write(center.z > 0.0F ? drawn() : float4(0.0F), pixel);
}

// --- [CELLS]

[[kernel]] void chart_cells_stored(
    const metal::texture2d<float, metal::access::write> picture [[texture(0)]], const constant chart_cells& settings [[buffer(0)]], const uint2 cell [[thread_position_in_grid]]) {
    picture.write(float4(charts::column_value(settings.values, cell.y * settings.columns + cell.x)), cell + uint2(settings.left, settings.top));
}

// --- [RANKS]

[[kernel]] void chart_rank_counts(const metal::texture2d<float, metal::access::read> picture [[texture(0)]],
    device metal::atomic_uint* const counts [[buffer(0)]],
    const constant chart_scaled& settings [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const charts::Reading reading = charts::Reading::of(picture.read(pixel), settings);
    const uint bin = charts::ordered_bits(reading.value) / (~0U / chart_rank_bins + 1U);
    metal::isfinite(reading.value) && reading.coverage > 0.0F ? void(metal::atomic_fetch_add_explicit(&counts[bin], 1U, metal::memory_order_relaxed)) : void();
}

[[kernel]] void chart_rank_values(const metal::texture2d<float, metal::access::write> values [[texture(0)]],
    const device uint* const sums [[buffer(0)]],
    const constant uint& count [[buffer(1)]],
    const uint rank [[thread_position_in_grid]]) {
    constexpr uint width = ~0U / chart_rank_bins + 1U;
    const float wanted = float(sums[chart_rank_bins]) * float(rank) / float(count - 1U);
    const uint least = metal::max(uint(metal::ceil(wanted)), 1U);
    const uint bin = partition_point(0U, chart_rank_bins - 1U, [&](const uint index) { return sums[index + 1U] < least; });
    const float share = metal::saturate((wanted - float(sums[bin])) / float(metal::max(sums[bin + 1U] - sums[bin], 1U)));
    const float2 ends(charts::ordered_number(bin * width), charts::ordered_number(bin * width + (width - 1U)));
    values.write(float4(metal::mix(ends.x, ends.y, share)), uint2(rank, 0U));
}

// --- [BINS]

[[kernel]] void chart_bins_add(device metal::atomic_uint* const bins [[buffer(0)]], const constant chart_binning& settings [[buffer(1)]]) {
    constexpr auto relaxed = metal::memory_order_relaxed;
    constexpr size_t words = sizeof(chart_bin) / sizeof(uint);
    const uint row = grid_index().x;
    const float number = charts::column_value(settings.value, row);
    const uint cell = metal::isnan(number) ? ~0U : chart_lattice_index(settings.lattice, charts::column_value(settings.across, row), charts::column_value(settings.up, row));
    const auto added = [&] {
        device metal::atomic_uint* const bin = bins + size_t(cell) * words;
        const uint bits = charts::ordered_bits(number);
        metal::atomic_fetch_add_explicit(&bin[0], 1U, relaxed);
        metal::atomic_fetch_add_explicit(reinterpret_cast<device metal::atomic_float*>(&bin[1]), number, relaxed);
        metal::atomic_fetch_max_explicit(&bin[2], ~bits, relaxed);
        metal::atomic_fetch_max_explicit(&bin[3], bits, relaxed);
    };
    const auto counted = [&] {
        const float category = charts::column_value(settings.category, row);
        const size_t first = size_t(settings.lattice.columns) * settings.lattice.rows * words + size_t(cell) * settings.categories;
        const bool named = category >= 0.0F && category < float(settings.categories);
        named ? void(metal::atomic_fetch_add_explicit(&bins[first + uint(category)], 1U, relaxed)) : void();
    };
    cell != ~0U ? added() : void();
    cell != ~0U && settings.categories > 0U ? counted() : void();
}

[[kernel]] void chart_bins_measured(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const device chart_bin* const bins [[buffer(0)]],
    const constant chart_binning& settings [[buffer(1)]],
    const constant chart_crowding& crowding [[buffer(2)]],
    const uint2 cell [[thread_position_in_grid]]) {
    const chart_bin bin = bins[size_t(cell.y) * settings.lattice.columns + cell.x];
    const float shown = crowding.handover[1] > 0.0F ? chart_handover_share(crowding, float(bin.count)) : 1.0F;
    output.write(float4(charts::bin_statistic(bin, settings.statistic), bin.count > 0U ? shown : 0.0F, float(bin.count), 1.0F), cell);
}

[[kernel]] void chart_bins_mixed(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const device chart_bin* const bins [[buffer(0)]],
    const constant chart_binning& settings [[buffer(1)]],
    const constant field_response& colors [[buffer(2)]],
    const device field_knot* const knots [[buffer(3)]],
    const uint2 cell [[thread_position_in_grid]]) {
    const size_t cells = size_t(settings.lattice.columns) * settings.lattice.rows;
    const device uint* const counts = reinterpret_cast<const device uint*>(bins + cells) + (size_t(cell.y) * settings.lattice.columns + cell.x) * settings.categories;
    const field_response answer{{knots, colors.knots.count, 0U}, colors.blend, colors.measure};
    const float4 sum = fold(Steps<chart_most_categories>(settings.categories), float4(0.0F), [&](const uint category, const float4 held) {
        return counts[category] > 0U ? held + float(counts[category]) * float4(answer(float(category)).rgb, 1.0F) : held;
    });
    output.write(sum.w > 0.0F ? float4(sum.rgb / sum.w, 1.0F) : float4(0.0F), cell);
}
