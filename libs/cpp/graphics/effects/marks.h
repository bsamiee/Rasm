#pragma once

#ifdef __METAL_VERSION__

#include "../shading/fields.h"
#include "../shading/hash.h"
#include "../shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Mark {
    float distance;
    float width;
    float2 slope;

    template <typename Shape>
    static auto of(const Shape shape, const float2 point) -> Mark {
        const auto at = placed(point).at;
        const auto drawn = shape(at[0], at[1]);
        return {drawn.distance.value, drawn.width, drawn.distance.slope};
    }

    static auto around(const float2 offset, const float radius) -> Mark { return {metal::length(offset) - radius, 2.0F * radius, safe_normalize(offset)}; }

    auto turned(const metal::float2x2 frame) const -> Mark { return {distance, width, frame * slope}; }

    auto grown(const float reach) const -> Mark { return {distance - reach, width + 2.0F * reach, slope}; }

    auto outlined(const float line) const -> Mark { return {metal::abs(distance) - 0.5F * line, line, slope}; }

    auto area(const float2 pixel = float2(1.0F)) const -> float {
        const float2 reach = pixel * (metal::any(slope != 0.0F) ? metal::abs(slope) : float2(0.0F, 1.0F));
        const float level = 0.5F * (reach.x + reach.y) - distance;
        return width > 0.0F ? uniform_cdf(level, reach) - uniform_cdf(level - width, reach) : 0.0F;
    }
};

template <typename Colors>
struct Color_ramp {
    Colors colors;
    uint count;

    auto operator()(const float share) const -> float4 {
        const uint last = metal::subsat(count, 1U);
        const float place = metal::saturate(share) * float(last);
        const uint low = uint(place);
        return metal::mix(float4(colors[low]), float4(colors[metal::min(low + 1U, last)]), metal::fract(place));
    }
};

template <typename Colors>
Color_ramp(Colors, uint) -> Color_ramp<Colors>;

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto quad_corner(const uint corner) -> float2 { return float2(corner & 1U, corner >> 1U); }

template <typename T>
static inline auto repeated_area(const T start, const T length, const float at, const float window) -> T {
    const auto before = [&](const float point) {
        const T along = point - start;
        return metal::floor(along) * length + metal::min(metal::fract(along), length);
    };
    return metal::saturate((before(at + 0.5F * window) - before(at - 0.5F * window)) / window);
}

static inline auto segment_corner(const float2 start, const float2 end, const float reach, const float2 side) -> float2 {
    const float2 heading = safe_normalize(end - start);
    const float2 along = metal::any(heading != 0.0F) ? heading : float2(1.0F, 0.0F);
    return metal::mix(start - reach * along, end + reach * along, side.x) + reach * (2.0F * side.y - 1.0F) * float2(-along.y, along.x);
}

#endif
