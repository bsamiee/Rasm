#pragma once

#include "graphics/effects/viewport_operations.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/sampling.h"

#pragma METAL fp math_mode(relaxed)

namespace viewport {

// --- [MODELS] --------------------------------------------------------------------------

enum class Surface_mark : uint { hatch, dots };

enum class Hatch_filter : uint { stroke, area };

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto periodic_distance(const float level) -> float { return metal::abs(level - metal::round(level)); }

static inline auto line_coverage(const float distance, const float footprint, const float width) -> float {
    const float scale = metal::max(footprint, FLT_MIN);
    return sdf_aa_stroke(distance / scale, width, 1.0F);
}

static inline auto isoline(const float2 field, const float2 widths, const float index_step) -> float {
    const float2 steps(1.0F, index_step);
    const float2 levels = field.x / steps;
    const float2 distances = metal::abs(levels - metal::round(levels)) * steps;
    const float2 resolved = 1.0F - metal::smoothstep(0.35F, 0.75F, field.y / steps);
    const float2 ink = resolved * float2(line_coverage(distances.x, field.y, widths.x), line_coverage(distances.y, field.y, widths.y));
    return metal::max(ink.x, ink.y) * metal::step(1e-7F, field.y);
}

template <typename Plate>
static inline auto print_layers(const float2 paper, const float2 footprint, const float spacing, const float aspect_floor, const Plate& plate) -> float {
    const float scale = metal::max(metal::min(footprint.x, footprint.y), metal::max(footprint.x, footprint.y) * aspect_floor);
    const float lod = metal::fast::log2(metal::max(scale * spacing, 1e-7F));
    const float pitch = metal::fast::exp2(metal::floor(lod));
    return metal::mix(plate(paper / pitch, footprint / pitch), plate(paper / (2.0F * pitch), footprint / (2.0F * pitch)), metal::smoothstep(0.0F, 1.0F, metal::fract(lod)));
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
        const float3 weight = power / metal::dot(power, float3(1.0F));
        const auto at = [&](const uint axis, const float share) { return share > 1e-3F ? mark(axis) * share : 0.0F; };
        return at(0U, weight.x) + at(1U, weight.y) + at(2U, weight.z);
    };
    return sharpness > 0.0F && peak > FLT_MIN ? blended() : mark(facing.x == peak ? 0U : facing.y == peak ? 1U : 2U);
}

static inline auto print_tone(const float light, const float gamma) -> float { return gamma == 1.0F ? light : light > 0.0F ? metal::powr(metal::min(light, 1.0F), 1.0F / gamma) : 0.0F; }

template <Hatch_filter Filter>
static inline auto hatched(const float4 paper, const float4 style, const float2 cross, const float tone, const float aspect_floor) -> float {
    const float shade = 1.0F - tone;
    const float width = shade * cross.x;
    const float second = cross.y > 0.0F ? metal::smoothstep(style.w, style.w + cross.y, shade) : float(shade >= style.w);
    const auto marks = [=](const float2 point, const float2 footprint) {
        const float along = point.y + style.z * gradient_noise(float2(point.x * 0.5F, metal::floor(point.y + 0.5F)), 19U);
        const float across = point.x + style.z * gradient_noise(float2(metal::floor(point.x + 0.5F), point.y * 0.5F), 43U);
        const auto stroke = [](const float position, const float span, const float diameter) {
            const float coverage = line_coverage(periodic_distance(position), span, diameter / metal::max(span, 1e-6F));
            return Filter == Hatch_filter::area ? metal::mix(coverage, metal::saturate(diameter), metal::smoothstep(0.35F, 0.75F, span)) : coverage;
        };
        const float primary = stroke(along, footprint.y, 2.0F * width);
        const float secondary = stroke(across, footprint.x, 2.0F * width * second);
        return 1.0F - (1.0F - primary) * (1.0F - secondary);
    };
    return print_layers(paper.xy, paper.zw, style.x, aspect_floor, marks);
}

static inline auto dotted(const float4 paper, const float4 style, const float tone, const float aspect_floor) -> float {
    const float level = metal::saturate((0.5F - tone) * style.z + 0.5F);
    const auto marks = [=](const float2 point, const float2 footprint) {
        const float distance = metal::fast::length(point - metal::round(point));
        const float radius = style.w * metal::fast::sqrt(level);
        const float edge = metal::min(0.5F, metal::max(footprint.x, footprint.y));
        const float disk = field_coverage(distance - radius, metal::max(edge, 1e-6F));
        return level > 0.0F ? metal::mix(disk, metal::saturate(M_PI_F * radius * radius), metal::smoothstep(0.2F, 0.5F, edge)) : 0.0F;
    };
    return print_layers(paper.xy, paper.zw, style.x, aspect_floor, marks);
}

static inline auto surface_print(const metal::texture2d<float, metal::access::read> positions,
    const metal::texture2d<float, metal::access::read> normals,
    const uint2 p,
    const float light,
    const Surface_mark mark,
    const float4 style,
    const float2 cross,
    const float4 paper_color,
    const float4 ink_color,
    const metal_print_projection projection) -> float4 {
    const float4 world = positions.read(p);
    const auto covered = [&] {
        const float3 dx = surface_delta(positions, p, world.xyz, int2(1, 0));
        const float3 dy = surface_delta(positions, p, world.xyz, int2(0, 1));
        const auto turn = rotation(style.y);
        const float tone = print_tone(light, projection.gamma);
        const float stroke = projected_marks(normals.read(p).xyz, projection.sharpness, [&](const uint axis) {
            const float4 paper = projected_paper(world.xyz, dx, dy, turn, axis);
            return mark == Surface_mark::hatch ? hatched<Hatch_filter::stroke>(paper, style, cross, metal::saturate(tone), projection.minimum_aspect)
                                               : dotted(paper, style, tone, projection.minimum_aspect);
        });
        return blend_normal_premul(with_coverage(paper_color, world.w), with_coverage(ink_color, stroke * world.w));
    };
    return world.w > 0.0F && metal::all(metal::isfinite(world.xyz)) ? covered() : float4(0.0F);
}

template <typename Scalar, typename Ramp>
static inline auto isoline_band(const Scalar& scalar, const Ramp ramp, const float4 style, const float2 range, const float origin, const float index_width, const float4 ink, const float gap)
    -> float4 {
    const float2 sample = scalar(int2(0));
    const auto valid = [](const float2 point) { return point.y > 0.0F && metal::isfinite(point.x); };
    const auto covered = [&] {
        const auto relative = [&](const int2 offset) {
            const float2 neighbor = scalar(offset);
            return valid(neighbor) ? neighbor.x : sample.x;
        };
        const float2 slopes = float2(relative(int2(1, 0)) - relative(int2(-1, 0)), relative(int2(0, 1)) - relative(int2(0, -1)));
        const float level = (sample.x - origin) / style.x;
        const float footprint = metal::dot(metal::abs(slopes), float2(0.5F / style.x));
        const float marks = isoline(float2(level, footprint), float2(style.z, index_width), style.y);
        const float mapped = metal::mix(sample.x, origin + (metal::floor(level) + 0.5F) * style.x, style.w);
        const float4 color = ramp_sample(ramp, 0U, ramp.get_width(), 0.0F, metal::saturate((mapped - range.x) / (range.y - range.x)));
        return metal::saturate(sample.y) * blend_normal_premul(premultiply(color), with_coverage(ink, marks * (1.0F - metal::saturate(gap))));
    };
    return valid(sample) ? covered() : float4(0.0F);
}

}
