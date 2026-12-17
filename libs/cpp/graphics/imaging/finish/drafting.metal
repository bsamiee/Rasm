#include <metal_stdlib>

#include "graphics/imaging/finish/drafting.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto surface_delta(const metal::texture2d<float, metal::access::read> positions, const uint2 pixel, const float3 center, const int2 step) -> float3 {
    const float4 next = clamped(positions, int2(pixel) + step);
    const float4 prev = clamped(positions, int2(pixel) - step);
    const float3 forward = next.xyz - center;
    const float3 backward = center - prev.xyz;
    const float fwd = next.w > 0.0F && metal::all(metal::isfinite(forward)) ? metal::length_squared(forward) : INFINITY;
    const float bwd = prev.w > 0.0F && metal::all(metal::isfinite(backward)) ? metal::length_squared(backward) : INFINITY;
    return metal::isfinite(metal::min(fwd, bwd)) ? (fwd <= bwd ? forward : backward) : float3(0.0F);
}

inline auto derived_normal(const float3 dx, const float3 dy) -> float3 {
    const float3 axis = safe_normalize(metal::cross(dy, dx));
    return metal::length_squared(axis) > 0.0F ? axis : float3(0.0F, 0.0F, 1.0F);
}

inline auto surface_normal(const metal::texture2d<float, metal::access::read> normals, const uint has_normals, const uint2 p, const float3 dx, const float3 dy) -> float3 {
    const float3 derived = derived_normal(dx, dy);
    const float3 stored = has_normals != 0U ? normals.read(p).xyz : float3(0.0F);
    const float3 unit = metal::all(metal::isfinite(stored)) && metal::length_squared(stored) > 1e-6F ? safe_normalize(stored) : float3(0.0F);
    const bool valid = metal::length_squared(unit) > 0.0F && metal::abs(metal::dot(unit, derived)) > 0.15F;
    return valid ? unit : derived;
}

inline auto periodic_distance(const float level) -> float { return metal::abs(level - metal::round(level)); }

inline auto line_coverage(const float distance, const float footprint, const float width) -> float { return sdf_aa_stroke(distance / metal::max(footprint, FLT_MIN), width, 1.0F); }

inline auto perceptual_tone(const float linear) -> float { return metal::pow(metal::saturate(linear), 1.0F / 2.2F); }

template <typename Plate>
inline auto print_layers(const float2 paper, const float2 footprint, const float spacing, const float scale, const Plate& plate) -> float {
    const float lod = metal::fast::log2(metal::max(scale * spacing, 1e-7F));
    const float pitch = metal::fast::exp2(metal::floor(lod));
    return metal::mix(plate(paper / pitch, footprint / pitch), plate(paper / (2.0F * pitch), footprint / (2.0F * pitch)), metal::smoothstep(0.0F, 1.0F, metal::fract(lod)));
}

inline auto hatched(const float4 paper, const float4 style, const float2 cross, const float tone) -> float {
    const float shade = 1.0F - tone;
    const float scale = metal::max(metal::min(paper.z, paper.w), metal::max(paper.z, paper.w) * 0.25F);
    const float width = shade * cross.x;
    const float second = cross.y > 0.0F ? metal::smoothstep(style.w, style.w + cross.y, shade) : float(shade >= style.w);
    const float mean_primary = metal::saturate(2.0F * width);
    const float mean_secondary = metal::saturate(2.0F * width * second);
    const auto marks = [=](const float2 point, const float2 footprint) {
        const float along = point.y + style.z * gradient_noise(float2(point.x * 0.5F, metal::floor(point.y + 0.5F)), 19U);
        const float across = point.x + style.z * gradient_noise(float2(metal::floor(point.x + 0.5F), point.y * 0.5F), 43U);
        const float raw_primary = line_coverage(periodic_distance(along), footprint.y, 2.0F * width / metal::max(footprint.y, 1e-6F));
        const float raw_secondary = line_coverage(periodic_distance(across), footprint.x, 2.0F * width * second / metal::max(footprint.x, 1e-6F));
        const float primary = metal::mix(raw_primary, mean_primary, metal::smoothstep(0.35F, 0.75F, footprint.y));
        const float secondary = metal::mix(raw_secondary, mean_secondary, metal::smoothstep(0.35F, 0.75F, footprint.x));
        return 1.0F - (1.0F - primary) * (1.0F - secondary);
    };
    return print_layers(paper.xy, paper.zw, style.x, scale, marks);
}

inline auto dotted(const float4 paper, const float4 style, const float tone) -> float {
    const float level = metal::saturate((0.5F - tone) * style.z + 0.5F);
    const float scale = metal::max(metal::min(paper.z, paper.w), metal::max(paper.z, paper.w) * 0.15F);
    const auto marks = [=](const float2 point, const float2 footprint) {
        const float distance = metal::fast::length(point - metal::round(point));
        const float radius = style.w * metal::fast::sqrt(level);
        const float edge = metal::min(0.5F, metal::max(footprint.x, footprint.y));
        const float disk = field_coverage(distance - radius, metal::max(edge, 1e-6F));
        return level > 0.0F ? metal::mix(disk, metal::saturate(M_PI_F * radius * radius), metal::smoothstep(0.2F, 0.5F, edge)) : 0.0F;
    };
    return print_layers(paper.xy, paper.zw, style.x, scale, marks);
}

