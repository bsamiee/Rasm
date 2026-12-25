#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../shading/color.h"
#include "coverage.h"
#ifdef __METAL_VERSION__
#include "../shading/transport.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_weather_maximum_layers = 8, shader_sky_most_samples = 256 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shader_sky_camera {
    simd_float3 direction;
    float spread;
} shader_sky_camera;

typedef struct shader_sky_medium {
    simd_float3 ground;
    simd_float3 rayleigh;
    simd_float3 ozone;
    simd_float2 scale_heights;
    simd_float2 ozone_layer;
    simd_float2 aerosol;
    float planet_radius;
    float atmosphere_height;
    float aerosol_asymmetry;
} shader_sky_medium;

typedef struct shader_sky_air {
    shader_sky_medium medium;
    simd_float3 irradiance;
    simd_float3 sun;
    float altitude;
    float solar_radius;
    uint32_t samples;
} shader_sky_air;

typedef struct shader_clear_sky {
    shader_sky_camera camera;
    simd_float3 sun;
    simd_float3 solar_radiance;
    float exposure;
    metal_display_encoding encoding;
    float solar_radius;
    float limb_darkening;
    float observer_radius;
    float output_limit;
} shader_clear_sky;

typedef struct shader_clouds {
    shader_sky_camera camera;
    simd_float2 base;
    simd_float2 travel;
    float coverage;
    float density;
    float turbulence;
    float reach;
    uint32_t steps;
    uint32_t seed;
    float erosion;
    float jitter;
    uint32_t shadow_steps;
    uint32_t octaves;
    simd_float4 profile;
    float scattering_albedo;
    simd_float3 phase;
} shader_clouds;

typedef struct shader_weather {
    shader_scatter scatter;
    simd_float4 tint;
    simd_float3 camera;
    simd_float3 wind;
    simd_float2 view;
    float shutter;
    float gusts;
    float sway;
    float haze;
    uint32_t layers;
    float gust_rate;
    float trail_cells;
    float tail_width;
    float tail_opacity;
    float head_opacity;
    float trail_falloff;
    float edge_softness;
} shader_weather;

static_assert(sizeof(shader_sky_camera) == 32U && alignof(shader_sky_camera) == 16U);
static_assert(sizeof(shader_sky_medium) == 96U && alignof(shader_sky_medium) == 16U);
static_assert(sizeof(shader_sky_air) == 144U && alignof(shader_sky_air) == 16U);
static_assert(sizeof(shader_clear_sky) == 96U && alignof(shader_clear_sky) == 16U);
static_assert(sizeof(shader_clouds) == 144U && alignof(shader_clouds) == 16U);
static_assert(sizeof(shader_weather) == 608U && alignof(shader_weather) == 16U);

#ifdef __METAL_VERSION__
static inline auto tangent_length(const float radius, const float boundary) -> float { return metal::precise::sqrt(metal::max(0.0F, shading::difference_of_squares(radius, boundary))); }

struct Optical_sample {
    float3 rayleigh;
    float aerosol;
    float3 extinction;
};

struct Optical_chart {
    float ground;
    float ceiling;
    float horizon;

    static auto covering(const shader_sky_medium medium) -> Optical_chart {
        return {medium.planet_radius, medium.planet_radius + medium.atmosphere_height, metal::precise::sqrt(medium.atmosphere_height * (2.0F * medium.planet_radius + medium.atmosphere_height))};
    }

    auto path(const float2 uv) const -> float3 {
        const float rho = uv.y * horizon;
        const float radius = metal::precise::sqrt(ground * ground + rho * rho);
        const float distance = metal::mix(metal::max(0.0F, ceiling - radius), rho + horizon, uv.x);
        const float projection = distance > 0.0F ? (shading::difference_of_squares(ceiling, radius) - distance * distance) / (2.0F * distance) : radius;
        return float3(radius, metal::clamp(projection, -radius, radius), distance);
    }

