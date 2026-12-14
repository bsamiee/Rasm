#include <metal_stdlib>

#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/sampling.h"
#include "visualization/visualization.h"

#pragma METAL fp math_mode(relaxed)

using namespace metal;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant float sqrt_three = 1.7320508075688772F;

// --- [MODELS] --------------------------------------------------------------------------

struct Series_extent {
    float low;
    float high;
    float energy;
    uint hits;

    auto with(const float4 values, const bool4 active) const -> Series_extent {
        const bool4 finite = active && isfinite(values);
        const float4 lows = select(float4(INFINITY), values, finite);
        const float4 highs = select(float4(-INFINITY), values, finite);
        const float4 kept = select(float4(0.0F), values, finite);
        const uint4 counted = uint4(finite);
        return {min(low, min(min3(lows.x, lows.y, lows.z), lows.w)),
            max(high, max(max3(highs.x, highs.y, highs.z), highs.w)),
            energy + dot(kept, kept),
            hits + counted.x + counted.y + counted.z + counted.w};
    }
};

struct Scatter_vertex {
    float4 position [[position]];
    float2 local;
    float4 fill [[flat]];
    float4 outline [[flat]];
    float2 size [[flat]];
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

static inline auto hex_cell(const float2 local) -> float2 {
    const float2 axial = hex_axial(local);
    const float3 cube = float3(axial, -axial.x - axial.y);
    const float3 rounded = round(cube);
    const float3 error = abs(rounded - cube);
    const bool fix_x = error.x > max(error.y, error.z);
    const bool fix_y = !fix_x && error.y > error.z;
    return select(rounded.xy, -rounded.yx - rounded.z, bool2(fix_x, fix_y));
}

static inline auto hex_center(const float2 axial) -> float2 { return float2(sqrt_three * (axial.x + axial.y * 0.5F), axial.y * 1.5F); }

static inline auto heat_cell(const float2 local, const bool hexagonal) -> float2 { return hexagonal ? hex_cell(local) : floor(local); }

static inline auto heat_index(const float2 cell, const uint2 extent) -> uint {
    const auto index = [&]() {
        const uint2 at = uint2(cell);
        return all(at < extent) ? at.y * extent.x + at.x : ~0U;
    };
    return all(cell >= 0.0F) && all(cell < 0x1p32F) ? index() : ~0U;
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
    const uint hi = size.z + (size.w > 0U ? uint(min(ulong(group + 1U) * ulong(size.w), ulong(count))) : uint(ulong(group + 1U) * ulong(count) / ulong(column_count)));
    const uint first = min(lo, size.z + count - 1U);
    const uint end = max(first + 1U, hi);
    const uint whole = first + ((end - first) & ~3U);
    const auto fold = [&](const auto& self, const uint index, const Series_extent held) -> Series_extent {
        return index < whole ? self(self, index + 4U * width, held.with(float4(values[index], values[index + 1U], values[index + 2U], values[index + 3U]), bool4(true))) : held;
    };
    const uint rest = whole + lane;
    const Series_extent blocks = fold(fold, first + 4U * lane, {INFINITY, -INFINITY, 0.0F, 0U});
    const Series_extent reduced = blocks.with(float4(rest < end ? values[rest] : 0.0F), bool4(rest < end, false, false, false));
    const float minimum = simd_min(reduced.low);
    const float maximum = simd_max(reduced.high);
    const float energy = simd_sum(reduced.energy);
    const uint hits = simd_sum(reduced.hits);
    const uint part = 2U * group + lane;
    const float4 entry = lane == 0U ? float4(minimum, maximum, energy / max(1.0F, float(hits)), float(hits)) : float4(values[first], values[end - 1U], float(end - first), 0.0F);
    lane < 2U ? static_cast<void>(columns[part] = entry) : static_cast<void>(0);
}

[[vertex]] auto chart_fullscreen(const uint index [[vertex_id]]) -> Visualization_vertex {
    const float2 cell = float2(index & 1U, index >> 1U);
    return {visualization_clip(cell, float2(1.0F)), cell, 0U};
}

[[fragment]] auto series_line(const Visualization_vertex input [[stage_in]],
    const device float4* const columns [[buffer(0)]],
    const constant float4* const config [[buffer(1)]],
    const constant float4* const ramp [[buffer(2)]],
    const constant uint2& counts [[buffer(3)]]) -> float4 {
    const float4 viewport = config[0];
    const float4 style = config[1];
    const float4 line = config[2];
    const float2 at = input.position.xy;
    const float pitch = viewport.x / float(counts.x);
    const int center = min(int(at.x / pitch), int(counts.x) - 1);
    const int reach = min(int(counts.x), int(ceil((style.x + 1.0F) / pitch)) + 1);
    const auto project = [&](const auto v) { return viewport.y * (1.0F - (v - viewport.z) / viewport.w); };
    const uint last = uint(min(center + reach + 1, int(counts.x)));
    const auto nearest = [&](const auto& self, const uint column, const float2 endpoints, const float closest) -> float {
        const auto measured = [&]() __attribute__((always_inline)) {
            const float4 summary = columns[2U * column];
            const float4 ends = columns[2U * column + 1U];
            const float2 next = column + 1U < counts.x ? columns[2U * column + 3U].xy : float2(NAN);
            const float4 heights = at.y - project(float4(endpoints, summary.xy));
            const float across = at.x - (float(column) + 0.5F) * pitch;
            const auto isolated = [&]() {
                const float2 points = select(float2(INFINITY), heights.xy * heights.xy, isfinite(endpoints));
                return min(min(points.x, points.y), min(heights.z * heights.z, heights.w * heights.w));
            };
            const auto spanned = [&]() {
                const float outside = max3(0.0F, heights.z, -heights.w);
                return outside * outside;
            };
            const float envelope = summary.w == ends.z ? spanned() : summary.w > 0.0F ? isolated() : INFINITY;
            const float joined =
                isfinite(endpoints.y) && isfinite(next.x) ? length_squared(segment_offset(float2(across, heights.y), float2(0.0F), float2(pitch, project(next.x) - project(endpoints.y)))) : INFINITY;
            return self(self, column + 1U, next, min(closest, min(across * across + envelope, joined)));
        };
        return column < last ? measured() : closest;
    };
    const uint opening = uint(max(center - reach, 0));
    const float distance = fast::sqrt(nearest(nearest, opening, columns[2U * opening + 1U].xy, INFINITY));
    const uint left = uint(clamp(int(floor(at.x / pitch - 0.5F)), 0, int(counts.x) - 1));
    const uint right = min(left + 1U, counts.x - 1U);
    const float low = columns[2U * left + 1U].y;
    const float high = columns[2U * right + 1U].x;
    const float top = project(mix(low, high, saturate(at.x / pitch - float(left) - 0.5F)));
    const float bottom = project(style.y);
    const float filling = isfinite(low) && isfinite(high) ? sdf_aa_fill(max(min(top, bottom) - at.y, at.y - max(top, bottom)), 1.0F) : 0.0F;
    const float4 gradient = visualization_ramp(ramp, counts.y, 1.0F - at.y / viewport.y);
    return blend_normal_premul(premultiply(gradient, filling * style.z), premultiply(line, sdf_aa_fill(distance - style.x, 1.0F)));
}

[[fragment]] auto waveform_strip(
    const Visualization_vertex input [[stage_in]], const device float4* const columns [[buffer(0)]], const constant float4* const config [[buffer(1)]], const constant uint& count [[buffer(2)]])
    -> float4 {
    const float4 viewport = config[0];
    const float4 settings = config[1];
    const float pitch = viewport.x / float(count);
    const float2 at = input.position.xy;
    const uint index = min(uint(at.x / pitch), count - 1U);
    const float4 bar_levels = columns[2U * index];
    const auto interpolate = [&]() {
        const float column = at.x / pitch - 0.5F;
        const uint left = uint(clamp(floor(column), 0.0F, float(count - 1U)));
        const uint right = min(left + 1U, count - 1U);
        const float4 a = columns[2U * left];
        const float4 b = columns[2U * right];
        return a.w > 0.0F && b.w > 0.0F ? mix(a, b, saturate(column - float(left))) : bar_levels;
    };
    const float4 level = viewport.w > 0.0F ? interpolate() : bar_levels;
    const auto shade = [&]() {
        const float2 span = (0.5F - clamp(float2(level.y, level.x) / viewport.z, -1.0F, 1.0F) * 0.5F) * viewport.y;
        const float width = max(min(pitch - settings.y, settings.z), 0.5F);
        const float center = (float(index) + 0.5F) * pitch;
        const float2 half_size = float2(width * 0.5F, max((span.y - span.x) * 0.5F, 0.5F));
        const float2 point = at - float2(center, (span.x + span.y) * 0.5F);
        const float edge = viewport.w > 0.0F ? abs(point.y) - half_size.y : sdf_rounded_box(point, half_size, min(half_size.x, half_size.y));
        const float peaks = sdf_aa_fill(edge, 1.0F);
        const float rms = clamp(fast::sqrt(level.z) / viewport.z, 0.0F, 1.0F);
        const float loudness = sdf_aa_fill(abs(at.y - viewport.y * 0.5F) - rms * viewport.y * 0.5F, 1.0F);
        const float4 tint = at.x <= viewport.x * settings.x ? config[2] : config[3];
        return premultiply(tint, peaks * mix(1.0F - settings.w, 1.0F, loudness));
    };
    return level.w > 0.0F ? shade() : float4(0.0F);
}

[[kernel]] auto density_accumulate(const device float2* const points [[buffer(0)]],
    device atomic_uint* const bins [[buffer(1)]],
    const constant float4& grid [[buffer(2)]],
    const constant uint2& extent [[buffer(3)]],
    const uint index [[thread_position_in_grid]]) -> void {
    const uint bin = heat_index(heat_cell((points[index] - grid.xy) / grid.z, grid.w > 0.0F), extent);
    bin != ~0U ? static_cast<void>(atomic_fetch_add_explicit(&bins[bin], 1U, memory_order_relaxed)) : static_cast<void>(0);
}

[[kernel]] auto density_resolve(const texture2d<float, access::write> output [[texture(0)]],
    const device uint* const bins [[buffer(0)]],
    const constant float4* const config [[buffer(1)]],
    const constant uint4& counts [[buffer(2)]],
    const constant float4* const ramp [[buffer(3)]],
    const uint2 gid [[thread_position_in_grid]]) -> void {
    const float4 grid = config[0];
    const float4 view = config[1];
    const float4 style = config[2];
    const float2 pixel = view.zw / float2(texture_extent(output));
    const float2 data = view.xy + (float2(gid) + 0.5F) * pixel;
    const float2 local = (data - grid.xy) / grid.z;
    const bool hexagonal = grid.w > 0.0F;
    const float2 cell = heat_cell(local, hexagonal);
    const uint bin = heat_index(cell, counts.xy);
    const auto resolve = [&]() {
        const float intensity = float(bins[bin]);
        const auto shade = [&]() {
            const float level = counts.w == 0U ? intensity / style.x : log2(1.0F + intensity) / log2(1.0F + style.x);
            const auto hex_coverage = [&]() {
                const float2 p = abs(local - hex_center(cell));
                const float inradius = sqrt_three * 0.5F;
                const float projection = max(p.x, dot(p, float2(0.5F, inradius)));
                const float radius = inradius * mix(1.0F, fast::sqrt(saturate(level)), style.z);
                return sdf_aa_fill((projection - radius) * grid.z + style.y * 0.5F, max(length(pixel), FLT_MIN));
            };
            return premultiply(visualization_ramp(ramp, counts.z, level), hexagonal ? hex_coverage() : 1.0F);
        };
        return intensity > 0.0F ? shade() : float4(0.0F);
    };
    output.write(bin != ~0U ? resolve() : float4(0.0F), gid);
}

[[vertex]] auto scatter_vertex(const device float4* const points [[buffer(0)]],
    const constant float4* const config [[buffer(1)]],
    const constant float4* const palette [[buffer(2)]],
    const device uint* const bins [[buffer(3)]],
    const constant uint2& extent [[buffer(4)]],
    const uint corner [[vertex_id]],
    const uint item [[instance_id]]) -> Scatter_vertex {
    const float4 data = points[2U * item];
    const float4 appearance = points[2U * item + 1U];
    const float4 style = config[0];
    const float4 view = config[1];
    const float4 grid = config[2];
    const uint bin = heat_index(heat_cell((data.xy - grid.xy) / grid.z, grid.w > 0.0F), extent);
    const float neighborhood = bin != ~0U ? float(bins[bin]) : 1.0F;
    const float strength = appearance.y * min(1.0F, data.z * data.z * 4.0F) / (1.0F + style.w * max(0.0F, neighborhood - 1.0F));
    const float radius = max(data.z, 0.5F);
    const float2 local = (strip_corner(corner) * 2.0F - 1.0F) * (radius + style.z + 1.0F);
    const float2 at = (data.xy - view.xy) / view.zw * style.xy;
    return {visualization_clip(at + local, style.xy),
        local,
        premultiply(palette[as_type<uint>(appearance.x)]) * strength,
        premultiply(config[3]) * strength,
        float2(radius, style.z),
        as_type<uint>(data.w)};
}

[[fragment]] auto scatter_marks(const Scatter_vertex input [[stage_in]]) -> float4 {
    const float radius = input.size.x;
    const float2 at = input.local;
    const float2 size = float2(radius);
    const float d = input.shape == 0U   ? fast::length(at) - radius
                    : input.shape == 1U ? sdf_rounded_box(at, size, radius * 0.12F)
                    : input.shape == 2U ? field_triangle(at, size, 0.5F, 0.0F).distance
                                        : (abs(at.x) + abs(at.y) - radius) * M_SQRT1_2_F;
    const float rim = input.size.y > 0.0F ? sdf_aa_stroke(d, input.size.y, 1.0F) : 0.0F;
    return blend_normal_premul(input.fill * sdf_aa_fill(d, 1.0F), input.outline * rim);
}

[[vertex]] auto treemap_vertex(const device float4* const rectangles [[buffer(0)]], const constant float2& extent [[buffer(1)]], const uint corner [[vertex_id]], const uint item [[instance_id]])
    -> Treemap_vertex {
    const float4 rect = rectangles[3U * item];
    const float4 parabola = rectangles[3U * item + 1U];
    const float2 at = rect.xy + strip_corner(corner) * rect.zw;
    const float2 half_size = rect.zw * 0.5F;
    return {visualization_clip(at, extent), at - rect.xy - half_size, fma(parabola.xy, at / extent, parabola.zw), half_size, rectangles[3U * item + 2U]};
}

[[fragment]] auto treemap_cushion(const Treemap_vertex input [[stage_in]], const constant float4& lighting [[buffer(0)]]) -> float4 {
    const float3 normal = fast::normalize(float3(-input.gradient, 1.0F));
    const float ink = mix(lighting.w, 1.0F, saturate(dot(normal, lighting.xyz)));
    return premultiply(float4(input.color.rgb * ink, input.color.a), sdf_aa_fill(sdf_rounded_box(input.local, input.half_size, 0.0F), 1.0F));
}
