#include <metal_stdlib>

#include "graphics/effects/visualization.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/sampling.h"
#include "visualization/visualization.h"

#pragma METAL fp math_mode(relaxed)

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant float sqrt_three = 1.7320508075688772F;

// --- [MODELS] --------------------------------------------------------------------------

struct Series_extent {
    float low;
    float high;
    float energy;
    uint hits;

    auto with(const float4 values, const bool4 active) const -> Series_extent {
        const bool4 finite = active && metal::isfinite(values);
        const float4 lows = metal::select(float4(INFINITY), values, finite);
        const float4 highs = metal::select(float4(-INFINITY), values, finite);
        const float4 kept = metal::select(float4(0.0F), values, finite);
        const uint4 counted = uint4(finite);
        return {
            metal::min(low, metal::min(metal::min3(lows.x, lows.y, lows.z), lows.w)),
            metal::max(high, metal::max(metal::max3(highs.x, highs.y, highs.z), highs.w)),
            energy + metal::dot(kept, kept),
            hits + counted.x + counted.y + counted.z + counted.w
        };
    }
};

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

static inline auto hex_axial(const float2 local) -> float2 { return float2(local.x * (sqrt_three / 3.0F) - local.y / 3.0F, local.y * (2.0F / 3.0F)); }

static inline auto hex_center(const float2 axial) -> float2 { return float2(sqrt_three * (axial.x + axial.y * 0.5F), axial.y * 1.5F); }

static inline auto heat_cell(const float2 local, const bool hexagonal) -> float2 { return hexagonal ? hexagon_rounded(hex_axial(local)) : metal::floor(local); }

static inline auto heat_index(const float2 cell, const uint2 extent) -> uint {
    const auto index = [&]() {
        const uint2 at = uint2(cell);
        return metal::all(at < extent) ? at.y * extent.x + at.x : ~0U;
    };
    return metal::all(cell >= 0.0F) && metal::all(cell < 0x1p32F) ? index() : ~0U;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] auto chart_reduce(const device float* const values [[buffer(0)]],
    device float4* const columns [[buffer(1)]],
    const constant uint4& size [[buffer(2)]],
    const uint group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint width [[threads_per_simdgroup]]) -> void {
    const uint count = size.x;
    const uint column_count = size.y;
    const uint lo = size.z + (size.w > 0U ? group * size.w : uint(ulong(group) * ulong(count) / ulong(column_count)));
    const uint hi = size.z + (size.w > 0U ? uint(metal::min(ulong(group + 1U) * ulong(size.w), ulong(count))) : uint(ulong(group + 1U) * ulong(count) / ulong(column_count)));
    const uint first = metal::min(lo, size.z + count - 1U);
    const uint end = metal::max(first + 1U, hi);
    const uint whole = first + ((end - first) & ~3U);
    const uint rest = whole + lane;
    const auto finish = [&](const Series_extent held) {
        const auto reduced = held.with(float4(rest < end ? values[rest] : 0.0F), bool4(rest < end, false, false, false));
        return float4(reduced.low, reduced.high, reduced.energy, as_type<float>(reduced.hits));
    };
    const auto fold = [&](const auto& self, const uint index, const Series_extent held) -> float4 {
        return index < whole ? self(self, index + 4U * width, held.with(float4(values[index], values[index + 1U], values[index + 2U], values[index + 3U]), bool4(true))) : finish(held);
    };
    const float4 reduced = fold(fold, first + 4U * lane, {INFINITY, -INFINITY, 0.0F, 0U});
    const float minimum = metal::simd_min(reduced.x);
    const float maximum = metal::simd_max(reduced.y);
    const float energy = metal::simd_sum(reduced.z);
    const uint hits = metal::simd_sum(as_type<uint>(reduced.w));
    const uint part = 2U * group + lane;
    const float4 entry = lane == 0U ? float4(minimum, maximum, energy / metal::max(1.0F, float(hits)), float(hits)) : float4(values[first], values[end - 1U], float(end - first), 0.0F);
    static_cast<void>(lane < 2U ? (columns[part] = entry) : entry);
}

[[vertex]] auto chart_fullscreen(const uint index [[vertex_id]]) -> Visualization_vertex {
    const float2 cell = float2(index & 1U, index >> 1U);
    return {visualization_clip(cell, float2(1.0F)), cell, 0U};
}

