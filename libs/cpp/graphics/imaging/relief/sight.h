#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/light/sources.h"
#include "graphics/shading/numerics/iteration.h"
#include "sky_view.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Relief_read {
    float gap;
    float at;
    uint level;
};

struct Relief_profile {
    metal::float2x3 axes MEANING("Texels crossed by one meter in the tangent plane, as two covectors");
    float3 normal;
    float pixel MEANING("Width of the footprint in texels");
    float height;
    float highest;

    template <typename Sample>
    auto horizon(float3 along, float reach, const Sample& sample) const -> float;

    template <typename Sample>
    auto passed(const graphics::shading::Light& light, float3 point, const Sample& sample) const -> float;

    template <uint Most, typename Source, typename Height>
    auto transmission(Steps<Most> lamps, float3 point, const Source& source, const Height& sample) const -> metal::array<float, Most>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [INTERSECTION]

static inline auto gap_left(const Relief_read read) -> float { return read.gap; }

MEANING("First crossing of a height field. A step can stay in place to descend a range pyramid before walking on") template <uint Halvings = 12U, uint Most, typename Next, typename Gap>
static inline auto relief_contact(const Steps<Most> steps, const float from, const float end, const uint level, const Next next, const Gap gap) -> Crossing<Relief_read> {
    const auto measured = [&](const float distance, const Relief_read held) {
        return metal::abs(distance - held.at) > 0.0F ? gap(distance, held) : Relief_read{held.gap, distance, metal::subsat(held.level, 1U)};
    };
    return first_crossing<Halvings>(steps, Crossing<Relief_read>{from, from, {0.0F, from, level}}, next, measured, [&](const Crossing<Relief_read> held) { return held.at < end; });
}

template <typename Height>
static inline auto relief_mean(const Height& height, const float2 offset, const float width) -> float {
    const float radius = 0.25F * metal::fdim(width, 1.0F);
    const float2 side(radius, -radius);
    const auto averaged = [&] { return 0.25F * (height(offset + radius) + height(offset - radius) + height(offset + side) + height(offset - side)); };
    return radius > 0.0F ? averaged() : height(offset);
}

template <typename Height>
static inline auto relief_offset(const float2 drift, const float2 heights, const float pixel, const Height& height) -> float2 {
    const float distance = heights.y - heights.x;
    const Steps<imaging_relief_steps> steps(metal::max(1.0F, metal::ceil(distance * metal::length(drift) / metal::max(pixel, 1.0F))));
    const auto next = [&](const uint index, const Crossing<Relief_read>&) { return distance * (float(index + 1U) / float(steps.count)); };
    const auto gap = [&](const float at, const Relief_read&) {
        const float level = heights.y - at;
        return Relief_read{level - relief_mean(height, drift * level, pixel), at, 0U};
    };
    const auto found = relief_contact(steps, 0.0F, distance, 0U, next, gap);
    return drift * (heights.y - found.at);
}

// --- [LIGHT]

template <typename Sample>
inline auto Relief_profile::horizon(const float3 along, const float reach, const Sample& sample) const -> float {
    const float2 direction = along * axes;
    const float density = metal::length(direction);
    const float first = metal::max(1.0F, pixel);
    const float span = metal::min(float(imaging_relief_side), reach * density) / first;
    const float octaves = metal::log2(metal::max(span, 1.0F));
    const Steps<imaging_relief_steps> steps(span > 0.0F ? metal::ceil(octaves) + 1.0F : 0.0F);
    const float pace = octaves / float(metal::max(steps.count, 2U) - 1U);
    const auto way = [&](const float step) { return float2(first * metal::saturate(span) * metal::exp2(step * pace), step * pace - 1.0F); };
    const auto rise = [&](const float distance, const float level) {
        const float meters = safe_div(distance, density);
        const float above = relief_mean(sample, direction * meters, first * metal::exp2(level)) - height;
        return safe_div(above, meters) * metal::saturate(span);
    };
    return steepest_rise(steps, 0.0F, way, rise);
}

template <typename Sample>
inline auto Relief_profile::passed(const graphics::shading::Light& light, const float3 point, const Sample& sample) const -> float {
    const auto face = light.seen_from(point);
    const float up = metal::dot(normal, face.middle);
    const float3 side = face.middle - up * normal;
    const float run = metal::length(side);
    const auto shadow = [&] {
        const float3 along = side / run;
        const float3 across = safe_normalize(run * normal - up * along);
        const float2 projected(metal::dot(across, face.across), metal::dot(across, face.up));
        const float radius = light.round() ? metal::length(projected) : metal::dot(metal::abs(projected), float2(1.0F));
        const float bottom = up - radius;
        const float reach = bottom > 0.0F ? (highest - height) * (run + radius) / bottom : INFINITY;
        const float slope = horizon(along, light.distant() ? reach : metal::min(reach, run), sample);
        const float distance = (up - slope * run) * metal::rsqrt(1.0F + slope * slope);
        const float footprint = safe_div(pixel, metal::length(along * axes));
        const float blur = metal::max(radius, metal::max(FLT_EPSILON, 0.5F * footprint * safe_div(up, reach)));
        return safe_div(metal::smoothstep(-blur, blur, distance), metal::smoothstep(-blur, blur, up), 1.0F);
    };
    return highest > height && run > 0.0F && up > 0.0F ? shadow() : 1.0F;
}

template <uint Most, typename Source, typename Height>
inline auto Relief_profile::transmission(const Steps<Most> lamps, const float3 point, const Source& source, const Height& sample) const -> metal::array<float, Most> {
    metal::array<float, Most> shares{};
    each(lamps, [&](const uint index) { shares[index] = passed(source(index), point, sample); });
    return shares;
}

#endif
