#include <metal_stdlib>

#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "visualization.h"

using namespace metal;

// --- [MODELS] --------------------------------------------------------------------------

struct Chart_vertex {
    float4 position [[position]];
    float2 local;
    uint item [[flat]];
};

struct Series_sample {
    float low;
    float high;
    float energy;
    uint valid;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constant float sqrt_three = 1.7320508075688772F;

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto chart_position(const float2 pixel, const float2 extent) -> float4 { return float4(pixel / extent * float2(2.0F, -2.0F) + float2(-1.0F, 1.0F), 0.0F, 1.0F); }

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
    const auto fold = [&](const auto& self, const uint index, const Series_sample kept) -> Series_sample {
        if (index < end) {
            const float value = values[index];
            const bool finite = isfinite(value);
            const Series_sample next{
                finite ? min(kept.low, value) : kept.low,
                finite ? max(kept.high, value) : kept.high,
                kept.energy + (finite ? value * value : 0.0F),
                kept.valid + uint(finite),
            };
            [[clang::musttail]] return self(self, index + width, next);
        }
        return kept;
    };
    const auto [lo_value, hi_value, squares, valid] = fold(fold, first + lane, Series_sample{INFINITY, -INFINITY, 0.0F, 0U});
    const float minimum = simd_min(lo_value);
    const float maximum = simd_max(hi_value);
    const float energy = simd_sum(squares);
    const uint hits = simd_sum(valid);
    if (lane == 0U) {
        columns[2U * group] = float4(minimum, maximum, energy / max(1.0F, float(hits)), float(hits));
        columns[2U * group + 1U] = float4(values[first], values[end - 1U], float(end - first), 0.0F);
    }
}

[[vertex]] auto chart_fullscreen(const uint index [[vertex_id]]) -> Chart_vertex {
    const float2 cell = float2(index & 1U, index >> 1U);
    return {float4(cell * float2(2.0F, -2.0F) + float2(-1.0F, 1.0F), 0.0F, 1.0F), cell, 0U};
}

