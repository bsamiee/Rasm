#include <metal_stdlib>

#include "graphics/effects/visualization.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/textures.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Series_nearest {
    shader_series_column column;
    float2 offset;

    auto nearer(const float2 other) const -> float2 { return metal::length_squared(other) < metal::length_squared(offset) ? other : offset; }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [SERIES]

[[kernel]] void chart_reduce(const device float* const input [[buffer(0)]],
    device shader_series_column* const columns [[buffer(1)]],
    constant shader_series_reduction& plan [[buffer(2)]],
    const uint group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint width [[threads_per_simdgroup]]) {
    struct Summary {
        float2 extent;
        float energy;
        uint count;
    };

    const ulong2 edges = ulong(group) + ulong2(0UL, 1UL);
    const uint2 selected = plan.samples;
    const uint block = plan.bucket_size;
    const ulong2 bounds = block > 0U ? (selected.x / block + edges) * block : selected.x + edges * (selected.y - selected.x) / plan.columns;
    const uint2 range = uint2(metal::clamp(bounds, ulong2(selected.x), ulong2(selected.y)));
    const uint length = range.y - range.x;
    const device float* const values = input + range.x;
    constexpr uint capacity = shader_most_series_samples;
    constexpr uint chunks = 1U + (metal::numeric_limits<uint>::max() - 1U) / capacity;
    const Summary empty{float2(-INFINITY), 0.0F, 0U};
    const uint count_chunks = length / capacity + uint(length % capacity != 0U);
    const Summary reduced = fold(Steps<chunks>(count_chunks), empty, [&](const uint chunk, const Summary previous) {
        const uint first = chunk * capacity;
        const Summary part = fold_share<capacity>(metal::min(length - first, capacity), {lane, width}, empty, [&](const uint index, const Summary held) {
            const float sample = values[first + index];
            const float level = plan.peak > 0.0F ? sample / plan.peak : 0.0F;
            const float2 extent = metal::max(held.extent, float2(-sample, sample));
            return metal::isfinite(sample) ? Summary{extent, held.energy + metal::min(level * level, float(length)), held.count + 1U} : held;
        });
        return Summary{metal::max(previous.extent, part.extent), previous.energy + part.energy, previous.count + part.count};
    });
    const float2 extent = metal::simd_max(reduced.extent) * float2(-1.0F, 1.0F);
    const float energy = metal::simd_sum(reduced.energy);
    const uint count = metal::simd_sum(reduced.count);
    const auto endpoints = [&] { return length > 0U ? float2(values[0], values[length - 1U]) : float2(NAN); };
    lane == 0U ? void(columns[group] = {endpoints(), extent, metal::saturate(energy / float(metal::max(1U, count))), count, length}) : void();
}

