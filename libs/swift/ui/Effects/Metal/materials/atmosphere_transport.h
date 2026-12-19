#pragma once

#include "graphics/effects/background.h"
#include "graphics/shading/primitives.h"

// --- [GEOMETRY] ------------------------------------------------------------------------

struct Ray_interval {
    float first;
    float last;

    auto length() const -> float { return last > first ? last - first : 0.0F; }
};

static inline auto difference_of_squares(const float greater, const float lesser) -> float { return (greater - lesser) * (greater + lesser); }

static inline auto tangent_length(const float radius, const float boundary) -> float { return metal::precise::sqrt(metal::max(0.0F, difference_of_squares(radius, boundary))); }

static inline auto disc_integral(const float chord) -> float { return 0.5F * (chord * metal::precise::sqrt(1.0F - chord * chord) + metal::asin(chord)); }

static inline auto sphere_interval(const float radius, const float projection, const float boundary) -> Ray_interval {
    const float outside = difference_of_squares(radius, boundary);
    const float discriminant = metal::fma(projection, projection, -outside);
    const float delta = metal::precise::sqrt(metal::max(0.0F, discriminant));
    const float farthest = -projection - metal::copysign(delta, projection);
    const float nearest = farthest == 0.0F ? 0.0F : outside / farthest;
    return discriminant >= 0.0F ? Ray_interval{metal::min(farthest, nearest), metal::max(farthest, nearest)} : Ray_interval{INFINITY, -INFINITY};
}

static inline auto ground_distance(const float radius, const float projection, const float ground) -> float {
    const Ray_interval entry = sphere_interval(radius, projection, ground);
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

// --- [TRANSPORT] -----------------------------------------------------------------------

struct Optical_sample {
    float3 rayleigh;
    float aerosol;
    float3 extinction;
};

struct Radiance {
    float3 light;
    float3 transmission;

    auto then(const Radiance next) const -> Radiance { return {light + transmission * next.light, transmission * next.transmission}; }
};

static inline auto optical_sample(const float altitude, const shader_sky_medium medium) -> Optical_sample {
    const float height = metal::max(0.0F, altitude);
    const float2 density = metal::fast::exp(-height / medium.scale_heights);
    const float ozone = metal::saturate(1.0F - metal::abs(height - medium.ozone_layer.x) / medium.ozone_layer.y);
    const float3 rayleigh = density.x * medium.rayleigh;
    return {rayleigh, density.y * medium.aerosol.x, rayleigh + density.y * medium.aerosol.y + ozone * medium.ozone};
}

template <typename T>
static inline auto survival_integral(const T depth, const T transmission) -> T {
    const T shallow = metal::fma(depth, metal::fma(depth, T(1.0F / 6.0F), T(-0.5F)), T(1.0F));
    const T thick = (T(1.0F) - transmission) / metal::max(depth, T(FLT_MIN));
    return metal::select(thick, shallow, depth < T(0.01F));
}

static inline auto rayleigh_phase(const float cosine) -> float { return (3.0F / 16.0F) * M_1_PI_F * (1.0F + cosine * cosine); }

static inline auto anisotropic_phase(const float cosine, const float g) -> float {
    const float d = metal::max(1e-5F, 1.0F + g * g - 2.0F * g * cosine);
    return (1.0F - g * g) * (0.25F * M_1_PI_F) / (d * metal::fast::sqrt(d));
}

static inline auto altitude_along(const float start, const float projection, const float distance, const float ground) -> float {
    const float squared = metal::fma(distance, 2.0F * projection + distance, difference_of_squares(start, ground));
    return squared / (metal::precise::sqrt(metal::max(0.0F, ground * ground + squared)) + ground);
}

template <typename State, typename Sample>
static inline auto integrate_air(const Ray_interval bounds, const float projection, const uint samples, const State identity, const Sample sample) -> State {
    const auto traverse = [&] {
        const float closest = metal::clamp(-projection, bounds.first, bounds.last);
        const float share = (closest - bounds.first) / bounds.length();
        const uint descending = uint(metal::clamp(metal::round(share * float(samples)), float(share > 0.0F), float(samples - uint(share < 1.0F))));
        const auto march = [&](const float bound, const uint count, const bool inward, const State initial) {
            const auto edge = [&](const uint index) {
                const float u = float(inward ? count - index : index) / float(count);
                return closest + (bound - closest) * u * u;
            };
            return fold(0U, count, 1U, initial, [&](const uint index, const State state) {
                const float first = edge(index);
                const float last = edge(index + 1U);
                return sample(state, 0.5F * (first + last), last - first);
            });
        };
        return march(bounds.last, samples - descending, false, march(bounds.first, descending, true, identity));
    };
    return bounds.length() > 0.0F ? traverse() : identity;
}

// --- [LOOKUPS] -------------------------------------------------------------------------

static inline auto endpoints(const uint2 pixel, const float2 extent) -> float2 { return float2(pixel) / metal::max(extent - 1.0F, 1.0F); }

static inline auto texture_center(const float2 uv, const float2 extent) -> float2 { return (metal::saturate(uv) * (extent - 1.0F) + 0.5F) / extent; }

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
        const float projection = distance > 0.0F ? (difference_of_squares(ceiling, radius) - distance * distance) / (2.0F * distance) : radius;
        return float3(radius, metal::clamp(projection, -radius, radius), distance);
    }

    auto coordinate(const float radius, const float distance) const -> float2 {
        const float rho = tangent_length(radius, ground);
        const float nearest = ceiling - radius;
        return float2((distance - nearest) / (rho + horizon - nearest), rho / horizon);
    }
};

static inline auto boundary_depth(const float radius, const float projection, const Optical_chart chart, const metal::texture2d<float> depth) -> float3 {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const Ray_interval path = sphere_interval(radius, projection, chart.ceiling);
    const float distance = Ray_interval{metal::max(0.0F, path.first), path.last}.length();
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
