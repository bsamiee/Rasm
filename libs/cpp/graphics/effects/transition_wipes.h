#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/blend.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "image_pair.h"
#include "transitions.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto feathered(const float distance, const float feather) -> float { return feather > 0.0F ? metal::smoothstep(-feather, feather, distance) : float(distance >= 0.0F); }

static inline auto revealed(const float progress, const float feather, const float order) -> float { return feathered(metal::mix(-feather, 1.0F + feather, progress) - order, feather); }

static inline auto turn_order(const float2 point, const float start, const float direction, const float span) -> float {
    return metal::all(point == 0.0F) ? 0.0F : metal::fract(direction * (metal::precise::atan2(point.y, point.x) - start) / math_tau) * math_tau / span;
}

template <typename Read>
static inline auto refracted(const Read read, const float2 uv, const float2 shift) -> float4 {
    const auto bent = [&] {
        const float4 moved = read(uv + shift);
        return moved * metal::min(1.0F, safe_div(read(uv).a, moved.a));
    };
    return metal::any(shift != 0.0F) ? bent() : read(uv);
}

template <typename Sources>
static inline auto refracted_pair(const Sources sources, const float2 uv, const float2 shift, const float weight) -> float4 {
    const auto from = [&] { return refracted([&](const float2 at) { return sources.from(at); }, uv, shift); };
    const auto to = [&] { return refracted([&](const float2 at) { return sources.to(at); }, uv, -shift); };
    return weight <= 0.0F ? from() : weight >= 1.0F ? to() : metal::mix(from(), to(), weight);
}

static inline auto flow_order(const float2 uv, const float2 flow) -> float { return 0.5F + metal::dot(uv - 0.5F, flow); }

template <typename Sources>
static inline auto pair_map(const shader_transition_map map, const float2 uv, const float2 extent, const Sources sources) -> float {
    const auto along = [&] {
        const float2 direction = bearing(map.angle);
        return 0.5F + metal::dot((uv - 0.5F) * extent, direction) / metal::dot(extent, metal::abs(direction));
    };
    const auto radial = [&] {
        const float2 farthest = metal::max(metal::abs(map.origin), metal::abs(1.0F - map.origin)) * extent;
        return metal::length((uv - map.origin) * extent) / metal::length(farthest);
    };
    const auto slats = [&] {
        const float slat = along() * map.frequency;
        const float place = metal::floor(slat) / metal::max(map.frequency - 1.0F, 1.0F);
        return (metal::fract(slat) + map.influence * place) / (1.0F + map.influence);
    };
    const auto value = [&]() -> float {
        switch (map.kind) {
        case shader_transition_map_kind_direction:
            return along();
        case shader_transition_map_kind_radial:
            return radial();
        case shader_transition_map_kind_clock:
            return turn_order((uv - map.origin) * extent, map.angle, 1.0F, map.frequency);
        case shader_transition_map_kind_blinds:
            return slats();
        case shader_transition_map_kind_grid:
            return metal::length(2.0F * metal::fract(uv * extent * map.frequency / metal::min(extent.x, extent.y)) - 1.0F) * M_SQRT1_2_F;
        case shader_transition_map_kind_noise:
            return 0.5F + 0.5F * gradient_noise(uv * map.frequency, map.seed);
        case shader_transition_map_kind_coverage:
            return map.influence <= 0.0F ? along() : map.influence >= 1.0F ? sources.coverage(map.coverage, uv) : metal::mix(along(), sources.coverage(map.coverage, uv), map.influence);
        case shader_transition_map_kind_sampled:
            return sources.field(uv).x;
        }
    };
    return metal::saturate(value());
}

template <typename Sources>
static inline auto paired(const shader_map_wipe wipe, const Pair_location location, const float progress, const Sources sources) -> float4 {
    const float value = pair_map(wipe.map, location.uv, location.extent, sources);
    const float span = metal::max(wipe.softness, wipe.edge);
    const float lead = metal::mix(-span, 1.0F + span, progress);
    const float d = lead - (wipe.inverted == 0U ? value : 1.0F - value);
    const float rim = wipe.edge > 0.0F ? 1.0F - metal::smoothstep(0.0F, wipe.edge, metal::abs(d)) : 0.0F;
    const float2 bend = wipe.refraction > 0.0F && rim > 0.0F ? bearing(wipe.map.angle) * (rim * wipe.refraction) / location.extent : float2(0.0F);
    const float4 image = refracted_pair(sources, location.uv, bend, feathered(d, wipe.softness));
    const auto band = [&] {
        const float u = metal::saturate(0.5F + d / (2.0F * wipe.edge));
        const float core = metal::fast::exp(-6.0F * (u - 0.5F) * (u - 0.5F));
        const float4 edge_color = metal::mix(wipe.trailing, wipe.leading, u);
        const float4 ember = wipe.refraction > 0.0F ? edge_color : float4(edge_color.rgb + wipe.leading.rgb * (0.9F * core), edge_color.a);
        return premultiply(ember, rim);
    };
    return rim > 0.0F ? blend_normal_premul(image, band()) : image;
}

