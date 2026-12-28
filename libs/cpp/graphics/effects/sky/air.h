#pragma once

#include "graphics/shading/light/media.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/numerics/special_functions.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_sky_most_matter = 8, effect_sky_most_bodies = 4, effect_sky_most_samples = 256 };

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [MATTER]

typedef enum __attribute__((enum_extensibility(closed))) effect_sky_profile : uint32_t {
    effect_sky_profile_falling MEANING("Full up to its height, then divided by e for each thickness of rise"),
    effect_sky_profile_layer MEANING("Full at its height and gone a thickness above and below it")
} effect_sky_profile;

typedef struct effect_sky_matter {
    float extinction PARAMETER(parameter_unit_per_meter, 0.0F, INFINITY, "Light lost along a meter at 0.55 um where the matter is densest. 3.912 over the distance at which a dark hill fades")
        USUAL(1.0e-6F, 0.05F);
    float power PARAMETER(parameter_unit_one, -1.0F, 4.0F, "Power of wavelength by which that loss falls. 4 for molecules, 1.3 for haze, 0 for fog");
    packed_float4 spectrum MEANING("Loss at 0.45, 0.51, 0.57 and 0.63 um over that at 0.55. All 0 follows the power");
    packed_float3 color COLOR("Share of the lost light sent on. The rest turns to heat");
    float height PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Height above sea level up to which it is full, or the middle of a layer. Infinite for even matter") USUAL(0.0F, 30000.0F);
    float thickness PARAMETER(parameter_unit_meter, 0.1F, INFINITY, "Rise over which it thins") USUAL(5.0F, 15000.0F);
    effect_sky_profile profile;
    metal_phase_parameters phase MEANING("Directions it scatters into");
} effect_sky_matter;

typedef struct effect_sky_air {
    effect_sky_matter matter[effect_sky_most_matter];
    uint32_t count PARAMETER(parameter_unit_one, 0, effect_sky_most_matter, "Kinds of matter in the air");
    packed_float3 ground COLOR("Share of light the ground sends back");
    packed_float3 glow PARAMETER(parameter_unit_candela_per_square_meter, 0.0F, INFINITY, "Light the ground gives off itself, as a town does") USUAL(0.0F, 10.0F);
    float radius PARAMETER(parameter_unit_meter, 1.0F, INFINITY, "Distance from the middle of the planet to sea level. 6.36e6 on Earth");
    float top PARAMETER(parameter_unit_meter, 1.0F, INFINITY, "Height above which there is no air") USUAL(60000.0F, 100000.0F);
} effect_sky_air;

typedef struct effect_sky_body {
    packed_float3 direction MEANING("Unit direction toward it, y up");
    float angular_radius PARAMETER(parameter_unit_radian, 0.0F, 0.8F, "Half the angle it covers. 0.00465 for the sun and 0.0045 for the moon from Earth");
    packed_float3 light PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light above the air over that of the sun at Earth. 2.4e-6 for a full moon") USUAL(0.0F, 4.0F);
    float limb PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Darkening toward its rim. 0.6 for the sun, 0 for the moon");
} effect_sky_body;

// --- [COEFFICIENTS]

typedef struct effect_sky_coefficients {
    packed_float4 scattering MEANING("Light sent on along a meter where the matter is densest, at 0.45, 0.51, 0.57 and 0.63 um, in 1/m");
    packed_float4 extinction MEANING("Light lost along a meter there");
    float height;
    float thickness;
    effect_sky_profile profile;
    metal_phase_parameters phase;
#ifdef __METAL_VERSION__
    auto density(const float altitude) const constant -> float {
        const float rise = (altitude - height) / thickness;
        return profile == effect_sky_profile_layer ? metal::saturate(1.0F - metal::abs(rise)) : metal::fast::exp(-metal::max(rise, 0.0F));
    }
#endif
} effect_sky_coefficients;

