#pragma once

#include "primitives.h"
#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "blend.h"
#include "fields.h"
#include "geometry.h"
#include "noise.h"
#include "projections.h"
#include "sampling.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum metal_surface_mark_code : uint32_t { metal_surface_mark_code_hatch, metal_surface_mark_code_dots } metal_surface_mark_code;

typedef enum metal_hatch_filter_code : uint32_t { metal_hatch_filter_code_stroke, metal_hatch_filter_code_area } metal_hatch_filter_code;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
namespace shading {

// --- [COVERAGE]

template <typename T>
static inline auto periodic_distance(const T level) -> T {
    return metal::abs(level - metal::round(level));
}

static inline auto line_coverage(const float distance, const float footprint, const float width) -> float {
    const float scale = metal::max(footprint, FLT_MIN);
    return field_stroke(distance / scale, width, 1.0F);
}

static inline auto strip_coverage(const float position, const float footprint, const float diameter) -> float {
    const float duty = metal::saturate(diameter);
    const float2 edges = 0.5F + 0.5F * duty * float2(-1.0F, 1.0F);
    const auto overlap = [&](const float at, const float length) { return metal::max(0.0F, metal::min(length, edges.y - at) - metal::max(0.0F, edges.x - at)) / length; };
    return duty <= 0.0F || duty >= 1.0F ? duty
           : footprint > 0.0F           ? metal::saturate(periodic_box_average(position - metal::round(position) + 0.5F, footprint, duty, 1.0F, overlap))
                                        : float(periodic_distance(position) <= 0.5F * duty);
}

// --- [ISOLINES]

static inline auto isoline(const float2 field, const float2 widths, const float index_step) -> float {
    const float2 steps(1.0F, index_step);
    const float2 distances = periodic_distance(field.x / steps) * steps;
    const float2 resolved = 1.0F - metal::smoothstep(0.35F, 0.75F, field.y / steps);
    const float2 ink = resolved * float2(line_coverage(distances.x, field.y, widths.x), line_coverage(distances.y, field.y, widths.y));
    return metal::max(ink.x, ink.y) * metal::step(1e-7F, field.y);
}

template <typename Scalar, typename Ramp, typename Gap>
static inline auto isoline_band(const Scalar scalar, const Ramp ramp, const float4 style, const float2 range, const float origin, const float index_width, const float4 ink, const Gap gap) -> float4 {
    const float2 sample = scalar(int2(0));
    const auto valid = [](const float2 point) { return point.y > 0.0F && metal::isfinite(point.x); };
    const auto covered = [&] {
        const auto slope = [&](const int2 axis) {
            const float2 after = scalar(axis);
            const float2 before = scalar(-axis);
            const float forward = valid(after) ? metal::abs(after.x - sample.x) : INFINITY;
            const float backward = valid(before) ? metal::abs(sample.x - before.x) : INFINITY;
            const float width = metal::min(forward, backward);
            return metal::isfinite(width) ? width : 0.0F;
        };
        const float level = (sample.x - origin) / style.x;
        const float footprint = (slope(int2(1, 0)) + slope(int2(0, 1))) / style.x;
        const float marks = isoline(float2(level, footprint), float2(style.z, index_width), style.y);
        const float mapped = metal::mix(sample.x, origin + (metal::floor(level) + 0.5F) * style.x, style.w);
        const float tone = metal::saturate(safe_div(mapped - range.x, range.y - range.x, metal::step(range.x, mapped)));
        const float4 color = ramp_sample(ramp, 0U, ramp.get_width(), 0.0F, tone);
        const float coverage = marks > 0.0F ? marks * (1.0F - metal::saturate(gap())) : 0.0F;
        return metal::saturate(sample.y) * blend_normal_premul(premultiply(color), with_coverage(ink, coverage));
    };
    return valid(sample) ? covered() : float4(0.0F);
}

// --- [SURFACE_MARKS]

template <typename Plate>
static inline auto print_layers(const float2 paper, const float2 footprint, const float spacing, const float aspect_floor, const Plate& plate) -> float {
    const float scale = metal::max(metal::min(footprint.x, footprint.y), metal::max(footprint.x, footprint.y) * aspect_floor);
    const float lod = metal::fast::log2(metal::max(scale * spacing, 1e-7F));
    const float pitch = metal::fast::exp2(metal::floor(lod));
    const float2 point = paper / pitch;
    const float2 span = footprint / pitch;
    const float share = metal::smoothstep(0.0F, 1.0F, metal::fract(lod));
    const float fine = plate(point, span);
    return share > 0.0F ? metal::mix(fine, plate(0.5F * point, 0.5F * span), share) : fine;
}

static inline auto projected_paper(const float3 world, const float3 dx, const float3 dy, const metal::float2x2 turn, const uint axis) -> float4 {
    const auto project = [&](const float3 point) { return turn * (axis == 0U ? point.yz : axis == 1U ? point.xz : point.xy); };
    return float4(project(world), metal::abs(project(dx)) + metal::abs(project(dy)));
}

template <typename Mark>
static inline auto projected_marks(const float3 normal, const float sharpness, const Mark& mark) -> float {
    const float3 facing = metal::select(float3(0.0F), metal::abs(normal), metal::isfinite(normal));
    const float peak = metal::max(facing.x, metal::max(facing.y, facing.z));
    const auto blended = [&] {
        const float3 ratio = facing / peak;
        const float3 power = metal::select(float3(0.0F), metal::powr(metal::max(ratio, FLT_MIN), float3(sharpness)), ratio > 0.0F);
        const float3 weight = metal::max(power - FLT_EPSILON, 0.0F);
        const auto at = [&](const uint axis, const float share) { return share > 0.0F ? mark(axis) * share : 0.0F; };
        return (at(0U, weight.x) + at(1U, weight.y) + at(2U, weight.z)) / metal::dot(weight, float3(1.0F));
    };
    return sharpness > 0.0F && peak > FLT_MIN ? blended() : mark(facing.x == peak ? 0U : facing.y == peak ? 1U : 2U);
}

template <metal_hatch_filter_code Filter>
static inline auto hatched(const float4 paper, const float4 style, const float2 cross, const float tone, const float aspect_floor) -> float {
    const float shade = 1.0F - tone;
    const float width = shade * cross.x;
    const float second = cross.y > 0.0F ? metal::smoothstep(style.w, style.w + cross.y, shade) : float(shade >= style.w);
    const auto marks = [=](const float2 point, const float2 footprint) {
        const auto wobble = [&](const float2 at, const uint seed) { return style.z > 0.0F ? style.z * gradient_noise(at, seed) : 0.0F; };
        const auto stroke = [](const float position, const float span, const float diameter) {
            return Filter == metal_hatch_filter_code_area ? strip_coverage(position, span, diameter) : line_coverage(periodic_distance(position), span, diameter / metal::max(span, FLT_MIN));
        };
        const float primary = stroke(point.y + wobble(float2(point.x * 0.5F, metal::floor(point.y + 0.5F)), 19U), footprint.y, 2.0F * width);
        const float secondary = second > 0.0F ? stroke(point.x + wobble(float2(metal::floor(point.x + 0.5F), point.y * 0.5F), 43U), footprint.x, 2.0F * width * second) : 0.0F;
        return 1.0F - (1.0F - primary) * (1.0F - secondary);
    };
    return width > 0.0F ? print_layers(paper.xy, paper.zw, style.x, aspect_floor, marks) : 0.0F;
}

static inline auto dotted(const float4 paper, const float4 style, const float tone, const float aspect_floor) -> float {
    const float level = metal::saturate((0.5F - tone) * style.z + 0.5F);
    const auto marks = [=](const float2 point, const float2 footprint) {
        const float distance = metal::fast::length(point - metal::round(point));
        const float radius = style.w * metal::fast::sqrt(level);
        const float edge = metal::min(0.5F, metal::max(footprint.x, footprint.y));
        const float disk = field_coverage(distance - radius, metal::max(edge, 1e-6F));
        const float mean = disc_coverage(2.0F * radius, 1.0F);
        return metal::mix(disk, mean, metal::smoothstep(0.2F, 0.5F, edge));
    };
    return level > 0.0F && style.w > 0.0F ? print_layers(paper.xy, paper.zw, style.x, aspect_floor, marks) : 0.0F;
}

template <metal_hatch_filter_code Filter, typename Light>
static inline auto surface_print(const metal::texture2d<float, metal::access::read> positions,
    const metal::texture2d<float, metal::access::read> normals,
    const uint2 position,
    const Light light,
    const bool has_normals,
    const metal_surface_mark_code mark,
    const float4 style,
    const float2 cross,
    const float4 paper_color,
    const float4 ink_color,
    const metal_print_projection projection) -> float4 {
    const float4 world = positions.read(position);
    const auto covered = [&] {
        const float3 dx = surface_delta(positions, position, world.xyz, int2(1, 0));
        const float3 dy = surface_delta(positions, position, world.xyz, int2(0, 1));
        const float3 geometric = safe_normalize(metal::cross(safe_normalize(dy), safe_normalize(dx)));
        const float3 supplied = sampled_normal(normals, position, has_normals);
        const bool has_geometric = metal::length_squared(geometric) > 0.0F;
        const bool use_supplied = metal::length_squared(supplied) > 0.0F && (!has_geometric || metal::abs(metal::dot(supplied, geometric)) > 0.15F);
        const float3 normal = use_supplied ? supplied : has_geometric ? geometric : float3(0.0F, 0.0F, 1.0F);
        const float level = metal::saturate(light());
        const float tone = projection.gamma == 1.0F ? level : metal::powr(level, 1.0F / projection.gamma);
        const auto turn = rotation(style.y);
        const float stroke = projected_marks(normal, projection.sharpness, [&](const uint axis) {
            const float4 paper = projected_paper(world.xyz, dx, dy, turn, axis);
            return mark == metal_surface_mark_code_hatch ? hatched<Filter>(paper, style, cross, tone, projection.minimum_aspect) : dotted(paper, style, tone, projection.minimum_aspect);
        });
        return metal::saturate(world.w) * blend_normal_premul(premultiply(paper_color), with_coverage(ink_color, stroke));
    };
    return world.w > 0.0F && metal::all(metal::isfinite(world.xyz)) ? covered() : float4(0.0F);
}

}

#endif
