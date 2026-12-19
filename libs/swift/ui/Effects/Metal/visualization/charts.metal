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

static inline auto heat_position(const float2 point) -> float2 { return point; }

static inline auto heat_position(const shader_scatter_mark mark) -> float2 { return mark.location; }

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
    const uint count = selected.y - selected.x;
    const uint block = plan.bucket_size;
    const ulong2 bounds = block > 0U ? (selected.x / block + edges) * block : selected.x + edges * count / plan.columns;
    const uint first = uint(metal::max(ulong(selected.x), bounds.x));
    const uint length = uint(metal::min(ulong(selected.y), bounds.y)) - first;
    const device float* const values = input + first;
    constexpr uint packet = sizeof(float4) / sizeof(float);
    const float ceiling = metal::precise::sqrt(float(length));
    const auto accumulate = [&](const float4 held, const uint4 indices) {
        const uint4 bounded = metal::min(indices, length - 1U);
        const float4 samples(values[bounded.x], values[bounded.y], values[bounded.z], values[bounded.w]);
        const bool4 finite = (indices < length) && metal::isfinite(samples);
        const float4 lows = metal::select(float4(INFINITY), samples, finite);
        const float4 highs = metal::select(float4(-INFINITY), samples, finite);
        const float4 kept = plan.peak > 0.0F ? metal::min(metal::abs(metal::select(float4(0.0F), samples, finite) / plan.peak), ceiling) : float4(0.0F);
        const uint4 hits = metal::select(uint4(0U), uint4(1U), finite);
        return float4(metal::min(held.x, metal::min(metal::min3(lows.x, lows.y, lows.z), lows.w)),
            metal::max(held.y, metal::max(metal::max3(highs.x, highs.y, highs.z), highs.w)),
            held.z + metal::dot(kept, kept),
            as_type<float>(as_type<uint>(held.w) + hits.x + hits.y + hits.z + hits.w));
    };
    const auto fold = [&](const auto& self, const uint index, const float4 held) -> float4 {
        const uint4 slots = index + uint4(0U, 1U, 2U, 3U);
        return index < length ? self(self, index + metal::min(packet * width, length - index), accumulate(held, slots)) : held;
    };
    const auto reduced = fold(fold, packet * lane, float4(INFINITY, -INFINITY, 0.0F, 0.0F));
    const float2 extent = float2(metal::simd_min(reduced.x), metal::simd_max(reduced.y));
    const float energy = metal::simd_sum(reduced.z);
    const uint hits = metal::simd_sum(as_type<uint>(reduced.w));
    const auto publish = [&]() {
        columns[group] = {float2(values[0], values[length - 1U]), extent, metal::saturate(energy / metal::max(1.0F, float(hits))), hits, length};
        return true;
    };
    static_cast<void>(metal::simd_is_first() && publish());
}

[[vertex]] auto chart_fullscreen(const uint index [[vertex_id]]) -> Visualization_vertex {
    const float2 cell = float2(index & 1U, index >> 1U);
    return {visualization_clip(cell, float2(1.0F)), cell, 0U};
}