typedef struct effect_sky_medium {
    effect_sky_coefficients matter[effect_sky_most_matter];
    uint32_t count;
    packed_float4 ground MEANING("Share of light the ground sends back at each wavelength");
    packed_float4 glow MEANING("Light the ground gives off itself, in W/(m2 sr um)");
    float radius;
    float top;
    float finest MEANING("Thickness of the thinnest matter, which every march has to resolve");
} effect_sky_medium;

typedef struct effect_sky_source {
    packed_float3 direction;
    float angular_radius;
    packed_float4 irradiance MEANING("Light on a surface facing it above the air, in W/(m2 um)");
    float limb;
} effect_sky_source;

typedef struct effect_sky_sight {
    effect_sky_source bodies[effect_sky_most_bodies];
    uint32_t count;
    uint32_t samples PARAMETER(parameter_unit_one, 1, effect_sky_most_samples, "Steps along a ray through the air") USUAL(16, 48);
    float altitude PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Height of the eye above sea level");
    float exposure PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Value of the picture that one candela a square meter takes");
} effect_sky_sight;

static_assert(sizeof(effect_sky_matter) == 68U && alignof(effect_sky_matter) == 4U && __builtin_offsetof(effect_sky_matter, phase) == 48U);
static_assert(sizeof(effect_sky_air) == 580U && sizeof(effect_sky_body) == 32U && __builtin_offsetof(effect_sky_air, count) == 544U);
static_assert(sizeof(effect_sky_coefficients) == 64U && sizeof(effect_sky_medium) == 560U && __builtin_offsetof(effect_sky_medium, count) == 512U);
static_assert(sizeof(effect_sky_source) == 36U && sizeof(effect_sky_sight) == 160U && alignof(effect_sky_sight) == 4U);

// --- [PRESETS]

PRESET effect_sky_air effect_sky_air_earth = {
    .matter =
        {{.extinction = 1.3558e-5F, .power = 4.0F, .color = {1.0F, 1.0F, 1.0F}, .thickness = 8000.0F, .phase = {.first = {.alpha = 1.0F}}},
            {.extinction = 1.881e-6F, .spectrum = {0.0662F, 0.4577F, 1.3349F, 0.9186F}, .height = 25000.0F, .thickness = 15000.0F, .profile = effect_sky_profile_layer},
            {.extinction = 3.996e-6F, .power = 1.3F, .color = {0.92F, 0.913F, 0.905F}, .thickness = 1200.0F, .phase = {.first = {.asymmetry = 0.76F}}}},
    .count = 3U,
    .ground = {0.18F, 0.17F, 0.15F},
    .radius = 6.36e6F,
    .top = 1.0e5F
};

PRESET effect_sky_matter effect_sky_matter_fog = {.extinction = 0.0196F, .color = {1.0F, 1.0F, 1.0F}, .height = 40.0F, .thickness = 20.0F, .phase = {.first = {.asymmetry = 0.85F}}};

PRESET effect_sky_matter effect_sky_matter_dust = {
    .extinction = 2.0e-4F, .power = 0.2F, .color = {0.97F, 0.95F, 0.92F}, .height = 3000.0F, .thickness = 2500.0F, .profile = effect_sky_profile_layer, .phase = {.first = {.asymmetry = 0.73F}}
};

PRESET effect_sky_matter effect_sky_matter_smoke = {
    .extinction = 4.0e-4F, .power = 1.9F, .color = {0.89F, 0.91F, 0.93F}, .height = 4000.0F, .thickness = 1500.0F, .profile = effect_sky_profile_layer, .phase = {.first = {.asymmetry = 0.6F}}
};

PRESET effect_sky_matter effect_sky_matter_ash = {
    .extinction = 2.0e-5F, .power = 1.0F, .color = {1.0F, 1.0F, 1.0F}, .height = 20000.0F, .thickness = 5000.0F, .profile = effect_sky_profile_layer, .phase = {.first = {.asymmetry = 0.75F}}
};