[[fragment]] auto series_line(
    const float4 position [[position]], const device shader_series_column* const columns [[buffer(0)]], constant shader_series_style& style [[buffer(1)]], constant float4* const colors [[buffer(2)]])
    -> float4 {
    const float2 at = position.xy;
    const float pitch = style.viewport.x / float(style.columns);
    const float column = at.x / pitch;
    const float rise = -style.viewport.y / style.span;
    const auto height = [rise, top = style.viewport.y - rise * style.lowest](const auto value) { return rise * value + top; };
    const auto filled = [&] {
        const float sample = column - 0.5F;
        const int slot = int(metal::floor(sample));
        const int last = int(style.columns) - 1;
        const uint2 pair = uint2(metal::clamp(slot + int2(0, 1), 0, last));
        const float2 left = columns[pair.x].endpoints;
        const float2 right = columns[pair.y].endpoints;
        const float2 ends = metal::select(float2(left.y, right.x), float2(left.x, right.y), bool2(slot < 0, slot >= last));
        const float share = metal::fract(sample);
        const float value = share == 0.0F ? ends.x : metal::mix(ends.x, ends.y, share);
        const float2 edges = height(float2(value, style.baseline)) - at.y;
        const float2 reach(metal::min(edges.x, edges.y), metal::max(edges.x, edges.y));
        const float area = metal::isfinite(value) ? Shape_contour{metal::max(reach.x, -reach.y), float2(0.0F, 1.0F), reach.y - reach.x}.area() : 0.0F;
        return premultiply(ramp_sample(colors, 0U, style.colors, 0.0F, 1.0F - at.y / style.viewport.y), area * style.fill_opacity);
    };
    const uint center = metal::min(uint(column), style.columns - 1U);
    const uint reach = Steps<shader_most_stroke_columns / 2U - 1U>(metal::ceil((0.5F * style.width + 1.0F) / pitch) + 1.0F).count;
    const uint first = metal::subsat(center, reach);
    const Steps<shader_most_stroke_columns> steps(metal::min(center + reach + 1U, style.columns) - first);
    const float2 offset = fold(steps, Series_nearest{columns[first], float2(INFINITY)}, [&](const uint index, const Series_nearest held) {
        const uint slot = first + index;
        const shader_series_column own = held.column;
        const shader_series_column next = columns[metal::min(slot + 1U, style.columns - 1U)];
        const float4 heights = at.y - height(float4(own.endpoints, own.extent));
        const float across = at.x - (float(slot) + 0.5F) * pitch;
        const float2 lone = metal::min(metal::abs(heights.xy), metal::abs(heights.zw));
        const float vertical = own.finite_count == own.sample_count ? metal::max(heights.z, 0.0F) + metal::min(heights.w, 0.0F) : metal::min(lone.x, lone.y);
        const Series_nearest beside{next, held.nearer(float2(across, vertical))};
        const float2 joint(own.endpoints.y, next.endpoints.x);
        const auto joined = [&] { return segment_offset(float2(across, heights.y), float2(0.0F), float2(pitch, rise * (joint.y - joint.x))); };
        return slot + 1U < style.columns && present(joint) ? Series_nearest{next, beside.nearer(joined())} : beside;
    }).offset;
    const float line = present(offset) ? Shape_contour::around(offset, 0.5F * style.width).area() : 0.0F;
    return source_over(style.fill_opacity > 0.0F ? filled() : float4(0.0F), premultiply(style.line, line));
}

[[fragment]] auto waveform_strip(const float4 position [[position]], const device shader_series_column* const columns [[buffer(0)]], constant shader_waveform_style& style [[buffer(1)]]) -> float4 {
    const float2 at = position.xy;
    const float pitch = style.viewport.x / float(style.columns);
    const uint index = metal::min(uint(at.x / pitch), style.columns - 1U);
    const shader_series_column bar = columns[index];
    const bool envelope = style.width <= 0.0F;
    const auto shaded = [&] {
        const auto levels = [](const shader_series_column column) { return float3(column.extent, column.mean_square); };
        const float offset = at.x / pitch - (float(index) + 0.5F);
        const auto interpolated = [&] {
            const shader_series_column neighbor = columns[offset < 0.0F ? metal::subsat(index, 1U) : metal::min(index + 1U, style.columns - 1U)];
            return neighbor.finite_count > 0U ? metal::mix(levels(bar), levels(neighbor), metal::abs(offset)) : levels(bar);
        };
        const float3 level = envelope ? interpolated() : levels(bar);
        const float2 span = 0.5F * style.viewport.y * (1.0F - metal::clamp(level.yx / style.peak, -1.0F, 1.0F));
        const float gap = style.columns > 1U ? style.gap : 0.0F;
        const float2 half_size = 0.5F * float2(metal::min(pitch - gap, style.width), metal::max(span.y - span.x, 1.0F));
        const float2 point(offset * pitch, at.y - 0.5F * (span.x + span.y));
        const auto leveled = [](const float height, const float reach) { return Shape_contour{metal::abs(height) - reach, float2(0.0F, 1.0F), 2.0F * reach}.area(); };
        const float peaks = envelope ? leveled(point.y, half_size.y) : Shape_contour::of(rounded_box(half_size, metal::min(half_size.x, half_size.y)), point).area();
        const float loudness = leveled(at.y - 0.5F * style.viewport.y, 0.5F * style.viewport.y * metal::sqrt(level.z));
        const float4 tint = metal::mix(style.remaining, style.played, shape_coverage(at.x - style.viewport.x * style.playhead, 1.0F));
        return premultiply(tint, peaks * metal::mix(1.0F - style.rms_contrast, 1.0F, loudness));
    };
    return bar.finite_count > 0U ? shaded() : float4(0.0F);
}
