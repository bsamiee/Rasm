#pragma once

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/camera.h"
#include "graphics/shading/color/blending.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Sample_region {
    int32_t left;
    int32_t top;
    int32_t right;
    int32_t bottom;
} Sample_region;

typedef struct Light_weights {
    packed_float3 rgb MEANING("Shares of red, green and blue in light, which follow the primaries the picture is stored in");

#ifdef __METAL_VERSION__
    auto shares() const -> float3 { return float3(rgb); }

    auto operator()(const float3 color) const -> float { return metal::dot(color, float3(rgb)); }

    auto operator()(const float4 color) const -> float { return (*this)(unpremultiply(color).rgb); }

    auto stops(float4 color) const -> float;
#endif
} Light_weights;

static_assert(sizeof(Sample_region) == 16U && alignof(Sample_region) == 4U);
static_assert(sizeof(Light_weights) == 12U && alignof(Light_weights) == 4U);

typedef enum __attribute__((enum_extensibility(closed))) imaging_measure : uint32_t {
    imaging_measure_light MEANING("Light by the shares of its channels, or the place of a stored point along an axis given as those shares"),
    imaging_measure_red MEANING("First channel, as a matte or a drawn stroke holds its value"),
    imaging_measure_green,
    imaging_measure_blue,
    imaging_measure_peak MEANING("Greatest channel"),
    imaging_measure_least MEANING("Least channel"),
    imaging_measure_spread MEANING("Greatest channel less the least"),
    imaging_measure_power MEANING("Root mean square of the channels"),
    imaging_measure_coverage MEANING("Alpha"),
    imaging_measure_hue MEANING("Place on the hexagon of red, green and blue in turns, 0 at magenta and 1/6 at red. A gray has none"),
    imaging_measure_saturation MEANING("Distance of the least channel below the greatest, as a share of the greatest"),
    imaging_measure_colorfulness MEANING("Distance of the three channels from light, summed"),
    imaging_measure_relative_colorfulness MEANING("That distance against the light it lies in"),
    imaging_measure_perceived_lightness MEANING("Oklab lightness"),
    imaging_measure_perceived_chroma MEANING("Oklab chroma"),
    imaging_measure_perceived_hue MEANING("Oklab hue in turns, which stays itself as chroma rises. A gray has none"),
    imaging_measure_facing MEANING("Cosine between a stored normal and an axis given as the shares of the channels"),
    imaging_measure_distance MEANING("First channel as a distance, which the background does not have")
} imaging_measure;

typedef struct imaging_measures {
    imaging_measure x MEANING("Measure in the first lane");
    imaging_measure y;
    imaging_measure z;
    imaging_measure w;
} imaging_measures;

static_assert(sizeof(imaging_measures) == 16U && alignof(imaging_measures) == 4U);

#ifdef __METAL_VERSION__

struct Pixel_bounds {
    uint2 first;
    uint2 end;

    static auto of(const Sample_region region, const uint2 extent, const int2 origin = int2(0)) -> Pixel_bounds {
        const int4 stated(region.left, region.top, region.right, region.bottom);
        const auto inside = [&](const int2 corner) { return metal::min(uint2(metal::max(corner - origin, int2(0))), extent); };
        const uint2 start = inside(stated.xy);
        return metal::all(stated == 0) ? Pixel_bounds{uint2(0U), extent} : Pixel_bounds{start, metal::max(inside(stated.zw), start)};
    }

    auto size() const -> uint2 { return end - first; }