inline auto projected_paper(const float3 world, const float3 dx, const float3 dy, const metal::float2x2 turn, const uint axis) -> float4 {
    const auto drop = [&](const float3 point) { return turn * (axis == 0U ? point.yz : axis == 1U ? point.xz : point.xy); };
    const float2 u = drop(dx);
    const float2 v = drop(dy);
    return float4(drop(world), metal::abs(u) + metal::abs(v));
}

inline auto isoline(const float2 field, const float2 widths, const float index_step) -> float {
    const float2 steps(1.0F, index_step);
    const float2 levels = field.x / steps;
    const float2 distances = metal::abs(levels - metal::round(levels)) * steps;
    const float2 resolved = 1.0F - metal::smoothstep(0.35F, 0.75F, field.y / steps);
    const float2 ink = resolved * float2(line_coverage(distances.x, field.y, widths.x), line_coverage(distances.y, field.y, widths.y));
    return metal::max(ink.x, ink.y) * metal::step(1e-7F, field.y);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void surface_print(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> shade [[texture(3)]],
    const constant Surface_print& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 world = positions.read(p);
    const auto covered = [&]() -> float4 {
        const float light = metal::dot(unpremultiply(shade.read(p)).rgb, float3(settings.luminance));
        const float tone = perceptual_tone(light);
        const float3 dx = surface_delta(positions, p, world.xyz, int2(1, 0));
        const float3 dy = surface_delta(positions, p, world.xyz, int2(0, 1));
        const float3 normal = surface_normal(normals, settings.has_normals, p, dx, dy);
        const float3 power = metal::pow(metal::abs(normal), 4.0F);
        const float3 weights = power / metal::max(power.x + power.y + power.z, FLT_MIN);
        const metal::float2x2 turn = rotation(settings.style.y);
        const auto sample_axis = [&](const uint axis, const float weight) -> float {
            const auto evaluated = [&] {
                const float4 paper = projected_paper(world.xyz, dx, dy, turn, axis);
                return settings.dots != 0U ? dotted(paper, settings.style, tone) : hatched(paper, settings.style, settings.cross, tone);
            };
            return weight > 1e-3F ? weight * evaluated() : 0.0F;
        };
        const float stroke = sample_axis(0U, weights.x) + sample_axis(1U, weights.y) + sample_axis(2U, weights.z);
        return blend_normal_premul(premultiply(float4(settings.paper), metal::saturate(world.w)), premultiply(float4(settings.ink), metal::saturate(stroke * world.w)));
    };
    output.write(world.w > 0.0F && metal::all(metal::isfinite(world.xyz)) ? covered() : float4(0.0F), p);
}

[[kernel]] void isoline_band(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> scalar [[texture(1)]],
    const metal::texture2d<float, metal::access::read> labels [[texture(2)]],
    const metal::texture2d<float, metal::access::read> ramp [[texture(3)]],
    const constant Isoline_band& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const auto read = [&](const int2 offset) {
        const float4 texel = clamped(scalar, int2(p) + offset);
        return float2(texel[settings.channel], texel.a);
    };
    const auto valid = [](const float2 point) { return point.y > 0.0F && metal::isfinite(point.x); };
    const float2 sample = read(int2(0));
    const auto covered = [&]() -> float4 {
        const auto slope = [&](const int2 axis) -> float {
            const float2 pos = read(axis);
            const float2 neg = read(-axis);
            const bool hp = valid(pos);
            const bool hn = valid(neg);
            const float dp = hp ? pos.x - sample.x : 0.0F;
            const float dn = hn ? sample.x - neg.x : 0.0F;
            return hp && hn ? (metal::abs(dp) <= metal::abs(dn) ? dp : dn) : hp ? dp : hn ? dn : 0.0F;
        };
        const float2 slopes(slope(int2(1, 0)), slope(int2(0, 1)));
        const float level = (sample.x - settings.origin) / settings.style.x;
        const float footprint = metal::dot(metal::abs(slopes), float2(1.0F / settings.style.x));
        const float marks = isoline(float2(level, footprint), float2(settings.style.z, settings.index_width), settings.style.y);
        const float mapped = metal::mix(sample.x, settings.origin + (metal::floor(level) + 0.5F) * settings.style.x, settings.style.w);
        const float4 color = ramp_sample(ramp, 0U, ramp.get_width(), 0.0F, metal::saturate((mapped - settings.range.x) / (settings.range.y - settings.range.x)));
        const float gap = clamped(labels, int2(p)).r;
        return metal::saturate(sample.y) * blend_normal_premul(premultiply(color), premultiply(float4(settings.ink), metal::saturate(marks * (1.0F - metal::saturate(gap)))));
    };
    output.write(valid(sample) ? covered() : float4(0.0F), p);
}
