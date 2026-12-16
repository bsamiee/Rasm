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
static inline auto print_layers(const float2 paper, const float2 footprint, const float spacing, const float scale, const Plate& plate) -> float {
    const float lod = metal::fast::log2(metal::max(scale * spacing, 1e-7F));
    const float pitch = metal::fast::exp2(metal::floor(lod));
    return metal::mix(plate(paper / pitch, footprint / pitch), plate(paper / (2.0F * pitch), footprint / (2.0F * pitch)), metal::smoothstep(0.0F, 1.0F, metal::fract(lod)));
}

static inline auto paper_sample(const metal::texture2d<float, metal::access::read> positions, const uint2 pixel, const float3 world, const float3 normal, const float angle) -> float4 {
    const float3 major = metal::abs(normal);
    const bool drop_x = major.x >= metal::max(major.y, major.z);
    const bool drop_y = major.y >= major.z;
    const metal::float2x2 turn = rotation(angle);
    const auto project = [&](const float3 point) { return turn * (drop_x ? point.yz : drop_y ? point.xz : point.xy); };
    const float2 dx = project(surface_delta(positions, pixel, world, int2(1, 0)));
    const float2 dy = project(surface_delta(positions, pixel, world, int2(0, 1)));
    return float4(project(world), metal::abs(dx) + metal::abs(dy));
}

static inline auto hatched(const float4 paper, const float4 style, const float2 cross, const float light) -> float {
    const float shade = 1.0F - metal::saturate(light);
    const float scale = metal::max(metal::min(paper.z, paper.w), metal::max(paper.z, paper.w) * 0.2F);
    const float width = shade * cross.x;
    const float second = cross.y > 0.0F ? metal::smoothstep(style.w, style.w + cross.y, shade) : float(shade >= style.w);
    const auto marks = [=](const float2 point, const float2 footprint) {
        const float along = point.y + style.z * gradient_noise(float2(point.x * 0.5F, metal::floor(point.y + 0.5F)), 19U);
        const float across = point.x + style.z * gradient_noise(float2(metal::floor(point.x + 0.5F), point.y * 0.5F), 43U);
        const float primary = line_coverage(periodic_distance(along), footprint.y, 2.0F * width / metal::max(footprint.y, 1e-6F));
        const float secondary = line_coverage(periodic_distance(across), footprint.x, 2.0F * width * second / metal::max(footprint.x, 1e-6F));
        return 1.0F - (1.0F - primary) * (1.0F - secondary);
    };
    return print_layers(paper.xy, paper.zw, style.x, scale, marks);
}

static inline auto dotted(const float4 paper, const float4 style, const float light) -> float {
    const float level = metal::saturate((0.5F - light) * style.z + 0.5F);
    const float scale = metal::max(metal::min(paper.z, paper.w), metal::max(paper.z, paper.w) * 0.1F);
    const auto marks = [=](const float2 point, const float2 footprint) {
        const float distance = metal::fast::length(point - metal::round(point));
        const float radius = style.w * metal::fast::sqrt(level);
        const float edge = metal::min(0.5F, metal::max(footprint.x, footprint.y));
        const float disk = field_coverage(distance - radius, metal::max(edge, 1e-6F));
        return level > 0.0F ? metal::mix(disk, metal::saturate(M_PI_F * radius * radius), metal::smoothstep(0.2F, 0.5F, edge)) : 0.0F;
    };
    return print_layers(paper.xy, paper.zw, style.x, scale, marks);
}

static inline auto surface_print(const metal::texture2d<float, metal::access::read> positions,
    const metal::texture2d<float, metal::access::read> normals,
    const uint2 p,
    const float light,
    const Surface_mark mark,
    const float4 style,
    const float2 cross,
    const float4 paper_color,
    const float4 ink_color) -> float4 {
    const float4 world = positions.read(p);
    const auto covered = [&] {
        const float4 paper = paper_sample(positions, p, world.xyz, normals.read(p).xyz, style.y);
        const float stroke = mark == Surface_mark::hatch ? hatched(paper, style, cross, light) : dotted(paper, style, light);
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
