#include <metal_stdlib>

#include "graphics/effects/visualization.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/textures.h"
#include "visualization.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float sqrt_three = 1.7320508075688772F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Scatter_vertex {
    float4 position [[position]];
    float4 fill [[flat]];
    float4 outline [[flat]];
    float2 local;
    float radius [[flat]];
    float corner [[flat]];
    float outline_width [[flat]];
    uint shape [[flat]];
};

struct Treemap_vertex {
    float4 position [[position]];
    float4 color [[flat]];
    float2 local;
    float2 slope;
    float2 half_size [[flat]];
};

struct Series_nearest {
    shader_series_column column;
    float2 offset;

    auto nearer(const float2 other) const -> float2 { return metal::length_squared(other) < metal::length_squared(offset) ? other : offset; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto diamond(const float radius) {
    return [=](const auto x, const auto y) { return Shape_sample{(abs(x) + abs(y) - radius) * M_SQRT1_2_F, M_SQRT2_F * radius}; };
}

static inline auto hexagon(const float inradius) {
    return [=](const auto x, const auto y) {
        const auto across = abs(x);
        return Shape_sample{max(across, across * 0.5F + abs(y) * (0.5F * sqrt_three)) - inradius, 2.0F * inradius};
    };
}

static inline auto grid_cell(const float2 point, const shader_density_grid grid) -> float2 {
    const float2 local = (point - grid.origin) / grid.cell_size;
    return grid.hexagonal != 0U ? hexagon_rounded(float2(local.x * (sqrt_three / 3.0F) - local.y / 3.0F, local.y * (2.0F / 3.0F))) : metal::floor(local);
}

static inline auto grid_index(const float2 cell, const shader_density_grid grid) -> uint {
    const uint2 at = metal::all(cell >= 0.0F && cell < 0x1p32F) ? uint2(cell) : uint2(~0U);
    return metal::all(at < grid.cells) ? at.y * grid.cells.x + at.x : ~0U;
}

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

// --- [DENSITY]

[[kernel]] void density_accumulate(const device uchar* const points [[buffer(0)]],
    device metal::atomic_uint* const bins [[buffer(1)]],
    constant shader_density_grid& grid [[buffer(2)]],
    constant uint& stride [[buffer(3)]],
    const uint index [[thread_position_in_grid]]) {
    const uint bin = grid_index(grid_cell(*reinterpret_cast<const device float2*>(points + size_t(index) * stride), grid), grid);
    bin != ~0U ? void(metal::atomic_fetch_add_explicit(&bins[bin], 1U, metal::memory_order_relaxed)) : void();
}

[[kernel]] void density_resolve(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const device uint* const bins [[buffer(0)]],
    constant shader_density_style& style [[buffer(1)]],
    constant float4* const colors [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const shader_density_grid grid = style.grid;
    const float2 pixel = style.region.extent / float2(texture_extent(output));
    const float2 point = style.region.minimum + shading::sample_position(gid) * pixel;
    const float2 cell = grid_cell(point, grid);
    const uint bin = grid_index(cell, grid);
    const float count = bin != ~0U ? float(bins[bin]) : 0.0F;
    const auto shaded = [&] {
        const float level = style.logarithmic != 0U ? metal::log2(1.0F + count) / metal::log2(1.0F + style.reference) : count / style.reference;
        const bool hexagonal = grid.hexagonal != 0U;
        const auto covered = [&] {
            const float inradius = hexagonal ? 0.5F * sqrt_three : 0.5F;
            const float radius = inradius * metal::mix(1.0F, metal::sqrt(metal::saturate(level)), style.sizing) - 0.5F * style.gap;
            const float2 center = hexagonal ? float2(sqrt_three * (cell.x + 0.5F * cell.y), 1.5F * cell.y) : cell + 0.5F;
            const float2 local = (point - grid.origin) / grid.cell_size - center;
            const float2 step = pixel / grid.cell_size;
            const auto inked = [&](const auto shape, const Shape_bounds bounds) { return shape_coverage(shape, local, bounds, metal::float2x2(float2(step.x, 0.0F), float2(0.0F, step.y))); };
            const auto drawn = [&] {
                return hexagonal ? inked(hexagon(radius), {radius * float2(1.0F, 2.0F / sqrt_three), 0.75F})
                                 : inked(rounded_box(float2(radius), radius * style.roundness), Shape_bounds::box(float2(radius), radius * style.roundness));
            };
            return radius > 0.0F ? drawn() : 0.0F;
        };
        return premultiply(ramp_sample(colors, 0U, style.colors, 0.0F, level), hexagonal || metal::any(float3(style.gap, style.sizing, style.roundness) > 0.0F) ? covered() : 1.0F);
    };
    output.write(count > 0.0F ? shaded() : float4(0.0F), gid);
}

// --- [SCATTER]

[[vertex]] auto scatter_vertex(const device shader_scatter_mark* const marks [[buffer(0)]],
    constant shader_scatter_style& style [[buffer(1)]],
    constant float4* const palette [[buffer(2)]],
    const device uint* const bins [[buffer(3)]],
    const uint corner [[vertex_id]],
    const uint item [[instance_id]]) -> Scatter_vertex {
    constexpr float least = 0.5F;
    const shader_scatter_mark mark = marks[item];
    const uint bin = grid_index(grid_cell(mark.location, style.grid), style.grid);
    const float neighbors = bin != ~0U ? float(metal::subsat(bins[bin], 1U)) : 0.0F;
    const float radius = metal::max(mark.radius, least);
    const float shrunk = mark.radius / radius;
    const float strength = mark.opacity * shrunk * shrunk / (1.0F + style.crowding * neighbors);
    const float2 local = (2.0F * quad_corner(corner) - 1.0F) * (radius + 0.5F * style.outline_width + 1.0F);
    const float2 at = (mark.location - style.region.minimum) / style.region.extent * style.viewport;
    return {
        clip_position(at + local, style.viewport),
        premultiply(palette[mark.category]) * strength,
        premultiply(style.outline) * strength,
        local,
        radius,
        radius * mark.corner,
        style.outline_width,
        mark.shape
    };
}

[[fragment]] auto scatter_marks(const Scatter_vertex input [[stage_in]]) -> float4 {
    const float radius = input.radius;
    const float2 half_size(radius);
    const auto drawn = [&](const auto shape, const Shape_bounds bounds) {
        const float line = input.outline_width > 0.0F ? Shape_contour::of(shape, input.local).outlined(input.outline_width).area() : 0.0F;
        return source_over(input.fill * shape_coverage(shape, input.local, bounds), input.outline * line);
    };
    switch (static_cast<shader_scatter_shape>(input.shape)) {
    case shader_scatter_shape_disk:
        return drawn(rounded_box(half_size, radius), Shape_bounds::disc(half_size));
    case shader_scatter_shape_square:
        return drawn(rounded_box(half_size, input.corner), Shape_bounds::box(half_size, input.corner));
    case shader_scatter_shape_triangle:
        return drawn([=](const auto x, const auto y) { return triangle(half_size, 0.0F, 0.0F)(x, -y); }, {half_size, 0.5F});
    case shader_scatter_shape_diamond:
        return drawn(diamond(radius), {half_size, 0.5F});
    }
}

// --- [TREEMAPS]

[[vertex]] auto treemap_vertex(
    const device shader_treemap_node* const nodes [[buffer(0)]], constant shader_treemap_style& style [[buffer(1)]], const uint corner [[vertex_id]], const uint item [[instance_id]])
    -> Treemap_vertex {
    const shader_treemap_node node = nodes[item];
    const float2 local = (quad_corner(corner) - 0.5F) * node.size;
    const float2 at = node.origin + 0.5F * node.size + local;
    return {clip_position(at, style.viewport), node.color, local, metal::fma(node.curvature, at / style.viewport, node.slope), 0.5F * node.size};
}

[[fragment]] auto treemap_cushion(const Treemap_vertex input [[stage_in]], constant shader_treemap_style& style [[buffer(1)]]) -> float4 {
    const float3 normal = metal::normalize(float3(-input.slope, 1.0F));
    const float light = metal::mix(style.ambient, 1.0F, metal::saturate(metal::dot(normal, style.light)));
    return premultiply(float4(input.color.rgb * light, input.color.a), Shape_contour::of(rounded_box(input.half_size, 0.0F), input.local).area());
}
