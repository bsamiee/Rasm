#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/light/transport.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_sky_most_samples = 256 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(light) shader_sky_medium {
    simd_float3 ground PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light the ground sends back");
    simd_float3 rayleigh PARAMETER(parameter_unit_per_meter, 0.0F, INFINITY, "Light the air scatters along a meter at sea level. 5.8e-6, 13.6e-6 and 33.1e-6 on Earth");
    simd_float3 ozone PARAMETER(parameter_unit_per_meter, 0.0F, INFINITY, "Light ozone takes along a meter where it is densest");
    simd_float2 scale_heights PARAMETER(parameter_unit_meter, 1.0F, INFINITY, "Rise that divides air and haze by e. 8000 and 1200 on Earth");
    simd_float2 ozone_layer PARAMETER(parameter_unit_meter, 1.0F, INFINITY, "Height of the densest ozone, and the distance over which it ends");
    simd_float2 aerosol PARAMETER(parameter_unit_per_meter, 0.0F, INFINITY, "Light haze scatters and light it removes along a meter at sea level");
    float planet_radius PARAMETER(parameter_unit_meter, 1.0F, INFINITY, "Distance from the center to sea level. 6.36e6 on Earth");
    float atmosphere_height PARAMETER(parameter_unit_meter, 1.0F, INFINITY, "Height where the air ends") USUAL(60000.0F, 100000.0F);
    float aerosol_asymmetry PARAMETER(parameter_unit_one, -0.99F, 0.99F, "Lean of light scattered by haze") USUAL(0.7F, 0.9F);
} shader_sky_medium;

typedef struct SUBJECT(light) shader_sky_air {
    shader_sky_medium medium;
    simd_float3 irradiance PARAMETER(parameter_unit_watt_per_square_meter, 0.0F, INFINITY, "Light of the sun above the air");
    simd_float3 sun MEANING("Unit direction toward the sun, y up");
    float altitude PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Height of the eye above sea level");
    float solar_radius PARAMETER(parameter_unit_radian, 0.0F, 0.8F, "Half the angle the sun covers. 0.00465 from Earth");
    uint32_t samples PARAMETER(parameter_unit_one, 1, shader_sky_most_samples, "Steps along a ray through the air") USUAL(16, 48);
} shader_sky_air;

typedef struct shader_clear_sky {
    simd_float3 sun;
    simd_float3 solar_radiance;
    shading_camera_pose camera MEANING("Pixels of the picture looking out with y up");
    float exposure;
    shading_color_encoding encoding;
    float solar_radius;
    float limb_darkening;
    float observer_radius;
    float output_limit;
} shader_clear_sky;

static_assert(sizeof(shader_sky_medium) == 96U && alignof(shader_sky_medium) == 16U);
static_assert(sizeof(shader_sky_air) == 144U && alignof(shader_sky_air) == 16U);
static_assert(sizeof(shader_clear_sky) == 192U && alignof(shader_clear_sky) == 16U);

#ifdef __METAL_VERSION__
struct Air_sample {
    float3 rayleigh;
    float aerosol;
    float3 absorption;

    auto medium() const -> shading::Medium<> { return {absorption, rayleigh + aerosol, float3(0.0F)}; }
};

static inline auto tangent_length(const float radius, const float boundary) -> float { return metal::precise::sqrt(metal::max(0.0F, shading::difference_of_squares(radius, boundary))); }

struct Transmittance_mapping {
    float ground;
    float ceiling;
    float horizon;

    static auto covering(const shader_sky_medium medium) -> Transmittance_mapping {
        const float ceiling = medium.planet_radius + medium.atmosphere_height;
        return {medium.planet_radius, ceiling, metal::precise::sqrt(medium.atmosphere_height * (medium.planet_radius + ceiling))};
    }

    auto path(const float2 uv) const -> float3 {
        const float rho = uv.y * horizon;
        const float radius = metal::precise::sqrt(ground * ground + rho * rho);
        const float distance = metal::mix(metal::max(0.0F, ceiling - radius), rho + horizon, uv.x);
        const float projection = distance > 0.0F ? (shading::difference_of_squares(ceiling, radius) - distance * distance) / (2.0F * distance) : radius;
        return float3(radius, metal::clamp(projection, -radius, radius), distance);
    }

    auto depth(const float radius, const float projection, const metal::texture2d<float> stored) const -> float3 {
        const auto [first, last] = shading::sphere_interval(radius, projection, ceiling);
        const float distance = shading::Ray_interval{metal::max(0.0F, first), last}.length();
        const float height = metal::min(radius, ceiling);
        const float rho = tangent_length(height, ground);
        const float nearest = ceiling - height;
        return table_sample(stored, float2((distance - nearest) / (rho + horizon - nearest), rho / horizon));
    }