[[fragment]] auto series_line(const Visualization_vertex input [[stage_in]],
    const device float4* const columns [[buffer(0)]],
    const constant shader_series_style& config [[buffer(1)]],
    const constant float4* const ramp [[buffer(2)]],
    const constant uint2& counts [[buffer(3)]]) -> float4 {
    const float4 viewport = config.viewport;
    const float4 style = config.style;
    const float4 line = config.line;
    const float2 at = input.position.xy;
    const float pitch = viewport.x / float(counts.x);
    const int center = metal::min(int(at.x / pitch), int(counts.x) - 1);
    const int reach = metal::min(int(counts.x), int(metal::ceil((style.x + 1.0F) / pitch)) + 1);
    const auto project = [&](const auto v) { return viewport.y * (1.0F - (v - viewport.z) / viewport.w); };
    const uint last = uint(metal::min(center + reach + 1, int(counts.x)));
    const auto nearest = [&](const auto& self, const uint column, const float2 endpoints, const float closest) -> float {
        const auto measured = [&]() __attribute__((always_inline)) {
            const float4 summary = columns[2U * column];
            const float4 ends = columns[2U * column + 1U];
            const float2 next = column + 1U < counts.x ? columns[2U * column + 3U].xy : float2(NAN);
            const float4 heights = at.y - project(float4(endpoints, summary.xy));
            const float across = at.x - (float(column) + 0.5F) * pitch;
            const auto isolated = [&]() {
                const float2 points = metal::select(float2(INFINITY), heights.xy * heights.xy, metal::isfinite(endpoints));
                return metal::min(metal::min(points.x, points.y), metal::min(heights.z * heights.z, heights.w * heights.w));
            };
            const auto spanned = [&]() {
                const float outside = metal::max3(0.0F, heights.z, -heights.w);
                return outside * outside;
            };
            const float envelope = summary.w == ends.z ? spanned() : summary.w > 0.0F ? isolated() : INFINITY;
            const float joined = metal::isfinite(endpoints.y) && metal::isfinite(next.x)
                                     ? metal::length_squared(segment_offset(float2(across, heights.y), float2(0.0F), float2(pitch, project(next.x) - project(endpoints.y))))
                                     : INFINITY;
            return self(self, column + 1U, next, metal::min(closest, metal::min(across * across + envelope, joined)));
        };
        return column < last ? measured() : closest;
    };
    const uint opening = uint(metal::max(center - reach, 0));
    const float distance = metal::fast::sqrt(nearest(nearest, opening, columns[2U * opening + 1U].xy, INFINITY));
    const uint left = uint(metal::clamp(int(metal::floor(at.x / pitch - 0.5F)), 0, int(counts.x) - 1));
    const uint right = metal::min(left + 1U, counts.x - 1U);
    const float low = columns[2U * left + 1U].y;
    const float high = columns[2U * right + 1U].x;
    const float top = project(metal::mix(low, high, metal::saturate(at.x / pitch - float(left) - 0.5F)));
    const float bottom = project(style.y);
    const float filling = metal::isfinite(low) && metal::isfinite(high) ? sdf_aa_fill(metal::max(metal::min(top, bottom) - at.y, at.y - metal::max(top, bottom)), 1.0F) : 0.0F;
    const float4 gradient = visualization_ramp(ramp, counts.y, 1.0F - at.y / viewport.y);
    return blend_normal_premul(premultiply(gradient, filling * style.z), premultiply(line, sdf_aa_fill(distance - style.x, 1.0F)));
}

[[fragment]] auto waveform_strip(const Visualization_vertex input [[stage_in]],
    const device float4* const columns [[buffer(0)]],
    const constant shader_waveform_style& config [[buffer(1)]],
    const constant uint& count [[buffer(2)]]) -> float4 {
    const float4 viewport = config.viewport;
    const float4 settings = config.settings;
    const float pitch = viewport.x / float(count);
    const float2 at = input.position.xy;
    const uint index = metal::min(uint(at.x / pitch), count - 1U);
    const float4 bar_levels = columns[2U * index];
    const auto interpolate = [&]() {
        const float column = at.x / pitch - 0.5F;
        const uint left = uint(metal::clamp(metal::floor(column), 0.0F, float(count - 1U)));
        const uint right = metal::min(left + 1U, count - 1U);
        const float4 a = columns[2U * left];
        const float4 b = columns[2U * right];
        return a.w > 0.0F && b.w > 0.0F ? metal::mix(a, b, metal::saturate(column - float(left))) : bar_levels;
    };
    const float4 level = viewport.w > 0.0F ? interpolate() : bar_levels;
    const auto shade = [&]() {
        const float2 span = (0.5F - metal::clamp(float2(level.y, level.x) / viewport.z, -1.0F, 1.0F) * 0.5F) * viewport.y;
        const float width = metal::max(metal::min(pitch - settings.y, settings.z), 0.5F);
        const float center = (float(index) + 0.5F) * pitch;
        const float2 half_size = float2(width * 0.5F, metal::max((span.y - span.x) * 0.5F, 0.5F));
        const float2 point = at - float2(center, (span.x + span.y) * 0.5F);
        const float edge = viewport.w > 0.0F ? metal::abs(point.y) - half_size.y : sdf_rounded_box(point, half_size, metal::min(half_size.x, half_size.y));
        const float peaks = sdf_aa_fill(edge, 1.0F);
        const float rms = metal::clamp(metal::fast::sqrt(level.z) / viewport.z, 0.0F, 1.0F);
        const float loudness = sdf_aa_fill(metal::abs(at.y - viewport.y * 0.5F) - rms * viewport.y * 0.5F, 1.0F);
        const float4 tint = at.x <= viewport.x * settings.x ? config.played : config.remaining;
        return premultiply(tint, peaks * metal::mix(1.0F - settings.w, 1.0F, loudness));
    };
    return level.w > 0.0F ? shade() : float4(0.0F);
}