PRESET effect_sky_body effect_sky_body_sun = {.direction = {0.0F, 1.0F, 0.0F}, .angular_radius = 0.00465F, .light = {1.0F, 1.0F, 1.0F}, .limb = 0.6F};

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

// --- [LIGHT]

struct Air_sample {
    float4 scattering;
    float4 extinction;
    float4 toward;
};

struct Air_phases {
    metal::array<float, effect_sky_most_matter> share;

    static auto toward(const constant effect_sky_medium& medium, const float cosine) -> Air_phases {
        return fold(Steps<effect_sky_most_matter>(medium.count), Air_phases{}, [&](const uint index, Air_phases held) {
            held.share[index] = metal_phase_parameters(medium.matter[index].phase)(cosine);
            return held;
        });
    }
};

struct Air_level {
    float altitude;
    float squared;
    float projection;

    static auto of(const float3 point, const float3 ray, const float ground) -> Air_level {
        const float squared = metal::fma(2.0F * ground, point.y, metal::length_squared(point));
        return {squared / (metal::precise::sqrt(metal::max(0.0F, metal::fma(ground, ground, squared))) + ground), squared, metal::fma(ground, ray.y, metal::dot(point, ray))};
    }

    auto rho() const -> float { return metal::precise::sqrt(metal::max(squared, 0.0F)); }

    auto crossing(const float outside) const -> shading::Ray_interval { return shading::sphere_interval(squared - outside, projection); }

    auto landing() const -> float {
        const shading::Ray_interval entry = crossing(0.0F);
        return projection < 0.0F && entry.last > 0.0F ? metal::max(0.0F, entry.first) : INFINITY;
    }
};

struct Air_mapping {
    float ground;
    float top;
    float horizon;

    struct Start {
        float altitude;
        float cosine;
        float distance;
    };

    static auto covering(const constant effect_sky_medium& medium) -> Air_mapping {
        return {medium.radius, medium.top, metal::precise::sqrt(medium.top * metal::fma(2.0F, medium.radius, medium.top))};
    }

    auto start(const float2 uv) const -> Start {
        const float rho = uv.y * horizon;
        const float radius = metal::precise::sqrt(metal::fma(ground, ground, rho * rho));
        const float altitude = rho * rho / (radius + ground);
        const float distance = metal::mix(metal::max(0.0F, top - altitude), rho + horizon, uv.x);
        const float projection = distance > 0.0F ? (shading::difference_of_squares(horizon, rho) - distance * distance) / (2.0F * distance) : radius;
        return {altitude, metal::clamp(projection / radius, -1.0F, 1.0F), distance};
    }