    static auto table_sample(const metal::texture2d<float> table, const float2 uv) -> float3 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const float2 extent(table.get_width(), table.get_height());
        return table.sample(linear, (metal::saturate(uv) * (extent - 1.0F) + 0.5F) / extent).rgb;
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

// --- [AIR]

static inline auto air_sample(const float altitude, const shader_sky_medium medium) -> Air_sample {
    const float height = metal::max(0.0F, altitude);
    const float2 density = metal::fast::exp(-height / medium.scale_heights);
    const float ozone = metal::saturate(1.0F - metal::abs(height - medium.ozone_layer.x) / medium.ozone_layer.y);
    return {density.x * medium.rayleigh, density.y * medium.aerosol.x, density.y * (medium.aerosol.y - medium.aerosol.x) + ozone * medium.ozone};
}

static inline auto altitude_along(const float start, const float projection, const float distance, const float ground) -> float {
    const float squared = metal::fma(distance, 2.0F * projection + distance, shading::difference_of_squares(start, ground));
    return squared / (metal::precise::sqrt(metal::max(0.0F, ground * ground + squared)) + ground);
}

static inline auto air_path(const float projection, const shading::Ray_interval crossed) -> shading::Ray_path {
    return {.near = crossed, .focus = safe_div(metal::clamp(-projection, crossed.first, crossed.last) - crossed.first, crossed.length())};
}

template <typename Direct, typename Diffuse>
[[gnu::always_inline]] static inline auto sky_radiance(
    const float3 origin, const float3 ray, const float farthest, const float3 sun, const shader_sky_medium medium, const uint samples, const float2 phases, const Direct direct, const Diffuse diffuse)
    -> shading::Transported<> {
    const float radius = metal::precise::length(origin);
    const float projection = metal::dot(origin, ray);
    const float ground = ground_distance(radius, projection, medium.planet_radius);
    const shading::Ray_interval shell = shading::sphere_interval(radius, projection, medium.planet_radius + medium.atmosphere_height);
    const auto air = [&](const float place) { return air_sample(altitude_along(radius, projection, place, medium.planet_radius), medium); };
    const auto source = [&](const auto, const auto segment) {
        const Air_sample here = air(segment.place);
        const float3 point = origin + ray * segment.place;
        return (direct(point) * (here.rayleigh * phases.x + here.aerosol * phases.y) + diffuse(point) * here.medium().scattering) * segment.attenuated();
    };
    const auto path = air_path(projection, {metal::max(0.0F, shell.first), metal::min3(shell.last, ground, farthest)});
    const metal_march_parameters march{Steps<shader_sky_most_samples>(samples).count, 0U, 2.0F, 0.0F};
    const auto seen = shading::transported(path, march, float2(0.5F), [&](const float place, const float) { return air(place).medium(); }, source);
    const auto reflected = [&] {
        const float3 normal = safe_normalize(origin + ray * ground);
        const float3 point = normal * medium.planet_radius;
        return seen.then({medium.ground * (direct(point) * (M_1_PI_F * metal::saturate(metal::dot(normal, sun))) + diffuse(point)), float3(0.0F), float2(0.0F)});
    };
    return ground <= metal::min(shell.last, farthest) ? reflected() : seen;
}

// --- [LOOKUPS]

[[gnu::always_inline]] static inline auto solar_transport(const float3 point, const float3 sun, const shader_sky_medium medium, const metal::texture2d<float> depth, const float radius = 0.0F)
    -> float3 {
    const Transmittance_mapping mapping = Transmittance_mapping::covering(medium);
    const float distance = metal::precise::length(point);
    const float projection = metal::dot(point, sun);
    const float clearance = (projection + tangent_length(distance, mapping.ground)) / metal::max(mapping.ground * metal::fast::sin(radius), FLT_EPSILON);
    const float visible = metal::saturate(0.5F + M_2_PI_F * disc_integral(metal::clamp(clearance, -1.0F, 1.0F)));
    return clearance > -1.0F ? visible * metal::fast::exp(-mapping.depth(distance, projection, depth)) : float3(0.0F);
}

struct Atmosphere {
    shader_sky_air air;
    metal::texture2d<float> depth;
    metal::texture2d<float> scattered;

    auto direct(const float3 point, const float3 sun) const -> float3 { return solar_transport(point, sun, air.medium, depth, air.solar_radius); }

    auto diffuse(const float3 point, const float3 sun) const -> float3 {
        const float radius = metal::precise::length(point);
        const float cosine = metal::dot(point, sun) / radius;
        const float height = metal::saturate((radius - air.medium.planet_radius) / air.medium.atmosphere_height);
        return Transmittance_mapping::table_sample(scattered, float2(0.5F + 0.5F * metal::copysign(metal::fast::sqrt(metal::abs(cosine)), cosine), metal::fast::sqrt(height)));
    }

    template <typename Open>
    auto between(const float3 origin, const float3 ray, const float farthest, const uint samples, const Open open) const -> shading::Transported<> {
        const float3 sun = air.sun;
        const float cosine = metal::dot(ray, sun);
        const float2 phases(shading::draine(cosine, {0.0F, 1.0F}), shading::draine(cosine, {air.medium.aerosol_asymmetry, 0.0F}));
        const auto sunlit = [&](const float3 point) { return direct(point, sun) * open(point); };
        const auto skylit = [&](const float3 point) { return diffuse(point, sun); };
        const shading::Transported<> seen = sky_radiance(origin, ray, farthest, sun, air.medium, samples, phases, sunlit, skylit);
        return {seen.radiance * air.irradiance, seen.transmission, seen.moments};
    }

    auto transmission(const float3 start, const float3 end, const float3 ray) const -> float3 {
        const Transmittance_mapping mapping = Transmittance_mapping::covering(air.medium);
        const float heading = metal::isinf(ground_distance(metal::precise::length(start), metal::dot(start, ray), mapping.ground)) ? 1.0F : -1.0F;
        const auto beyond = [&](const float3 point) { return mapping.depth(metal::precise::length(point), heading * metal::dot(point, ray), depth); };
        return metal::fast::exp(-metal::max(0.0F, (beyond(start) - beyond(end)) * heading));
    }
};
#endif
