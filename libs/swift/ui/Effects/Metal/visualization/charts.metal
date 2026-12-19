#include <metal_stdlib>

#include "graphics/effects/visualization.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/sampling.h"
#include "visualization/visualization.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant float sqrt_three = 1.7320508075688772F;

// --- [MODELS] --------------------------------------------------------------------------

struct Scatter_vertex {
    float4 position [[position]];
    float4 fill [[flat]];
    float4 outline [[flat]];
    float3 size [[flat]];
    float2 local;
    uint shape [[flat]];
};

struct Treemap_vertex {
    float4 position [[position]];
    float2 local;
    float2 gradient;
    float2 half_size [[flat]];
    float4 color [[flat]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto heat_cell(const float2 point, const float4 grid) -> float2 {
    const float2 local = (point - grid.xy) / grid.z;
    return grid.w > 0.0F ? hexagon_rounded(float2(local.x * (sqrt_three / 3.0F) - local.y / 3.0F, local.y * (2.0F / 3.0F))) : metal::floor(local);
}

static inline auto heat_index(const float2 cell, const uint2 extent) -> uint {
    const uint2 at = metal::all((cell >= 0.0F) && (cell < 0x1p32F)) ? uint2(cell) : uint2(~0U);
    return metal::all(at < extent) ? at.y * extent.x + at.x : ~0U;
}

static inline auto heat_position(const float2 point) -> float2 { return point; }

static inline auto heat_position(const device shader_scatter_mark& mark) -> float2 { return mark.location; }

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] auto chart_reduce(const device float* const input [[buffer(0)]],
    device shader_series_column* const columns [[buffer(1)]],
    const constant shader_series_reduction& plan [[buffer(2)]],
    const uint group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint width [[threads_per_simdgroup]]) -> void {
#pragma METAL fp math_mode(safe)
    const ulong2 edges = ulong(group) + ulong2(0UL, 1UL);
    const uint2 selected = plan.samples;
    const uint block = plan.bucket_size;
    const ulong2 bounds = block > 0U ? (selected.x / block + edges) * block : selected.x + edges * (selected.y - selected.x) / plan.columns;
    const uint2 range = uint2(metal::clamp(bounds, ulong2(selected.x), ulong2(selected.y)));
    const uint length = range.y - range.x;
    const device float* const values = input + range.x;

    struct Summary {
        float2 extent;
        float energy;
        uint count;
    };

    const uint samples = length / width + uint(lane < length % width);
    const Summary reduced = fold(0U, samples, 1U, Summary{float2(INFINITY, -INFINITY), 0.0F, 0U}, [&](const uint index, const Summary held) {
        const float sample = values[index * width + lane];
        const float level = plan.peak > 0.0F ? sample / plan.peak : 0.0F;
        const float2 extent(metal::min(held.extent.x, sample), metal::max(held.extent.y, sample));
        return metal::isfinite(sample) ? Summary{extent, held.energy + metal::min(level * level, float(length)), held.count + 1U} : held;
    });
    const float2 extent(metal::simd_min(reduced.extent.x), metal::simd_max(reduced.extent.y));
    const float energy = metal::simd_sum(reduced.energy);
    const uint count = metal::simd_sum(reduced.count);
    each(lane, 1U, width, [&](const uint) { columns[group] = {float2(values[0], values[length - 1U]), extent, metal::saturate(energy / float(metal::max(1U, count))), count, length}; });
}

[[fragment]] auto series_line(const float4 position [[position]],
    const device shader_series_column* const columns [[buffer(0)]],
    const constant shader_series_style& config [[buffer(1)]],
    const constant float4* const ramp [[buffer(2)]],
    const constant uint2& counts [[buffer(3)]]) -> float4 {
#pragma METAL fp math_mode(safe)
    const float4 viewport = config.viewport;
    const float4 style = config.style;
    const float2 at = position.xy;
    const float pitch = viewport.x / float(counts.x);
    const float column = at.x / pitch;
    const auto project = [&](const auto v) { return viewport.y * (1.0F - (v - viewport.z) / viewport.w); };
    const auto fill = [&] {
        const float sample = column - 0.5F;
        const int slot = int(metal::floor(sample));
        const int last = int(counts.x) - 1;
        const uint2 pair = uint2(metal::clamp(slot + int2(0, 1), 0, last));
        const float2 left = columns[pair.x].endpoints;
        const float2 right = columns[pair.y].endpoints;
        const float2 span = metal::select(float2(left.y, right.x), float2(left.x, right.y), bool2(slot < 0, slot >= last));
        const float fraction = metal::fract(sample);
        const float value = metal::select(metal::mix(span.x, span.y, fraction), span.x, fraction == 0.0F);
        const float2 heights = project(float2(value, style.y)) - at.y;
        const float distance = metal::max(metal::min(heights.x, heights.y), -metal::max(heights.x, heights.y));
        const float opacity = metal::select(0.0F, style.z, metal::isfinite(value));
        return premultiply(visualization_ramp(ramp, counts.y, 1.0F - at.y / viewport.y), sdf_aa_fill(distance, 1.0F) * opacity);
    };
    const float4 background = style.z > 0.0F ? fill() : float4(0.0F);
    const uint center = metal::min(uint(column), counts.x - 1U);
    const uint reach = uint(metal::min(float(counts.x), metal::ceil((style.x + 1.0F) / pitch) + 1.0F));
    const uint first = metal::subsat(center, reach);
    const uint end = metal::min(center + reach + 1U, counts.x);
    const float3 nearest = fold(first, end, 1U, float3(columns[first].endpoints, INFINITY), [&](const uint index, const float3 held) {
        const shader_series_column summary = columns[index];
        const float2 next = index + 1U < counts.x ? columns[index + 1U].endpoints : float2(NAN);
        const float4 heights = at.y - project(float4(held.xy, summary.extent));
        const float across = at.x - (float(index) + 0.5F) * pitch;
        const float2 isolated = metal::min(metal::abs(heights.xy), metal::abs(heights.zw));
        const float vertical = summary.finite_count == summary.sample_count ? metal::max3(0.0F, heights.z, -heights.w) : metal::min(isolated.x, isolated.y);
        const float joined =
            present(float2(held.y, next.x)) ? metal::length_squared(segment_offset(float2(across, heights.y), float2(0.0F), float2(pitch, project(next.x) - project(held.y)))) : INFINITY;
        return float3(next, metal::min3(held.z, across * across + vertical * vertical, joined));
    });
    return blend_normal_premul(background, premultiply(config.line, sdf_aa_fill(metal::sqrt(nearest.z) - style.x, 1.0F)));
}

[[fragment]] auto waveform_strip(const float4 position [[position]],
    const device shader_series_column* const columns [[buffer(0)]],
    const constant shader_waveform_style& config [[buffer(1)]],
    const constant uint& count [[buffer(2)]]) -> float4 {
    const float4 viewport = config.viewport;
    const float4 settings = config.settings;
    const float pitch = viewport.x / float(count);
    const float2 at = position.xy;
    const float column = at.x / pitch;
    const uint index = metal::min(uint(column), count - 1U);
    const shader_series_column bar = columns[index];
    const bool envelope = viewport.w > 0.0F;
    const auto shade = [&]() {
        const float3 current(bar.extent, bar.mean_square);
        const float offset = column - (float(index) + 0.5F);
        const auto interpolate = [&] {
            const uint adjacent = offset < 0.0F ? metal::subsat(index, 1U) : metal::min(index + 1U, count - 1U);
            const shader_series_column neighbor = columns[adjacent];
            return neighbor.finite_count > 0U ? metal::mix(current, float3(neighbor.extent, neighbor.mean_square), metal::abs(offset)) : current;
        };
        const float3 level = envelope ? interpolate() : current;
        const float2 span = (0.5F - metal::clamp(level.yx / viewport.z, -1.0F, 1.0F) * 0.5F) * viewport.y;
        const float width = metal::max(metal::min(pitch - settings.y, settings.z), 0.5F);
        const float center = (float(index) + 0.5F) * pitch;
        const float2 half_size = float2(width * 0.5F, metal::max((span.y - span.x) * 0.5F, 0.5F));
        const float2 point = at - float2(center, (span.x + span.y) * 0.5F);
        const float edge = envelope ? metal::abs(point.y) - half_size.y : sdf_rounded_box(point, half_size, metal::min(half_size.x, half_size.y));
        const float peaks = sdf_aa_fill(edge, 1.0F);
        const float rms = metal::fast::sqrt(level.z);
        const float loudness = sdf_aa_fill(metal::abs(at.y - viewport.y * 0.5F) - rms * viewport.y * 0.5F, 1.0F);
        const float4 tint = at.x <= viewport.x * settings.x ? config.played : config.remaining;
        return premultiply(tint, peaks * metal::mix(1.0F - settings.w, 1.0F, loudness));
    };
    return bar.finite_count > 0U ? shade() : float4(0.0F);
}

template <typename Point>
[[kernel]] auto accumulate_density(const device Point* const points [[buffer(0)]],
    device metal::atomic_uint* const bins [[buffer(1)]],
    const constant float4& grid [[buffer(2)]],
    const constant uint2& extent [[buffer(3)]],
    const uint index [[thread_position_in_grid]]) -> void {
    const uint bin = heat_index(heat_cell(heat_position(points[index]), grid), extent);
    static_cast<void>(bin != ~0U ? metal::atomic_fetch_add_explicit(&bins[bin], 1U, metal::memory_order_relaxed) : 0U);
}

INSTANTIATE_KERNEL("density_accumulate", accumulate_density, float2);
INSTANTIATE_KERNEL("density_accumulate_marks", accumulate_density, shader_scatter_mark);

[[kernel]] auto density_resolve(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const device uint* const bins [[buffer(0)]],
    const constant shader_density_style& config [[buffer(1)]],
    const constant uint4& counts [[buffer(2)]],
    const constant float4* const ramp [[buffer(3)]],
    const uint2 gid [[thread_position_in_grid]]) -> void {
    const float4 grid = config.grid;
    const float4 view = config.view;
    const float4 style = config.style;
    const float2 pixel = view.zw / float2(texture_extent(output));
    const float2 data = view.xy + (float2(gid) + 0.5F) * pixel;
    const float2 cell = heat_cell(data, grid);
    const uint bin = heat_index(cell, counts.xy);
    const float intensity = bin != ~0U ? float(bins[bin]) : 0.0F;
    const auto shade = [&] {
        const float level = counts.w == 0U ? intensity / style.x : metal::log2(1.0F + intensity) / metal::log2(1.0F + style.x);
        const bool hexagonal = grid.w > 0.0F;
        const auto coverage = [&] {
            constexpr float inradius = sqrt_three * 0.5F;
            const float scale = metal::mix(1.0F, metal::fast::sqrt(metal::saturate(level)), style.z);
            const float radius = (hexagonal ? inradius : 0.5F) * scale - 0.5F * style.y;
            const float2 center = hexagonal ? float2(sqrt_three * (cell.x + cell.y * 0.5F), cell.y * 1.5F) : cell + 0.5F;
            const float2 p = metal::abs((data - grid.xy) / grid.z - center);
            const float distance = hexagonal ? metal::max(p.x, metal::dot(p, float2(0.5F, inradius))) - radius : sdf_rounded_box(p, float2(radius), radius * style.w);
            return radius > 0.0F ? sdf_aa_fill(distance * grid.z, metal::fast::length(pixel)) : 0.0F;
        };
        return premultiply(visualization_ramp(ramp, counts.z, level), hexagonal || metal::any(style.yzw > 0.0F) ? coverage() : 1.0F);
    };
    output.write(intensity > 0.0F ? shade() : float4(0.0F), gid);
}

[[vertex]] auto scatter_vertex(const device shader_scatter_mark* const points [[buffer(0)]],
    const constant shader_scatter_style& config [[buffer(1)]],
    const constant float4* const palette [[buffer(2)]],
    const device uint* const bins [[buffer(3)]],
    const constant uint2& extent [[buffer(4)]],
    const uint corner [[vertex_id]],
    const uint item [[instance_id]]) -> Scatter_vertex {
    const shader_scatter_mark mark = points[item];
    const float4 style = config.style;
    const float4 view = config.view;
    const uint bin = heat_index(heat_cell(mark.location, config.grid), extent);
    const float neighborhood = bin != ~0U ? float(bins[bin]) : 1.0F;
    const float strength = mark.opacity * metal::min(1.0F, mark.radius * mark.radius * 4.0F) / (1.0F + style.w * metal::max(0.0F, neighborhood - 1.0F));
    const float radius = metal::max(mark.radius, 0.5F);
    const float2 local = (strip_corner(corner) * 2.0F - 1.0F) * (radius + style.z + 1.0F);
    const float2 at = (mark.location - view.xy) / view.zw * style.xy;
    return {
        visualization_clip(at + local, style.xy),
        premultiply(palette[mark.category]) * strength,
        premultiply(config.outline) * strength,
        float3(radius, style.z, radius * mark.corner),
        local,
        mark.shape
    };
}

[[fragment]] auto scatter_marks(const Scatter_vertex input [[stage_in]]) -> float4 {
    const float radius = input.size.x;
    const float2 at = input.local;
    const float2 size = float2(radius);
    const auto distance = [&]() -> float {
        switch (static_cast<shader_scatter_shape>(input.shape)) {
        case shader_scatter_shape_disk:
            return metal::fast::length(at) - radius;
        case shader_scatter_shape_square:
            return sdf_rounded_box(at, size, input.size.z);
        case shader_scatter_shape_triangle:
            return field_triangle(at, size, 0.5F, 0.0F).distance;
        case shader_scatter_shape_diamond:
            return (metal::abs(at.x) + metal::abs(at.y) - radius) * M_SQRT1_2_F;
        }
    };
    const float d = distance();
    const float aa = metal::max(metal::fwidth(d), 1.0F);
    return blend_normal_premul(input.fill * sdf_aa_fill(d, aa), input.outline * sdf_aa_stroke(d, input.size.y, aa));
}

[[vertex]] auto treemap_vertex(
    const device metal::float3x4* const rectangles [[buffer(0)]], const constant float2& extent [[buffer(1)]], const uint corner [[vertex_id]], const uint item [[instance_id]]) -> Treemap_vertex {
    const auto node = rectangles[item];
    const float4 rect = node[0];
    const float4 parabola = node[1];
    const float2 at = rect.xy + strip_corner(corner) * rect.zw;
    const float2 half_size = rect.zw * 0.5F;
    return {visualization_clip(at, extent), at - rect.xy - half_size, metal::fma(parabola.xy, at / extent, parabola.zw), half_size, node[2]};
}

[[fragment]] auto treemap_cushion(const Treemap_vertex input [[stage_in]], const constant float4& lighting [[buffer(0)]]) -> float4 {
    const float3 normal = metal::fast::normalize(float3(-input.gradient, 1.0F));
    const float ink = metal::mix(lighting.w, 1.0F, metal::saturate(metal::dot(normal, lighting.xyz)));
    return premultiply(float4(input.color.rgb * ink, input.color.a), sdf_aa_fill(sdf_rounded_box(input.local, input.half_size, 0.0F), 1.0F));
}
