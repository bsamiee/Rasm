#include <metal_stdlib>

#include "graphics/effects/drawing.h"
#include "graphics/imaging/finish/drafting.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto derived_normal(const float3 dx, const float3 dy) -> float3 {
    const float3 axis = safe_normalize(metal::cross(dy, dx));
    return metal::length_squared(axis) > 0.0F ? axis : float3(0.0F, 0.0F, 1.0F);
}

inline auto surface_normal(const metal::texture2d<float, metal::access::read> normals, const uint has_normals, const uint2 p, const float3 dx, const float3 dy) -> float3 {
    const float3 derived = derived_normal(dx, dy);
    const float3 unit = sampled_normal(normals, p, has_normals != 0U);
    const bool valid = metal::length_squared(unit) > 0.0F && metal::abs(metal::dot(unit, derived)) > 0.15F;
    return valid ? unit : derived;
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
        const float tone = metal::saturate(viewport::print_tone(light, settings.projection.gamma));
        const float3 dx = viewport::surface_delta(positions, p, world.xyz, int2(1, 0));
        const float3 dy = viewport::surface_delta(positions, p, world.xyz, int2(0, 1));
        const float3 normal = surface_normal(normals, settings.has_normals, p, dx, dy);
        const metal::float2x2 turn = rotation(settings.style.y);
        const float stroke = viewport::projected_marks(normal, settings.projection.sharpness, [&](const uint axis) {
            const float4 paper = viewport::projected_paper(world.xyz, dx, dy, turn, axis);
            return settings.dots != 0U ? viewport::dotted(paper, settings.style, tone, settings.projection.minimum_aspect)
                                       : viewport::hatched<viewport::Hatch_filter::area>(paper, settings.style, settings.cross, tone, settings.projection.minimum_aspect);
        });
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
        const float marks = viewport::isoline(float2(level, footprint), float2(settings.style.z, settings.index_width), settings.style.y);
        const float mapped = metal::mix(sample.x, settings.origin + (metal::floor(level) + 0.5F) * settings.style.x, settings.style.w);
        const float4 color = ramp_sample(ramp, 0U, ramp.get_width(), 0.0F, metal::saturate((mapped - settings.range.x) / (settings.range.y - settings.range.x)));
        const float gap = clamped(labels, int2(p)).r;
        return metal::saturate(sample.y) * blend_normal_premul(premultiply(color), premultiply(float4(settings.ink), metal::saturate(marks * (1.0F - metal::saturate(gap)))));
    };
    output.write(valid(sample) ? covered() : float4(0.0F), p);
}