[[fragment]] auto series_line(const Visualization_vertex input [[stage_in]],
    const device shader_series_column* const columns [[buffer(0)]],
    const constant shader_series_style& config [[buffer(1)]],
    const constant float4* const ramp [[buffer(2)]],
    const constant uint2& counts [[buffer(3)]]) -> float4 {
#pragma METAL fp math_mode(safe)
    const float4 viewport = config.viewport;
    const float4 style = config.style;
    const float4 line = config.line;
    const float2 at = input.position.xy;
    const float pitch = viewport.x / float(counts.x);
    const int center = metal::min(int(at.x / pitch), int(counts.x) - 1);
    const int reach = int(metal::min(float(counts.x), metal::ceil((style.x + 1.0F) / pitch) + 1.0F));
    const auto project = [&](const auto v) { return viewport.y * (1.0F - (v - viewport.z) / viewport.w); };
    const uint last = uint(metal::min(center + reach + 1, int(counts.x)));
    const auto nearest = [&](const auto& self, const uint column, const float2 endpoints, const float closest) -> float {
        const auto measured = [&]() __attribute__((always_inline)) {
            const shader_series_column summary = columns[column];
            const float2 next = column + 1U < counts.x ? columns[column + 1U].endpoints : float2(NAN);
            const float4 heights = at.y - project(float4(endpoints, summary.extent));
            const float across = at.x - (float(column) + 0.5F) * pitch;
            const auto isolated = [&]() {
                const float2 points = metal::select(float2(INFINITY), heights.xy * heights.xy, metal::isfinite(endpoints));
                return metal::min(metal::min(points.x, points.y), metal::min(heights.z * heights.z, heights.w * heights.w));
            };
            const auto spanned = [&]() {
                const float outside = metal::max3(0.0F, heights.z, -heights.w);
                return outside * outside;
            };
            const float envelope = summary.finite_count == summary.sample_count ? spanned() : summary.finite_count > 0U ? isolated() : INFINITY;
            const float joined = metal::isfinite(endpoints.y) && metal::isfinite(next.x)
                                     ? metal::length_squared(segment_offset(float2(across, heights.y), float2(0.0F), float2(pitch, project(next.x) - project(endpoints.y))))
                                     : INFINITY;
            return self(self, column + 1U, next, metal::min(closest, metal::min(across * across + envelope, joined)));
        };
        return column < last ? measured() : closest;
    };
    const uint opening = uint(metal::max(center - reach, 0));
    const float distance = metal::fast::sqrt(nearest(nearest, opening, columns[opening].endpoints, INFINITY));
    const uint left = uint(metal::clamp(int(metal::floor(at.x / pitch - 0.5F)), 0, int(counts.x) - 1));
    const uint right = metal::min(left + 1U, counts.x - 1U);
    const float low = columns[left].endpoints.y;
    const float high = columns[right].endpoints.x;
    const float top = project(metal::mix(low, high, metal::saturate(at.x / pitch - float(left) - 0.5F)));
    const float bottom = project(style.y);
    const float filling = metal::isfinite(low) && metal::isfinite(high) ? sdf_aa_fill(metal::max(metal::min(top, bottom) - at.y, at.y - metal::max(top, bottom)), 1.0F) : 0.0F;
    const float4 gradient = visualization_ramp(ramp, counts.y, 1.0F - at.y / viewport.y);
    return blend_normal_premul(premultiply(gradient, filling * style.z), premultiply(line, sdf_aa_fill(distance - style.x, 1.0F)));
}

[[fragment]] auto waveform_strip(const Visualization_vertex input [[stage_in]],
    const device shader_series_column* const columns [[buffer(0)]],
    const constant shader_waveform_style& config [[buffer(1)]],
    const constant uint& count [[buffer(2)]]) -> float4 {
    const float4 viewport = config.viewport;
    const float4 settings = config.settings;
    const float pitch = viewport.x / float(count);
    const float2 at = input.position.xy;
    const uint index = metal::min(uint(at.x / pitch), count - 1U);
    const shader_series_column bar = columns[index];
    const float3 bar_levels = float3(bar.extent, bar.mean_square);
    const auto interpolate = [&]() {
        const float column = at.x / pitch - 0.5F;
        const uint left = uint(metal::clamp(metal::floor(column), 0.0F, float(count - 1U)));
        const uint right = metal::min(left + 1U, count - 1U);
        const shader_series_column a = columns[left];
        const shader_series_column b = columns[right];
        return a.finite_count > 0U && b.finite_count > 0U ? metal::mix(float3(a.extent, a.mean_square), float3(b.extent, b.mean_square), metal::saturate(column - float(left))) : bar_levels;
    };
    const float3 level = viewport.w > 0.0F ? interpolate() : bar_levels;
    const auto shade = [&]() {
        const float2 span = (0.5F - metal::clamp(float2(level.y, level.x) / viewport.z, -1.0F, 1.0F) * 0.5F) * viewport.y;
        const float width = metal::max(metal::min(pitch - settings.y, settings.z), 0.5F);
        const float center = (float(index) + 0.5F) * pitch;
        const float2 half_size = float2(width * 0.5F, metal::max((span.y - span.x) * 0.5F, 0.5F));
        const float2 point = at - float2(center, (span.x + span.y) * 0.5F);
        const float edge = viewport.w > 0.0F ? metal::abs(point.y) - half_size.y : sdf_rounded_box(point, half_size, metal::min(half_size.x, half_size.y));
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
    const uint bin = heat_index(heat_cell((heat_position(points[index]) - grid.xy) / grid.z, grid.w > 0.0F), extent);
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
                const float radius = metal::min(size.x, size.y) * style.w;
                return style.y > 0.0F || style.z > 0.0F || style.w > 0.0F ? sdf_aa_fill(sdf_rounded_box(p, size, radius) * grid.z, metal::max(metal::fast::length(pixel), FLT_MIN)) : 1.0F;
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
