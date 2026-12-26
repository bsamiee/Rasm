#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/image_pair.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/microfacet.h"
#include "graphics/shading/projections.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Pictures>
[[gnu::always_inline]] static inline auto dissolved(const Pictures pictures, const float2 first, const float2 second, const float share) -> float4 {
    return shading::mixed(share, [&] { return pictures.first(first); }, [&] { return pictures.second(second); });
}

static inline auto framed(const float2 uv, const float2 extent) -> float {
    const float2 inside = metal::saturate(0.5F + metal::min(uv, 1.0F - uv) * extent);
    return inside.x * inside.y;
}

// --- [CAMERA]

template <typename Pictures>
[[gnu::always_inline]] inline auto shader_camera_transition::operator()(const Transition_location at, const Pictures pictures) const -> float4 {
    const float middle = at.excursion();
    const float side = at.side();
    const float blur = defocus * middle;
    const float2 opening = blur > 0.0F ? iris_point(iris, at.lens) * (blur * side) / at.extent : float2(0.0F);
    const float pitch = metal::max(mosaic * middle, 0.0F);
    const float2 pixel = at.uv * at.extent;
    const float2 place = pitch > at.pixel.x ? (metal::floor(pixel / pitch) + 0.5F) * pitch / at.extent : at.uv;
    const float width = metal::max3(at.pixel.x, pitch, blur * side * at.spread * metal::sqrt(M_PI_F));
    const auto view = [&](const float phase, const bool incoming) {
        const float scale = metal::exp2(-zoom * phase);
        const metal::float2x2 turned = scale * rotation(-roll * phase);
        const float2 arm = turned * ((place - center) * at.extent) / at.extent + center + travel * phase + opening;
        const float2 folded = 1.0F - metal::abs(2.0F * metal::fract(0.5F * arm) - 1.0F);
        const float2 shown = edge == shader_picture_edge_mirrored ? folded : arm;
        const metal::float2x2 steps(turned[0] * width / at.extent, turned[1] * width / at.extent);
        const float covered = edge == shader_picture_edge_mirrored ? 1.0F : framed(arm, at.extent / scale);
        return metal::float2x4(incoming ? pictures.second(shown, steps) : pictures.first(shown, steps), float4(covered));
    };
    const float share = crossing(at.progress, dissolve);
    const auto seen = [&](const float phase, const float weight, const bool incoming) { return weight > 0.0F || edge == shader_picture_edge_open ? view(phase, incoming) : metal::float2x4(0.0F); };
    const metal::float2x4 first = seen(at.progress, 1.0F - share, false);
    const metal::float2x4 second = seen(at.progress - 1.0F, share, true);
    const float2 weights = (float2(1.0F - share, share) + FLT_EPSILON) * float2(first[1].x, second[1].x);
    const float covered = metal::saturate(first[1].x + second[1].x);
    const float4 image = (first[0] * weights.x + second[0] * weights.y) * safe_div(covered, weights.x + weights.y) + (1.0F - covered) * frame.surround;
    const float veiled = veil.a * middle;
    return float4((image.rgb * (1.0F - veiled) + veil.rgb * (veiled * image.a)) * metal::exp2(exposure * middle), image.a);
}

// --- [CONTAINER]

template <typename Pictures>
[[gnu::always_inline]] inline auto shader_container_transition::operator()(const Transition_location at, const Pictures pictures) const -> float4 {
    const float4 rectangle = metal::mix(from_rect, to_rect, at.progress);
    const float2 extent = metal::max(rectangle.zw * at.extent, at.pixel);
    const float2 local = (at.uv - rectangle.xy) * at.extent;
    const float2 offset = local - 0.5F * extent;
    const float distance = rounded_rectangle(offset.x, offset.y, 0.5F * extent, metal::mix(from_radius, to_radius, at.progress), true);
    const float filled = field_coverage(distance, at.pixel.x);
    const float4 shade = premultiply(shadow, shadow_feather > 0.0F ? sdf_analytic_shadow(distance, shadow_feather) : 0.0F);
    const float2 widths = extent / at.extent;
    const float2 uv = 0.5F + (metal::saturate(local / extent) - 0.5F) * widths / metal::max(widths.x, widths.y);
    const auto shown = [&] {
        const float4 picture = dissolved(pictures, uv, uv, crossing(at.progress, dissolve));
        return blend_normal_premul(shade * picture.a, picture * filled);
    };
    return filled > 0.0F || shade.a > 0.0F ? shown() : float4(0.0F);
}