    auto coordinate(const Air_level level) const -> float2 {
        const auto [first, last] = level.crossing(horizon * horizon);
        const float distance = shading::Ray_interval{metal::max(0.0F, first), last}.length();
        const float rho = metal::min(level.rho(), horizon);
        const float nearest = metal::max(top - level.altitude, 0.0F);
        return float2((distance - nearest) / (rho + horizon - nearest), rho / horizon);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto horizon_angle(const float altitude, const constant effect_sky_medium& medium) -> float {
    return -metal::precise::atan2(metal::precise::sqrt(altitude * metal::fma(2.0F, medium.radius, altitude)), medium.radius);
}

// --- [TABLES]

static inline auto air_table(const metal::texture2d<float> table, const float2 uv) -> float4 {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 extent(texture_extent(table));
    return table.sample(linear, (metal::saturate(uv) * (extent - 1.0F) + 0.5F) / extent);
}

static inline auto scattering_power(const constant effect_sky_medium& medium, const float rows) -> float {
    return metal::clamp(metal::log(4.0F * medium.top / medium.finest) / metal::log(metal::max(rows - 1.0F, 2.0F)), 2.0F, 8.0F);
}

static inline auto sky_coordinate(const float3 heading, const float3 body, const float horizon) -> float2 {
    const float azimuth = metal::acos(metal::clamp(metal::dot(safe_normalize(heading.xz), safe_normalize(body.xz)), -1.0F, 1.0F)) * M_1_PI_F;
    const float elevation = metal::asin(metal::clamp(heading.y, -1.0F, 1.0F)) - horizon;
    const float span = M_PI_2_F - metal::sign(elevation) * horizon;
    return float2(azimuth, 0.5F + 0.5F * metal::copysign(metal::fast::sqrt(metal::saturate(metal::abs(elevation) / span)), elevation));
}

// --- [MARCH]

[[gnu::always_inline]] static inline auto air_sample(const float altitude, const constant effect_sky_medium& medium, const thread Air_phases& phases) -> Air_sample {
    return fold(Steps<effect_sky_most_matter>(medium.count), Air_sample{}, [&](const uint index, const Air_sample held) {
        const float density = medium.matter[index].density(metal::max(altitude, 0.0F));
        const float4 scattering = density * float4(medium.matter[index].scattering);
        return Air_sample{held.scattering + scattering, held.extinction + density * float4(medium.matter[index].extinction), held.toward + phases.share[index] * scattering};
    });
}

static inline auto air_path(const float projection, const shading::Ray_interval crossed) -> shading::Ray_path {
    return {.near = crossed, .focus = safe_div(metal::clamp(-projection, crossed.first, crossed.last) - crossed.first, crossed.length())};
}

static inline auto air_growth(const constant effect_sky_medium& medium, const float length, const uint samples) -> float {
    return metal::clamp(metal::log(metal::max(4.0F * length / medium.finest, 1.0F)) / metal::log(float(metal::max(samples, 2U))), 2.0F, 8.0F);
}

template <typename Direct, typename Diffuse>
[[gnu::always_inline]] static inline auto air_light(const float3 origin,
    const float3 ray,
    const float farthest,
    const float3 toward,
    const float4 glow,
    const constant effect_sky_medium& medium,
    const Steps<effect_sky_most_samples> steps,
    const thread Air_phases& phases,
    const Direct direct,
    const Diffuse diffuse) -> shading::Transported<4> {
    const Air_level level = Air_level::of(origin, ray, medium.radius);
    const float horizon = Air_mapping::covering(medium).horizon;
    const float ground = level.landing();
    const shading::Ray_interval shell = level.crossing(horizon * horizon);
    const auto path = air_path(level.projection, {metal::max(0.0F, shell.first), metal::min3(shell.last, ground, farthest)});
    const auto crossed = [&](const uint, const shading::Transported<4> held, const float first, const float place, const float width) {
        const float3 point = origin + ray * place;
        const Air_sample here = air_sample(Air_level::of(point, ray, medium.radius).altitude, medium, phases);
        const float4 taken = here.extinction * width;
        const float4 passed = metal::exp(-taken);
        const float4 arriving = direct(point) * here.toward + diffuse(point) * here.scattering;
        const float opacity = shading::channel_mean(-expm1(-taken, passed));
        const float2 inside = shading::absorbed_moments(taken, passed, float4(1.0F)) * float2(width, width * width);
        const float2 moments(metal::fma(first, opacity, inside.x), first * metal::fma(first, opacity, 2.0F * inside.x) + inside.y);
        return held.then({arriving * (width * exprel(-taken, passed)), passed, moments});
    };
    const auto seen = shading::marched(path, steps, air_growth(medium, path.length(), steps.count), 0.5F, shading::Transported<4>::clear(), crossed);
    const auto reflected = [&] {
        const float3 point = origin + ray * ground;
        const float3 normal = safe_normalize(point + float3(0.0F, medium.radius, 0.0F));
        const float4 sent = float4(medium.ground) * (direct(point) * (M_1_PI_F * metal::saturate(metal::dot(normal, toward))) + diffuse(point)) + glow;
        return seen.then({sent, float4(0.0F), float2(0.0F)});
    };
    return ground <= metal::min(shell.last, farthest) ? reflected() : seen;
}

// --- [LOOKUPS]

[[gnu::always_inline]] static inline auto air_transport(
    const float3 point, const float3 toward, const constant effect_sky_medium& medium, const metal::texture2d<float> depths, const float angular_radius = 0.0F) -> float4 {
    const Air_level level = Air_level::of(point, toward, medium.radius);
    const float clearance = (level.projection + level.rho()) / metal::max(medium.radius * metal::fast::sin(angular_radius), FLT_EPSILON);
    const float chord = metal::clamp(clearance, -1.0F, 1.0F);
    const float visible = metal::saturate(0.5F + M_1_PI_F * (chord * metal::precise::sqrt(1.0F - chord * chord) + metal::asin(chord)));
    return clearance > -1.0F ? visible * metal::fast::exp(-air_table(depths, Air_mapping::covering(medium).coordinate(level))) : float4(0.0F);
}

struct Atmosphere {
    const constant effect_sky_medium* medium;
    metal::texture2d<float> depths;
    metal::texture2d<float> scattered;

    auto direct(const float3 point, const effect_sky_source body) const -> float4 {
        return float4(body.irradiance) * air_transport(point, float3(body.direction), *medium, depths, body.angular_radius);
    }

    auto diffuse(const float3 point, const effect_sky_source body) const -> float4 {
        const Air_level level = Air_level::of(point, float3(body.direction), medium->radius);
        const float cosine = level.projection / (medium->radius + level.altitude);
        const float height = metal::saturate(level.altitude / medium->top);
        const float power = scattering_power(*medium, float(scattered.get_height()));
        return float4(body.irradiance) * air_table(scattered, float2(0.5F + 0.5F * metal::copysign(metal::fast::sqrt(metal::abs(cosine)), cosine), metal::powr(height, 1.0F / power)));
    }

    auto shone(const float3 point) const -> float4 {
        const auto above = [&](const float rho) { return air_table(depths, float2(0.0F, rho / Air_mapping::covering(*medium).horizon)); };
        const auto risen = [&] { return 0.5F * float4(medium->glow) * metal::fast::exp(-metal::max(above(0.0F) - above(Air_level::of(point, float3(0.0F), medium->radius).rho()), 0.0F)); };
        return metal::any(float4(medium->glow) > 0.0F) ? risen() : float4(0.0F);
    }

    template <typename Open>
    auto between(const float3 origin, const float3 ray, const float farthest, const constant effect_sky_sight& sight, const Open open) const -> shading::Transported<4> {
        const auto lit = [&](const uint index) {
            const effect_sky_source body = sight.bodies[index];
            const float3 toward(body.direction);
            const auto sunlit = [&](const float3 point) { return direct(point, body) * open(point, index); };
            const auto skylit = [&](const float3 point) { return diffuse(point, body) + (index == 0U ? shone(point) : float4(0.0F)); };
            return air_light(origin,
                ray,
                farthest,
                toward,
                index == 0U ? float4(medium->glow) : float4(0.0F),
                *medium,
                Steps<effect_sky_most_samples>(sight.samples),
                Air_phases::toward(*medium, metal::dot(ray, toward)),
                sunlit,
                skylit);
        };
        return fold(Steps<effect_sky_most_bodies>(metal::max(sight.count, 1U)), shading::Transported<4>::clear(), [&](const uint index, const shading::Transported<4> held) {
            const auto seen = lit(index);
            return shading::Transported<4>{held.radiance + seen.radiance, seen.transmission, seen.moments};
        });
    }

    auto transmission(const float3 start, const float3 end, const float3 ray) const -> float4 {
        const float heading = metal::isinf(Air_level::of(start, ray, medium->radius).landing()) ? 1.0F : -1.0F;
        const auto beyond = [&](const float3 point) { return air_table(depths, Air_mapping::covering(*medium).coordinate(Air_level::of(point, heading * ray, medium->radius))); };
        return metal::fast::exp(-metal::max(0.0F, (beyond(start) - beyond(end)) * heading));
    }
};

#endif
