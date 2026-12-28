#include <metal_stdlib>

#include "bins.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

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