// --- [GENIE]

template <typename Pictures>
[[gnu::always_inline]] inline auto shader_genie_transition::operator()(const Transition_location at, const Pictures pictures) const -> float4 {
    const metal::float2x2 turned = rotation(metal::rint(float2(metal::cospi(0.5F * float(edge)), metal::sinpi(0.5F * float(edge)))));
    const auto profile = [&](const float along) -> Funnel_section {
        const float share = at.progress * metal::smoothstep(0.0F, 1.0F, along);
        return {metal::mix(0.5F, target, share), 1.0F - pinch * share};
    };
    const Funnel_sample source = funnel_source((at.uv - 0.5F) * turned + 0.5F, float2(at.progress * lift, 1.0F), 0.5F, profile);
    const float2 extent = metal::abs((at.extent / at.pixel) * turned);
    const float left = metal::max(1.0F - framed(source.point, source.scale * extent), ramp(at.progress - lift, 1.0F - lift));
    return dissolved(pictures, turned * (metal::saturate(source.point) - 0.5F) + 0.5F, at.uv, left);
}

// --- [MORPH]

template <typename Pictures>
[[gnu::always_inline]] inline auto shader_morph_transition::operator()(const Transition_location at, const Pictures pictures) const -> float4 {
    const float2 forward = pictures.map(at.uv).xy;
    const float2 backward = pictures.returning(at.uv).xy;
    const auto trusted = [&] {
        const float distance = metal::max(metal::length(forward), metal::length(backward));
        const float2 reach = metal::max(metal::abs(forward), metal::abs(backward));
        const float error = metal::length(forward + pictures.returning(at.uv + forward).xy) + metal::length(backward + pictures.map(at.uv + backward).xy);
        const float agreement = metal::isfinite(error) ? 1.0F - metal::smoothstep(consistency, 2.0F * consistency, error) : 0.0F;
        return metal::saturate(strength * pictures.trust(at.uv)) * agreement * clearance(at.uv, reach) * (1.0F - metal::smoothstep(0.5F * longest, longest, distance));
    };
    const float trust = present(float4(forward, backward)) ? trusted() : 0.0F;
    const float4 moved = trust > 0.0F ? dissolved(pictures, at.uv - forward * at.progress, at.uv - backward * (1.0F - at.progress), at.progress) : float4(0.0F);
    return trust < 1.0F ? metal::mix(dissolved(pictures, at.uv, at.uv, at.progress), moved, trust) : moved;
}

// --- [PARALLAX]

template <typename Pictures>
[[gnu::always_inline]] inline auto shader_parallax_transition::operator()(const Transition_location at, const Pictures pictures) const -> float4 {
    const float2 shift = bearing(angle) * distance / at.extent;
    constexpr uint most = shader_transition_limit_steps;
    const uint depths = metal::clamp(steps, 1U, most);
    const float step = 1.0F / float(depths);
    const auto met = [&](const float phase, const bool incoming) {
        const auto displaced = [&](const float depth) { return at.uv + shift * phase * (1.0F - depth); };
        const auto marched = [&](const uint index, const float4 held) {
            const float depth = metal::min(1.0F, float(index) * step);
            const float2 place = displaced(depth);
            const float stored = metal::all(place == metal::saturate(place)) ? pictures.depth(place, incoming) : -1.0F;
            const bool valid = stored >= 0.0F && stored <= 1.0F;
            const float gap = valid ? stored - depth : 0.0F;
            const bool hit = valid && gap <= 0.0F && gap >= -2.0F * step;
            const float back = held.w > 0.0F && hit ? step * gap / (held.w - gap) : 0.0F;
            return hit ? float4(displaced(depth + back), 1.0F, gap) : float4(at.uv, 0.0F, gap);
        };
        return fold(Steps<most + 1U>(depths + 1U), float4(at.uv, 0.0F, 0.0F), marched, [](const float4 held) { return held.z == 0.0F; }).xyz;
    };
    const float3 first = met(at.progress, false);
    const float3 second = met(at.progress - 1.0F, true);
    return dissolved(pictures, first.xy, second.xy, first.z == second.z ? at.progress : second.z);
}

#endif