[[fragment]] auto series_line(const Chart_vertex input [[stage_in]],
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
    const auto project = [&](const float v) { return viewport.y * (1.0F - (v - viewport.z) / viewport.w); };
    const auto coverage = [&](const auto& self, const int column, const float closest) -> float {
        const auto segments = [&]() {
            const uint c = uint(column);
            const float x = (float(c) + 0.5F) * pitch;
            const float4 summary = columns[2U * c];
            const float4 endpoints = columns[2U * c + 1U];
            const float head = c + 1U < counts.x ? columns[2U * c + 3U].x : NAN;
            const auto distance = [&](const float2 start, const float2 end) { return length(segment_offset(at, start, end)); };
            const float from = isfinite(endpoints.x) ? distance(float2(x, project(endpoints.x)), float2(x, project(endpoints.x))) : INFINITY;
            const float to = isfinite(endpoints.y) ? distance(float2(x, project(endpoints.y)), float2(x, project(endpoints.y))) : INFINITY;
            const auto isolated = [&]() {
                const float2 lo = float2(x, project(summary.x));
                const float2 hi = float2(x, project(summary.y));
                return min(min(from, to), min(distance(lo, lo), distance(hi, hi)));
            };
            const float envelope = summary.w == endpoints.z ? distance(float2(x, project(summary.x)), float2(x, project(summary.y))) : summary.w > 0.0F ? isolated() : INFINITY;
            const float joined = isfinite(endpoints.y) && isfinite(head) ? distance(float2(x, project(endpoints.y)), float2(x + pitch, project(head))) : INFINITY;
            return min(closest, min(envelope, joined));
        };
        return column < min(center + reach + 1, int(counts.x)) ? self(self, column + 1, segments()) : closest;
    };
    const float distance = coverage(coverage, max(center - reach, 0), INFINITY);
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
    const Chart_vertex input [[stage_in]], const device float4* const columns [[buffer(0)]], const constant float4* const config [[buffer(1)]], const constant uint& count [[buffer(2)]]) -> float4 {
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

[[kernel]] auto density_clear(device uint* const bins [[buffer(0)]], const uint index [[thread_position_in_grid]]) -> void { bins[index] = 0U; }

[[kernel]] auto density_accumulate(const device float2* const points [[buffer(0)]],
    device atomic_uint* const bins [[buffer(1)]],
    const constant float4& grid [[buffer(2)]],
    const constant uint2& extent [[buffer(3)]],
    const uint index [[thread_position_in_grid]]) -> void {
    const uint bin = heat_index(heat_cell((points[index] - grid.xy) / grid.z, grid.w > 0.0F), extent);
    if (bin != ~0U) {
        (void)atomic_fetch_add_explicit(&bins[bin], 1U, memory_order_relaxed);
    }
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
    const float2 pixel = view.zw / viz_size(output);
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

[[vertex]] auto scatter_vertex(const device float4* const points [[buffer(0)]], const constant float4* const config [[buffer(1)]], const uint corner [[vertex_id]], const uint item [[instance_id]])
    -> Chart_vertex {
    const float4 data = points[2U * item];
    const float2 extent = config[0].xy;
    const float4 view = config[1];
    const float2 at = (data.xy - view.xy) / view.zw * extent;
    const float2 basis = float2(corner & 1U, corner >> 1U) * 2.0F - 1.0F;
    const float2 local = basis * (max(data.z, 0.5F) + config[0].z + 1.0F);
    return {chart_position(at + local, extent), local, item};
}

[[fragment]] auto scatter_marks(const Chart_vertex input [[stage_in]],
    const device float4* const points [[buffer(0)]],
    const constant float4* const config [[buffer(1)]],
    const constant float4* const palette [[buffer(2)]],
    const device uint* const bins [[buffer(3)]],
    const constant uint2& extent [[buffer(4)]]) -> float4 {
    const float4 data = points[2U * input.item];
    const float4 appearance = points[2U * input.item + 1U];
    const float radius = max(data.z, 0.5F);
    const float2 at = input.local;
    const float2 size = float2(radius);
    const uint shape = as_type<uint>(data.w);
    const float d = shape == 0U   ? fast::length(at) - radius
                    : shape == 1U ? sdf_rounded_box(at, size, radius * 0.12F)
                    : shape == 2U ? field_triangle(at, size, 0.5F, 0.0F).distance
                                  : (abs(at.x) + abs(at.y) - radius) * M_SQRT1_2_F;
    const float2 grid_place = (data.xy - config[2].xy) / config[2].z;
    const uint bin = heat_index(heat_cell(grid_place, config[2].w > 0.0F), extent);
    const float neighborhood = bin != ~0U ? float(bins[bin]) : 1.0F;
    const float corrected = min(1.0F, data.z * data.z * 4.0F) / (1.0F + config[0].w * max(0.0F, neighborhood - 1.0F));
    const float4 tint = palette[as_type<uint>(appearance.x)];
    const float4 fill = premultiply(tint, sdf_aa_fill(d, 1.0F));
    const float4 outline = premultiply(config[3], config[0].z > 0.0F ? sdf_aa_stroke(d, config[0].z, 1.0F) : 0.0F);
    return blend_normal_premul(fill, outline) * (corrected * appearance.y);
}

[[vertex]] auto treemap_vertex(const device float4* const rectangles [[buffer(0)]], const constant float2& extent [[buffer(1)]], const uint corner [[vertex_id]], const uint item [[instance_id]])
    -> Chart_vertex {
    const float4 rect = rectangles[item * 3U];
    const float2 uv = float2(corner & 1U, corner >> 1U);
    const float2 p = rect.xy + uv * rect.zw;
    return {chart_position(p, extent), p, item};
}

[[fragment]] auto treemap_cushion(
    const Chart_vertex input [[stage_in]], const device float4* const rectangles [[buffer(0)]], const constant float2& extent [[buffer(1)]], const constant float4& lighting [[buffer(2)]]) -> float4 {
    const device float4* const entry = rectangles + 3U * input.item;
    const float4 rect = entry[0];
    const float4 parabola = entry[1];
    const float4 color = entry[2];
    const float2 gradient = fma(parabola.xy, input.local / extent, parabola.zw);
    const float3 normal = normalize(float3(-gradient, 1.0F));
    const float diffuse = saturate(dot(normal, lighting.xyz));
    const float ink = mix(lighting.w, 1.0F, diffuse);
    const float2 half_size = rect.zw * 0.5F;
    const float coverage = sdf_aa_fill(sdf_rounded_box(input.local - rect.xy - half_size, half_size, 0.0F), 1.0F);
    return premultiply(float4(color.rgb * ink, color.a), coverage);
}