[[kernel]] auto density_accumulate(const device float2* const points [[buffer(0)]],
    device metal::atomic_uint* const bins [[buffer(1)]],
    const constant float4& grid [[buffer(2)]],
    const constant uint2& extent [[buffer(3)]],
    const uint index [[thread_position_in_grid]]) -> void {
    const uint bin = heat_index(heat_cell((points[index] - grid.xy) / grid.z, grid.w > 0.0F), extent);
    static_cast<void>(bin != ~0U ? metal::atomic_fetch_add_explicit(&bins[bin], 1U, metal::memory_order_relaxed) : 0U);
}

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
    const float2 local = (data - grid.xy) / grid.z;
    const bool hexagonal = grid.w > 0.0F;
    const float2 cell = heat_cell(local, hexagonal);
    const uint bin = heat_index(cell, counts.xy);
    const auto resolve = [&]() {
        const float intensity = float(bins[bin]);
        const auto shade = [&]() {
            const float level = counts.w == 0U ? intensity / style.x : metal::log2(1.0F + intensity) / metal::log2(1.0F + style.x);
            const auto hex_coverage = [&]() {
                const float2 p = metal::abs(local - hex_center(cell));
                const float inradius = sqrt_three * 0.5F;
                const float projection = metal::max(p.x, metal::dot(p, float2(0.5F, inradius)));
                const float radius = inradius * metal::mix(1.0F, metal::fast::sqrt(metal::saturate(level)), style.z);
                return sdf_aa_fill((projection - radius + style.y * 0.5F) * grid.z, metal::max(metal::fast::length(pixel), FLT_MIN));
            };
            const auto rect_coverage = [&]() {
                const float2 p = metal::abs(local - (cell + 0.5F));
                const float half_side = 0.5F * metal::mix(1.0F, metal::fast::sqrt(metal::saturate(level)), style.z);
                const float2 size = metal::max(float2(half_side - style.y * 0.5F), float2(0.0F));
                const float radius = style.y > 0.0F || style.z > 0.0F ? metal::min(size.x, size.y) * 0.14F : 0.0F;
                return style.y > 0.0F || style.z > 0.0F ? sdf_aa_fill(sdf_rounded_box(p, size, radius) * grid.z, metal::max(metal::fast::length(pixel), FLT_MIN)) : 1.0F;
            };
            return premultiply(visualization_ramp(ramp, counts.z, level), hexagonal ? hex_coverage() : rect_coverage());
        };
        return intensity > 0.0F ? shade() : float4(0.0F);
    };
    output.write(bin != ~0U ? resolve() : float4(0.0F), gid);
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
    const float4 grid = config.grid;
    const uint bin = heat_index(heat_cell((mark.location - grid.xy) / grid.z, grid.w > 0.0F), extent);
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
    const float rim = input.size.y > 0.0F ? sdf_aa_stroke(d, input.size.y, 1.0F) : 0.0F;
    return blend_normal_premul(input.fill * sdf_aa_fill(d, 1.0F), input.outline * rim);
}

[[vertex]] auto treemap_vertex(const device float4* const rectangles [[buffer(0)]], const constant float2& extent [[buffer(1)]], const uint corner [[vertex_id]], const uint item [[instance_id]])
    -> Treemap_vertex {
    const float4 rect = rectangles[3U * item];
    const float4 parabola = rectangles[3U * item + 1U];
    const float2 at = rect.xy + strip_corner(corner) * rect.zw;
    const float2 half_size = rect.zw * 0.5F;
    return {visualization_clip(at, extent), at - rect.xy - half_size, metal::fma(parabola.xy, at / extent, parabola.zw), half_size, rectangles[3U * item + 2U]};
}

[[fragment]] auto treemap_cushion(const Treemap_vertex input [[stage_in]], const constant float4& lighting [[buffer(0)]]) -> float4 {
    const float3 normal = metal::fast::normalize(float3(-input.gradient, 1.0F));
    const float ink = metal::mix(lighting.w, 1.0F, metal::saturate(metal::dot(normal, lighting.xyz)));
    return premultiply(float4(input.color.rgb * ink, input.color.a), sdf_aa_fill(sdf_rounded_box(input.local, input.half_size, 0.0F), 1.0F));
}