template <typename Sources>
static inline auto paired(const shader_liquid_wipe wipe, const Pair_location at, const float p, const Sources sources) -> float4 {
    const float2 uv = metal::select(at.uv, 1.0F - at.uv, wipe.flow < 0.0F);
    const float2 weights = metal::abs(wipe.flow);
    const float swell = metal::sinpi(p);
    const float wave = wipe.amplitude * swell * metal::clamp(gradient_noise(uv * wipe.frequency, wipe.seed), -1.0F, 1.0F);
    const float distance = metal::dot(uv, weights) + wave - metal::mix(-wipe.feather, weights.x + weights.y + wipe.feather, p);
    const float normalized = distance / metal::max(wipe.band, FLT_EPSILON);
    const float bend = wipe.reach * metal::fast::exp(-normalized * normalized) * swell;
    const float2 shift = bend > 0x1p-8F ? wipe.flow * bend / at.extent : float2(0.0F);
    const float4 image = refracted_pair(sources, at.uv, shift, feathered(-distance, wipe.feather));
    const float depth = -distance / metal::max(wipe.highlight_width, FLT_EPSILON) - 2.0F;
    const float glint = wipe.highlight.a * image.a * metal::fast::exp(-depth * depth) * metal::min(1.0F, 4.0F * swell);
    return float4(image.rgb + wipe.highlight.rgb * glint, image.a);
}

template <typename Sources>
static inline auto paired(const shader_crosswarp warp, const Pair_location at, const float p, const Sources sources) -> float4 {
    const float along = flow_order(at.uv, warp.flow);
    const float envelope = metal::sinpi(p);
    const float bend = envelope * warp.curvature * metal::dot(at.uv - 0.5F, metal::abs(warp.flow.yx));
    const float feather = metal::max(warp.feather * envelope, warp.pixel);
    const float2 offset = warp.flow * (p - warp.compression * along + bend);
    const float2 from = at.uv - offset * p / (1.0F - warp.compression * p);
    const float2 to = at.uv + offset * (1.0F - p) / (1.0F - warp.compression * (1.0F - p));
    return pair_mix(sources, from, to, revealed(p, feather, along - bend));
}

template <typename Sources>
static inline auto paired(const shader_radial_sweep sweep, const Pair_location at, const float p, const Sources sources) -> float4 {
    const float order = turn_order((at.uv - sweep.center) * at.extent, sweep.start, sweep.direction, sweep.span);
    return pair_mix(sources, at.uv, at.uv, revealed(p, sweep.feather, order));
}

template <typename Sources>
static inline auto paired(const shader_wind_dissolve wind, const Pair_location at, const float p, const Sources sources) -> float4 {
    const float order = metal::mix(flow_order(at.uv, wind.flow), unit_draws(int4(int2(at.uv * at.extent / wind.grain), 0, 0), wind.seed).x, wind.noise);
    const float2 drift = wind.flow * wind.reach / at.extent;
    return displaced_pair(sources, at.uv, drift, p, revealed(p, wind.feather, order));
}

template <typename Sources>
static inline auto paired(const shader_geometric_grid grid, const Pair_location at, const float p, const Sources sources) -> float4 {
    const float2 point = at.uv * at.extent / grid.cell;
    const float2 center = metal::saturate((metal::floor(point) + 0.5F) * grid.cell / at.extent);
    const float delay = pair_map(grid.order, center, at.extent, sources);
    const float local = metal::saturate(p + grid.stagger * (p - delay));
    const float2 cell = metal::powr(2.0F * metal::abs(metal::fract(point) - 0.5F), grid.power);
    const float outline = metal::powr(0.5F * (cell.x + cell.y), 1.0F / grid.power);
    return pair_mix(sources, at.uv, at.uv, revealed(local, grid.feather, grid.inverted != 0U ? outline : 1.0F - outline));
}

template <typename Sources>
static inline auto paired(const shader_fluid_dust dust, const Pair_location at, const float p, const Sources sources) -> float4 {
    const float2 point = at.uv * dust.frequency;
    const float2 stream(gradient_noise(point, dust.seed), gradient_noise(point, branch(dust.seed, 1U)));
    const float2 shift = metal::clamp(stream, -1.0F, 1.0F) * dust.drift / at.extent;
    const float order = metal::mix(flow_order(at.uv, dust.flow), unit_draws(int4(int2(at.uv * at.extent), 0, 0), branch(dust.seed, 2U)).x, dust.noise);
    return displaced_pair(sources, at.uv, shift, p, revealed(p, dust.feather, order));
}

#endif