    auto coordinate(const float radius, const float distance) const -> float2 {
        const float rho = tangent_length(radius, ground);
        const float nearest = ceiling - radius;
        return float2((distance - nearest) / (rho + horizon - nearest), rho / horizon);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [HORIZONS]

static inline auto disc_integral(const float chord) -> float { return 0.5F * (chord * metal::precise::sqrt(1.0F - chord * chord) + metal::asin(chord)); }

static inline auto ground_distance(const float radius, const float projection, const float ground) -> float {
    const shading::Ray_interval entry = shading::sphere_interval(radius, projection, ground);
    return projection < 0.0F && entry.last > 0.0F ? metal::max(0.0F, entry.first) : INFINITY;
}

static inline auto horizon_angle(const float radius, const float ground) -> float { return -metal::precise::atan2(tangent_length(radius, ground), ground); }

static inline auto sky_coordinate(const float3 heading, const float3 sun, const float horizon) -> float2 {
    const float azimuth = metal::acos(metal::clamp(metal::dot(safe_normalize(heading.xz), safe_normalize(sun.xz)), -1.0F, 1.0F)) * M_1_PI_F;
    const float elevation = metal::asin(metal::clamp(heading.y, -1.0F, 1.0F)) - horizon;
    const float span = M_PI_2_F - metal::sign(elevation) * horizon;
    return float2(azimuth, 0.5F + 0.5F * metal::copysign(metal::fast::sqrt(metal::saturate(metal::abs(elevation) / span)), elevation));
}

static inline auto sky_direction(const float2 uv, const float horizon) -> float3 {
    const float relative = 2.0F * uv.y - 1.0F;
    const float span = M_PI_2_F - metal::sign(relative) * horizon;
    const float elevation = horizon + metal::copysign(relative * relative * span, relative);
    const float horizontal = metal::fast::cos(elevation);
    return float3(horizontal * metal::fast::sinpi(uv.x), metal::fast::sin(elevation), horizontal * metal::fast::cospi(uv.x));
}

// --- [AIR]

static inline auto optical_sample(const float altitude, const shader_sky_medium medium) -> Optical_sample {
    const float height = metal::max(0.0F, altitude);
    const float2 density = metal::fast::exp(-height / medium.scale_heights);
    const float ozone = metal::saturate(1.0F - metal::abs(height - medium.ozone_layer.x) / medium.ozone_layer.y);
    const float3 rayleigh = density.x * medium.rayleigh;
    return {rayleigh, density.y * medium.aerosol.x, rayleigh + density.y * medium.aerosol.y + ozone * medium.ozone};
}

static inline auto altitude_along(const float start, const float projection, const float distance, const float ground) -> float {
    const float squared = metal::fma(distance, 2.0F * projection + distance, shading::difference_of_squares(start, ground));
    return squared / (metal::precise::sqrt(metal::max(0.0F, ground * ground + squared)) + ground);
}

template <typename State, typename Sample>
static inline auto integrate_air(const shading::Ray_interval bounds, const float projection, const uint asked, const State identity, const Sample sample) -> State {
    const uint samples = metal::clamp(asked, 2U, uint(shader_sky_most_samples));
    const float length = bounds.length();
    const float closest = metal::clamp(-projection, bounds.first, bounds.last);
    const float share = (closest - bounds.first) / length;
    const uint descending = uint(metal::clamp(metal::round(share * float(samples)), float(share > 0.0F), float(samples - uint(share < 1.0F))));
    const auto edge = [&](const uint index) {
        const bool before = index < descending;
        const float away = before ? float(descending - index) / float(descending) : float(index - descending) / float(metal::max(samples - descending, 1U));
        return closest + ((before ? bounds.first : bounds.last) - closest) * away * away;
    };
    const Steps<shader_sky_most_samples> steps(length > 0.0F && metal::isfinite(length) ? samples : 0U);
    return fold(steps, identity, [&](const uint index, const State state) {
        const float first = edge(index);
        const float last = edge(index + 1U);
        return sample(state, 0.5F * (first + last), last - first);
    });
}

// --- [LOOKUPS]

static inline auto endpoints(const uint2 pixel, const float2 extent) -> float2 { return float2(pixel) / metal::max(extent - 1.0F, 1.0F); }

static inline auto texture_center(const float2 uv, const float2 extent) -> float2 { return (metal::saturate(uv) * (extent - 1.0F) + 0.5F) / extent; }

static inline auto boundary_depth(const float radius, const float projection, const Optical_chart chart, const metal::texture2d<float> depth) -> float3 {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const shading::Ray_interval path = shading::sphere_interval(radius, projection, chart.ceiling);
    const float distance = shading::Ray_interval{metal::max(0.0F, path.first), path.last}.length();
    const float2 extent(depth.get_width(), depth.get_height());
    return depth.sample(linear, texture_center(chart.coordinate(metal::min(radius, chart.ceiling), distance), extent)).rgb;
}

static inline auto solar_transport(const float3 point, const float3 sun, const shader_sky_medium medium, const metal::texture2d<float> depth, const float radius = 0.0F) -> float3 {
    const Optical_chart chart = Optical_chart::covering(medium);
    const float distance = metal::precise::length(point);
    const float projection = metal::dot(point, sun);
    const float clearance = (projection + tangent_length(distance, chart.ground)) / metal::max(chart.ground * metal::fast::sin(radius), FLT_EPSILON);
    const float visible = metal::saturate(0.5F + M_2_PI_F * disc_integral(metal::clamp(clearance, -1.0F, 1.0F)));
    return clearance > -1.0F ? visible * metal::fast::exp(-boundary_depth(distance, projection, chart, depth)) : float3(0.0F);
}

static inline auto air_transmission(const float3 start, const float3 end, const float3 ray, const shader_sky_medium medium, const metal::texture2d<float> depth) -> float3 {
    const Optical_chart chart = Optical_chart::covering(medium);
    const float direction = ground_distance(metal::precise::length(start), metal::dot(start, ray), chart.ground) < INFINITY ? -1.0F : 1.0F;
    const auto beyond = [&](const float3 point) { return boundary_depth(metal::precise::length(point), direction * metal::dot(point, ray), chart, depth); };
    return metal::fast::exp(-metal::max(0.0F, (beyond(start) - beyond(end)) * direction));
}
#endif
