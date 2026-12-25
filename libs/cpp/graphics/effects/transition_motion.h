#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"
#include "image_pair.h"
#include "transitions.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Sources>
static inline auto paired(const shader_linear_crossfade fade, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const auto weighted = [&] {
        const float4 from = sources.from(location.uv);
        const float speed = 1.0F + fade.highlight_weight * metal::saturate(straight_luma(from));
        return metal::mix(from, sources.to(location.uv), metal::fast::powr(progress, speed));
    };
    return fade.highlight_weight == 0.0F ? pair_mix(sources, location.uv, location.uv, progress) : weighted();
}

template <typename Sources>
static inline auto paired(const shader_displace_crossfade fade, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const float2 uv = location.uv;
    const auto luminance = [&] {
        const auto contrast = [&](const float2 axis) {
            const float2 reach = axis * fade.blur_radius / location.extent;
            const auto tap = [&](const float2 at) {
                const float2 bounded = metal::saturate(at);
                return straight_luma(0.5F * (sources.from(bounded) + sources.to(bounded)));
            };
            return tap(uv + reach) - tap(uv - reach);
        };
        return float2(contrast(float2(1.0F, 0.0F)), contrast(float2(0.0F, 1.0F)));
    };
    const auto vector = [&]() -> float2 {
        switch (fade.displacement) {
        case shader_transition_displacement_noise: {
            const float2 point = uv * fade.frequency;
            return float2(gradient_noise(point, fade.seed), gradient_noise(point, branch(fade.seed, 1U)));
        }
        case shader_transition_displacement_luminance:
            return fade.blur_radius > 0.0F ? luminance() : float2(0.0F);
        case shader_transition_displacement_sampled:
            return sources.field(uv).xy;
        }
    };
    const auto displaced = [&] {
        const float2 requested = rotation(fade.angle) * metal::clamp(vector(), -1.0F, 1.0F) * fade.reach / location.extent;
        return displaced_pair(sources, uv, requested * pair_edge_envelope(uv, requested), progress, progress);
    };
    return fade.reach > 0.0F ? displaced() : pair_mix(sources, uv, uv, progress);
}

template <typename Sources, typename Path>
static inline auto pair_exposure(const shader_transition_shutter shutter, const Pair_location location, const float progress, const Sources sources, const Path path) -> float4 {
    const auto sample = [&](const float time) {
        const float4 uv = path(time);
        return pair_mix(sources, uv.xy, uv.zw, progress);
    };
    const auto integrate = [&] {
        const uint taps = metal::max(shutter.taps, 1U);
        const float phase = unit_draws(pcg(uint3(uint2(metal::floor(location.uv * location.extent)), shutter.seed))).x;
        const float taper = metal::saturate(shutter.taper);
        const float edge = 1.0F - taper;
        const float mass = 1.0F - 0.5F * taper;
        return fold(0U, taps, 1U, float4(0.0F), [&](const uint index, const float4 sum) {
            const float share = (float(index) + phase) / float(taps);
            const auto tapered = [&] {
                const float tail = mass * metal::min(share, 1.0F - share);
                const float time = safe_div(2.0F * tail, edge + metal::sqrt(metal::fma(4.0F * taper, tail, edge * edge)));
                return share < 0.5F ? time : 1.0F - time;
            };
            return sum + sample(metal::mix(shutter.interval.x, shutter.interval.y, taper > 0.0F ? tapered() : share));
        }) / float(taps);
    };
    return shutter.interval.x == shutter.interval.y ? sample(shutter.interval.x) : integrate();
}

template <typename Sources>
static inline auto paired(const shader_cross_zoom zoom, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const float2 delta = location.uv - zoom.center;
    const float2 middle = zoom.center + delta * zoom.scale;
    const auto path = [&](const float phase) {
        const float2 shift = delta * phase;
        return float4(middle + shift, middle - shift);
    };
    return metal::any(delta != 0.0F) ? pair_exposure(zoom.shutter, location, progress, sources, path) : pair_mix(sources, middle, middle, progress);
}

template <typename Sources>
static inline auto paired(const shader_whip_pan pan, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const float2 travel = bearing(pan.angle) * pan.distance / location.extent;
    const auto path = [&](const float phase) {
        const float2 point = location.uv + travel * (progress + phase);
        const float4 uv = float4(point, point - travel);
        return 1.0F - metal::abs(2.0F * metal::fract(uv * 0.5F) - 1.0F);
    };
    return pan.distance != 0.0F ? pair_exposure(pan.shutter, location, progress, sources, path) : pair_mix(sources, location.uv, location.uv, progress);
}

template <typename Sources>
static inline auto paired(const shader_genie_warp warp, const Pair_location at, const float p, const Sources sources) -> float4 {
    const float lift = p * warp.lift;
    const auto profile = [&](const float along) -> Funnel_section {
        const float curve = metal::smoothstep(0.0F, 1.0F, along);
        const float share = p * metal::smoothstep(0.0F, 1.0F, curve);
        return {metal::mix(0.5F, warp.target, share), 1.0F - warp.pinch * share};
    };
    const float2 across = metal::abs(warp.flow.yx);
    const float2 extent(metal::dot(at.extent, across), metal::dot(at.extent, metal::abs(warp.flow)));
    const Funnel_sample source = funnel_source(float2(metal::dot(at.uv, across), 0.5F + metal::dot(at.uv - 0.5F, warp.flow)), float2(lift, 1.0F), 0.5F, profile);
    const float2 inset = metal::min(source.point, 1.0F - source.point) * source.scale * extent;
    const float2 uv = 0.5F + across * (source.point.x - 0.5F) + warp.flow * (source.point.y - 0.5F);
    const float edge = metal::min(inset.x, inset.y);
    const float outside = 1.0F - metal::smoothstep(-1.0F, 1.5F, edge);
    return pair_mix(sources, metal::saturate(uv), at.uv, metal::max(outside, metal::smoothstep(warp.lift, 1.0F, p)));
}

template <typename Sources>
static inline auto paired(const shader_swirl swirl, const Pair_location at, const float p, const Sources sources) -> float4 {
    const float2 point = (at.uv - swirl.center) * at.extent;
    const float radius = swirl.radius * metal::min(at.extent.x, at.extent.y);
    const float factor = 1.0F - safe_div(metal::length(point), radius, 1.0F);
    const float angle = factor > 0.0F ? swirl.angle * metal::fast::powr(factor, swirl.falloff) : 0.0F;
    const auto rotated = [&](const float weight) { return swirl.center + rotation(angle * weight) * point / at.extent; };
    return angle == 0.0F ? pair_mix(sources, at.uv, at.uv, p) : pair_mix(sources, rotated(p), rotated(p - 1.0F), p);
}

template <typename Sources>
static inline auto paired(const shader_pixelate pixel, const Pair_location at, const float p, const Sources sources) -> float4 {
    const float2 uv = pixel.block > 0.0F ? (metal::floor(at.uv * at.extent / pixel.block) + 0.5F) * pixel.block / at.extent : at.uv;
    return pair_mix(sources, uv, uv, p);
}

#endif