    auto holds(const uint2 at) const -> bool { return metal::all(at >= first && at < end); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename T>
static inline auto light_stops(const T light) -> T {
    constexpr float least_half = 0x1p-24F;
    return metal::log2(metal::max(light, least_half));
}

inline auto Light_weights::stops(const float4 color) const -> float { return light_stops((*this)(color)); }

// --- [COLOR]

static inline auto straight_color(const float4 texel, const metal_pixel_alpha alpha) -> float4 {
    switch (alpha) {
    case metal_pixel_alpha_premultiplied:
        return unpremultiply(texel);
    case metal_pixel_alpha_straight:
        return texel;
    case metal_pixel_alpha_opaque:
        return float4(texel.rgb, 1.0F);
    }
}

// --- [HUE]

static inline auto channel_order(const float3 color) -> uint3 {
    const float3 value = metal::select(color, float3(-INFINITY), metal::isnan(color));
    const float high = metal::max3(value.r, value.g, value.b);
    const float low = metal::min3(value.r, value.g, value.b);
    const uint first = value.r == high ? 0U : uint(value.g != high) + 1U;
    const uint last = value.b == low ? 2U : uint(value.g == low);
    return uint3(first, 3U - first - last, last);
}

inline auto hexcone_hue(const float3 rgb) -> float {
    const uint3 order = channel_order(rgb);
    const uint peak = order.x;
    const float low = rgb[order.z], high = rgb[peak];
    const float3 value = linearstep(float3(low), float3(high), rgb);
    return high > low ? metal::fract((1.0F + 2.0F * float(peak) + (value.gbr - value.brg)[peak]) / 6.0F) : 0.0F;
}

static inline auto circular(const imaging_measure measure) -> bool { return measure == imaging_measure_hue || measure == imaging_measure_perceived_hue; }

// --- [COLORFULNESS]

static inline auto colorfulness(const float3 chroma) -> float {
    const float3 magnitude = metal::abs(chroma);
    return magnitude.r + magnitude.g + magnitude.b;
}

struct Relative_colorfulness {
    static constexpr constant float knee = 0.15F;
    static constexpr constant float low_gain = 5.0F;
    static constexpr constant float chroma_floor = 0.07F;
    static constexpr constant float least_divisor = 1e-6F;

    static auto brightness(const float luma) -> float { return metal::saturate((luma - 0.001F) / 0.009F); }

    static auto of(const float3 rgb, const float luma) -> float {
        const float distance = colorfulness(rgb - luma);
        const float bright = distance / metal::max(least_divisor + chroma_floor * distance, knee + rgb.r + rgb.g + rgb.b);
        return metal::mix(distance * low_gain, bright, brightness(luma));
    }
};

// --- [MEASURES]

static inline auto measured(const imaging_measure measure, const Light_weights light, const float4 color) -> float {
    constexpr float least_chroma = 1e-4F;
    const float3 rgb = color.rgb;
    const float2 range = channel_range(rgb);
    switch (measure) {
    case imaging_measure_light:
        return light(rgb);
    case imaging_measure_red:
        return rgb.r;
    case imaging_measure_green:
        return rgb.g;
    case imaging_measure_blue:
        return rgb.b;
    case imaging_measure_peak:
        return range.y;
    case imaging_measure_least:
        return range.x;
    case imaging_measure_spread:
        return range.y - range.x;
    case imaging_measure_power:
        return metal::length(rgb) * metal::rsqrt(3.0F);
    case imaging_measure_coverage:
        return color.a;
    case imaging_measure_hue:
        return present(hexcone_hue(rgb), range.y > range.x);
    case imaging_measure_saturation:
        return range.y > 0.0F ? 1.0F - metal::max(range.x, 0.0F) / range.y : 0.0F;
    case imaging_measure_colorfulness:
        return colorfulness(rgb - light(rgb));
    case imaging_measure_relative_colorfulness:
        return Relative_colorfulness::of(rgb, light(rgb));
    case imaging_measure_perceived_lightness:
        return rgb_to_oklab(rgb).x;
    case imaging_measure_perceived_chroma:
        return metal::length(rgb_to_oklab(rgb).yz);
    case imaging_measure_perceived_hue: {
        const float2 plane = rgb_to_oklab(rgb).yz;
        return present(metal::precise::atan2(plane.y, plane.x) / math_tau, metal::length(plane) > least_chroma);
    }
    case imaging_measure_facing:
        return present(light(safe_normalize(rgb)), metal::any(rgb != 0.0F));
    case imaging_measure_distance:
        return present(rgb.r, is_surface(rgb.r));
    }
}

static inline auto measured(const imaging_measures measures, const Light_weights light, const float4 color) -> float4 {
    return float4(measured(measures.x, light, color), measured(measures.y, light, color), measured(measures.z, light, color), measured(measures.w, light, color));
}

#endif
