#pragma once

#include "graphics/shading/light/media.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_sky_most_matter = 8, effect_sky_most_bodies = 4, effect_sky_most_towns = 4, effect_sky_most_samples = 256 };

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [MATTER]

typedef enum __attribute__((enum_extensibility(closed))) effect_sky_profile : uint32_t {
    effect_sky_profile_falling MEANING("Full up to its height, then divided by e for each thickness of rise"),
    effect_sky_profile_layer MEANING("Full at its height and gone a thickness above and below it")
} effect_sky_profile;

typedef enum __attribute__((enum_extensibility(closed))) effect_sky_datum : uint32_t {
    effect_sky_datum_sea MEANING("Sea level, which gases and what drifts far above the land follow"),
    effect_sky_datum_ground MEANING("The ground of the site, which fog and the haze of a town follow")
} effect_sky_datum;

typedef struct SUBJECT(light) effect_sky_matter {
    float extinction PARAMETER(parameter_unit_per_meter, 0.0F, INFINITY, "Light lost along a meter at 0.55 um where the matter is densest. 3.912 over the distance at which a dark hill fades")
        USUAL(1.0e-6F, 0.05F);
    float power PARAMETER(parameter_unit_one, -1.0F, 4.0F, "Power of wavelength by which that loss falls. 4 for molecules, 1.3 for haze, 0 for fog");
    packed_float4 spectrum PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Loss at 0.45, 0.51, 0.57 and 0.63 um over that at 0.55. All 0 follows the power") USUAL(0.0F, 2.0F);
    packed_float3 color COLOR("Share of the lost light sent on. The rest turns to heat");
    float height PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Height up to which it is full, infinite for even matter, or the middle of a layer") USUAL(0.0F, 30000.0F);
    float thickness PARAMETER(parameter_unit_meter, 0.1F, INFINITY, "Rise over which it thins") USUAL(5.0F, 15000.0F);
    effect_sky_profile profile;
    effect_sky_datum datum MEANING("Where that height is measured from");
    metal_phase_parameters phase MEANING("Directions it scatters into");
} effect_sky_matter;

typedef struct SUBJECT(light) effect_sky_air {
    effect_sky_matter matter[effect_sky_most_matter];
    uint32_t count COUNTS("matter");
    packed_float3 ground COLOR("Share of light the ground sends back");
    float elevation PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Height of the ground of the site above sea level. 1200 in Tehran") USUAL(0.0F, 4000.0F);
    float radius PARAMETER(parameter_unit_meter, 1.0F, INFINITY, "Distance from the middle of the planet to sea level. 6.36e6 on Earth");
    float top PARAMETER(parameter_unit_meter, 1.0F, INFINITY, "Height above sea level at which the air ends") USUAL(60000.0F, 100000.0F);
} effect_sky_air;

// --- [SOURCES]

typedef struct SUBJECT(light) effect_sky_body {
    packed_float3 direction SUPPLIED("Unit direction toward it, y up");
    float angular_radius PARAMETER(parameter_unit_radian, 0.0F, 0.8F, "Half the angle it covers. 0.00465 for the sun and 0.0045 for the moon from Earth");
    packed_float3 light PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light above the air over that of the sun at Earth. 2.4e-6 for a full moon") USUAL(0.0F, 4.0F);
    float limb PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Darkening toward its rim. 0.6 for the sun, 0 for the moon");
    packed_float3 lit SUPPLIED("Unit direction from it toward the light it sends back, as from the moon toward the sun. All 0 for a body that shines itself");
    packed_float3 north SUPPLIED("Direction of its north pole, which turns the picture of its disc a caller gives");
} effect_sky_body;

typedef struct SUBJECT(light) effect_sky_town {
    packed_float2 center PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Middle of its lit ground along x and z of the scene") USUAL(-50000.0F, 50000.0F) LANES("x", "z");
    float radius PARAMETER(parameter_unit_meter, 1.0F, INFINITY, "Distance from there to its edge. Infinite for ground that glows everywhere") USUAL(500.0F, 30000.0F);
    packed_float3 light PARAMETER(parameter_unit_candela_per_square_meter, 0.0F, INFINITY, "Light its ground sends up, 0.3 in the middle of a large city") USUAL(0.0F, 2.0F)
        LANES("red", "green", "blue");
} effect_sky_town;

// --- [COEFFICIENTS]

typedef struct effect_sky_coefficients {
    packed_float4 scattering MEANING("Light sent on along a meter where the matter is densest, at 0.45, 0.51, 0.57 and 0.63 um, in 1/m");
    packed_float4 extinction MEANING("Light lost along a meter there");
    float height MEANING("Meters above the ground of the site, as every height below");
    float thickness;
    effect_sky_profile profile;
    metal_phase_parameters phase;
} effect_sky_coefficients;

typedef struct effect_sky_medium {
    effect_sky_coefficients matter[effect_sky_most_matter];
    uint32_t count;
    packed_float4 ground MEANING("Share of light the ground sends back at each wavelength");
    float radius MEANING("Distance from the middle of the planet to the ground");
    float top;
    float finest MEANING("Thickness of the thinnest matter, which the tables have to resolve");
} effect_sky_medium;

typedef struct effect_sky_source {
    packed_float3 direction;
    float angular_radius;
    packed_float4 irradiance MEANING("Light on a surface facing it above the air, in W/(m2 um)");
    float limb;
    float share MEANING("Its part of all the light of the bodies that reaches the eye");
    packed_float3 lit;
    packed_float3 north;
    uint32_t body MEANING("Its place among the bodies of the scene, which numbers the picture of its disc");
} effect_sky_source;

typedef struct effect_sky_glow {
    packed_float4 radiance MEANING("Light the ground sends up, in W/(m2 sr um)");
    packed_float2 center MEANING("Meters from the ground under the eye to its middle, along x and z");
    float inverse_square MEANING("One over the square of its radius, 0 for ground that glows everywhere");
#ifdef __METAL_VERSION__
    auto beside(const float3 point) const -> float { return inverse_square * metal::length_squared(point.xz - float2(center)); }

    auto raised(const float altitude) const -> float { return inverse_square * altitude * altitude; }
#endif
} effect_sky_glow;

typedef struct SUBJECT(light) effect_sky_sight {
    effect_sky_source bodies MEANING("The one whose light reaches the eye strongest comes first")[effect_sky_most_bodies];
    effect_sky_glow glows[effect_sky_most_towns];
    uint32_t count;
    uint32_t glow_count;
    uint32_t samples PARAMETER(parameter_unit_one, 1, effect_sky_most_samples, "Steps along a ray through the air") USUAL(16, 48);
    float altitude PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Height of the eye above the ground");
    float exposure PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Value of the picture that one candela a square meter takes");
} effect_sky_sight;

static_assert(sizeof(effect_sky_matter) == 72U && alignof(effect_sky_matter) == 4U && __builtin_offsetof(effect_sky_matter, phase) == 52U);
static_assert(
    sizeof(effect_sky_air) == 604U && __builtin_offsetof(effect_sky_air, count) == 576U && sizeof(effect_sky_body) == 56U && alignof(effect_sky_body) == 4U && sizeof(effect_sky_town) == 24U);
static_assert(sizeof(effect_sky_coefficients) == 64U && sizeof(effect_sky_medium) == 544U && __builtin_offsetof(effect_sky_medium, count) == 512U);
static_assert(
    sizeof(effect_sky_source) == 68U && alignof(effect_sky_source) == 4U && sizeof(effect_sky_glow) == 28U && sizeof(effect_sky_sight) == 404U && __builtin_offsetof(effect_sky_sight, count) == 384U);

// --- [PRESETS]

PRESET effect_sky_air effect_sky_air_earth SOURCE("Haze as AERONET measured it over Beijing and Kanpur, 411 skies, level 2 at 555 nm") = {
    .matter =
        {{.extinction = 1.3558e-5F, .power = 4.0F, .color = {1.0F, 1.0F, 1.0F}, .thickness = 8000.0F, .phase = {.first = {.alpha = 1.0F}}},
            {.extinction = 1.881e-6F, .spectrum = {0.0662F, 0.4577F, 1.3349F, 0.9186F}, .height = 25000.0F, .thickness = 15000.0F, .profile = effect_sky_profile_layer},
            {.extinction = 7.0e-5F,
                .power = 1.3F,
                .color = {0.94F, 0.935F, 0.93F},
                .thickness = 1200.0F,
                .datum = effect_sky_datum_ground,
                .phase = {.first = {.asymmetry = 0.62F, .alpha = 0.5F}, .second = {.asymmetry = 0.963F}, .share = 0.05F}}},
    .count = 3U,
    .ground = {0.18F, 0.17F, 0.15F},
    .radius = 6.36e6F,
    .top = 1.0e5F
};

PRESET effect_sky_matter effect_sky_matter_fog = {
    .extinction = 0.0196F, .color = {1.0F, 1.0F, 1.0F}, .height = 40.0F, .thickness = 20.0F, .datum = effect_sky_datum_ground, .phase = {.first = {.asymmetry = 0.85F}}
};

PRESET effect_sky_matter effect_sky_matter_dust SOURCE("Desert dust as AERONET measured it, 140 skies, level 2 at 555 nm") = {
    .extinction = 2.0e-4F,
    .power = 0.25F,
    .color = {0.97F, 0.935F, 0.905F},
    .height = 3000.0F,
    .thickness = 2500.0F,
    .profile = effect_sky_profile_layer,
    .phase = {.first = {.asymmetry = 0.47F, .alpha = 0.7F}, .second = {.asymmetry = 0.94F}, .share = 0.48F}
};

PRESET effect_sky_matter effect_sky_matter_smoke SOURCE("Savanna smoke as AERONET measured it, 21 skies, level 2 at 555 nm") = {
    .extinction = 4.0e-4F,
    .power = 1.8F,
    .color = {0.83F, 0.845F, 0.86F},
    .height = 4000.0F,
    .thickness = 1500.0F,
    .profile = effect_sky_profile_layer,
    .phase = {.first = {.asymmetry = 0.57F, .alpha = 0.2F}, .second = {.asymmetry = 0.971F}, .share = 0.03F}
};

PRESET effect_sky_matter effect_sky_matter_ash = {
    .extinction = 2.0e-5F, .power = 1.0F, .color = {1.0F, 1.0F, 1.0F}, .height = 20000.0F, .thickness = 5000.0F, .profile = effect_sky_profile_layer, .phase = {.first = {.asymmetry = 0.75F}}
};

PRESET effect_sky_body effect_sky_body_sun = {.direction = {0.0F, 1.0F, 0.0F}, .angular_radius = 0.00465F, .light = {1.0F, 1.0F, 1.0F}, .limb = 0.6F};

PRESET effect_sky_town effect_sky_town_city = {.radius = 12000.0F, .light = {0.42F, 0.28F, 0.14F}};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline float effect_sky_falling_density(const float low, const float run) {
    const float high = low + run;
    const float share = low >= 0.0F ? 1.0F : high > 0.0F ? high / run : 0.0F;
    const float fallen = share * run;
    const float thinned = fallen > 0.01F ? (1.0F - __builtin_expf(-fallen)) / fallen : 1.0F - 0.5F * fallen;
    return 1.0F - share + share * thinned * __builtin_expf(low > 0.0F ? -low : 0.0F);
}

static inline float effect_sky_layer_share(const float rise) {
    const float inside = rise < -1.0F ? -1.0F : rise > 1.0F ? 1.0F : rise;
    return inside * (1.0F - 0.5F * (inside < 0.0F ? -inside : inside));
}

static inline float effect_sky_layer_density(const float low, const float run) {
    const float middle = low + 0.5F * run;
    const float here = 1.0F - (middle < 0.0F ? -middle : middle);
    return run > 0.01F ? (effect_sky_layer_share(low + run) - effect_sky_layer_share(low)) / run : here > 0.0F ? here : 0.0F;
}

MEANING("Mean density of matter between two heights, over its densest") static inline float effect_sky_density(const effect_sky_coefficients matter, const float start, const float end) {
    const float low = ((start < end ? start : end) - matter.height) / matter.thickness;
    const float run = (start < end ? end - start : start - end) / matter.thickness;
    return matter.profile == effect_sky_profile_layer ? effect_sky_layer_density(low, run) : effect_sky_falling_density(low, run);
}

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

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

struct Air_crossing {
    shading::Ray_interval inside;
    float ground;

    static auto of(const Air_level level, const constant effect_sky_medium& medium, const float farthest) -> Air_crossing {
        const shading::Ray_interval shell = level.crossing(medium.top * metal::fma(2.0F, medium.radius, medium.top));
        const float ground = metal::isinf(farthest) ? level.landing() : INFINITY;
        return {{metal::max(0.0F, shell.first), metal::min3(shell.last, ground, farthest)}, ground <= shell.last ? ground : INFINITY};
    }
};

struct Air_rows {
    float top;
    float power;

    static auto of(const constant effect_sky_medium& medium, const uint rows) -> Air_rows {
        return {medium.top, metal::clamp(metal::log(4.0F * medium.top / medium.finest) / metal::log(metal::max(float(rows) - 1.0F, 2.0F)), 2.0F, 8.0F)};
    }

    auto altitude(const float row) const -> float { return top * metal::powr(row, power); }

    auto row(const float altitude) const -> float { return metal::powr(metal::saturate(altitude / top), 1.0F / power); }
};

struct Air_mapping {
    float ground;
    float top;
    float horizon;
    Air_rows rows;

    struct Start {
        float altitude;
        float cosine;
        float distance;
    };

    static auto covering(const constant effect_sky_medium& medium, const uint rows) -> Air_mapping {
        return {medium.radius, medium.top, metal::precise::sqrt(medium.top * metal::fma(2.0F, medium.radius, medium.top)), Air_rows::of(medium, rows)};
    }

    auto start(const float2 uv) const -> Start {
        const float altitude = rows.altitude(uv.y);
        const float rho = metal::precise::sqrt(altitude * metal::fma(2.0F, ground, altitude));
        const float radius = ground + altitude;
        const float distance = metal::mix(metal::max(0.0F, top - altitude), rho + horizon, uv.x);
        const float projection = distance > 0.0F ? (shading::difference_of_squares(horizon, rho) - distance * distance) / (2.0F * distance) : radius;
        return {altitude, metal::clamp(projection / radius, -1.0F, 1.0F), distance};
    }

    auto coordinate(const Air_level level) const -> float2 {
        const auto [first, last] = level.crossing(horizon * horizon);
        const float distance = shading::Ray_interval{metal::max(0.0F, first), last}.length();
        const float nearest = metal::max(top - level.altitude, 0.0F);
        return float2((distance - nearest) / (metal::min(level.rho(), horizon) + horizon - nearest), rows.row(level.altitude));
    }
};

struct Air_phases {
    metal::array<float4, effect_sky_most_matter> share;

    static auto along(const float3 ray, const constant effect_sky_medium& medium, const constant effect_sky_sight& sight) -> Air_phases {
        return fold(Steps<effect_sky_most_matter>(medium.count), Air_phases{}, [&](const uint index, Air_phases held) {
            const metal_phase_parameters phase = medium.matter[index].phase;
            held.share[index] = fold(Steps<effect_sky_most_bodies>(sight.count), float4(0.0F), [&](const uint body, float4 toward) {
                toward[body] = phase(metal::dot(ray, float3(sight.bodies[body].direction)));
                return toward;
            });
            return held;
        });
    }

    auto aureole(const constant effect_sky_medium& medium, const constant effect_sky_sight& sight) const -> float {
        const float4 arriving(sight.bodies[0].share, sight.bodies[1].share, sight.bodies[2].share, sight.bodies[3].share);
        return fold(Steps<effect_sky_most_matter>(medium.count), FLT_EPSILON, [&](const uint index, const float held) {
            const constant effect_sky_coefficients& matter = medium.matter[index];
            const float full = matter.profile == effect_sky_profile_layer ? 0.0F : metal::max(matter.height, 0.0F);
            const float depth = metal::min(shading::channel_mean(float4(matter.scattering)) * metal::min(full + matter.thickness, medium.top), 1.0F);
            return metal::fma(depth, 1.0F + metal::dot(share[index], arriving) / shading::isotropic_phase, held);
        });
    }
};

struct Air_sample {
    float4 scattering;
    float4 extinction;
    metal::float4x4 toward;

    [[gnu::always_inline]] static auto between(const float2 altitudes, const constant effect_sky_medium& medium, const thread Air_phases& phases) -> Air_sample {
        return fold(Steps<effect_sky_most_matter>(medium.count), Air_sample{float4(0.0F), float4(0.0F), metal::float4x4(0.0F)}, [&](const uint index, const Air_sample held) {
            const float density = effect_sky_density(medium.matter[index], altitudes.x, altitudes.y);
            const float4 scattering = density * float4(medium.matter[index].scattering);
            const float4 share = phases.share[index];
            const metal::float4x4 toward(share.x * scattering, share.y * scattering, share.z * scattering, share.w * scattering);
            return Air_sample{held.scattering + scattering, held.extinction + density * float4(medium.matter[index].extinction), held.toward + toward};
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PATHS]

static inline auto air_mass(const float zenith) -> float {
    constexpr float3 kasten_young(0.50572F, 96.07995F, -1.6364F);
    const float angle = metal::clamp(metal::abs(zenith), 0.0F, 0.5F * M_PI_F);
    return 1.0F / (metal::cos(angle) + kasten_young.x * metal::powr(kasten_young.y - angle * (180.0F * M_1_PI_F), kasten_young.z));
}

// --- [TABLES]

static inline auto horizon_angle(const float altitude, const constant effect_sky_medium& medium) -> float {
    return -metal::precise::atan2(metal::precise::sqrt(altitude * metal::fma(2.0F, medium.radius, altitude)), medium.radius);
}

static inline auto sky_coordinate(const float3 heading, const float horizon) -> float2 {
    const float elevation = metal::asin(metal::clamp(heading.y, -1.0F, 1.0F)) - horizon;
    const float span = M_PI_2_F - metal::sign(elevation) * horizon;
    return float2(metal::precise::atan2(heading.x, heading.z) / math_tau, 0.5F + 0.5F * metal::copysign(metal::fast::sqrt(metal::saturate(metal::abs(elevation) / span)), elevation));
}

static inline auto sky_direction(const float2 uv, const float horizon) -> float3 {
    const float relative = 2.0F * uv.y - 1.0F;
    const float span = M_PI_2_F - metal::sign(relative) * horizon;
    const float elevation = horizon + metal::copysign(relative * relative * span, relative);
    const float horizontal = metal::fast::cos(elevation);
    return float3(horizontal * metal::fast::sinpi(2.0F * uv.x), metal::fast::sin(elevation), horizontal * metal::fast::cospi(2.0F * uv.x));
}

static inline auto sky_light(const metal::texture2d<float> table, const float3 heading, const constant effect_sky_medium& medium, const constant effect_sky_sight& sight) -> float4 {
    constexpr metal::sampler around(metal::coord::normalized, metal::s_address::repeat, metal::t_address::clamp_to_edge, metal::filter::linear);
    return Air_phases::along(heading, medium, sight).aureole(medium, sight) * table.sample(around, sky_coordinate(heading, horizon_angle(sight.altitude, medium)));
}

// --- [MARCH]

template <uint Most, typename State, typename Step>
[[gnu::always_inline]] static inline auto air_marched(const float3 origin,
    const float3 ray,
    const shading::Ray_interval inside,
    const constant effect_sky_medium& medium,
    const thread Air_phases& phases,
    const Steps<Most> steps,
    const State start,
    const Step step) -> State {
    struct Climbed {
        State held;
        float altitude;
    };

    const auto altitude = [&](const float place) { return Air_level::of(origin + ray * place, ray, medium.radius).altitude; };
    const float lowest = metal::clamp(-Air_level::of(origin, ray, medium.radius).projection, inside.first, inside.last);
    const shading::Ray_path path{.near = inside, .focus = safe_div(lowest - inside.first, inside.length())};
    const float growth = metal::clamp(metal::log(metal::max(4.0F * path.length() / medium.finest, 1.0F)) / metal::log(float(metal::max(steps.count, 2U))), 2.0F, 8.0F);
    return shading::marched(path, steps, growth, 0.5F, Climbed{start, altitude(inside.first)}, [&](const uint, const Climbed at, const float first, const float place, const float width) {
        const float reached = altitude(first + width);
        return Climbed{step(at.held, origin + ray * place, Air_sample::between(float2(at.altitude, reached), medium, phases), first, width), reached};
    }).held;
}

// --- [TOWNS]

static inline auto disc_form_factor(const float beside, const float raised) -> float {
    const float away = beside + raised - 1.0F;
    const float span = metal::sqrt(metal::max(metal::fma(away, away, 4.0F * raised), FLT_MIN));
    return away > 0.0F ? 2.0F * raised / (span * (span + away)) : 0.5F * (1.0F - away / span);
}

static inline auto disc_solid_angle_share(const float beside, const float raised) -> float {
    const float facing = disc_form_factor(beside, raised);
    const float cosine = metal::sqrt(safe_div(raised, beside + raised, 1.0F));
    const float widened = metal::saturate(safe_div(facing, metal::max(cosine, metal::sqrt(facing))));
    return widened / (1.0F + metal::sqrt(1.0F - widened));
}

// --- [LOOKUPS]

struct Atmosphere {
    const constant effect_sky_medium* medium;
    metal::texture2d<float> depths;
    metal::texture2d<float> scattered;

    auto normal(const float3 point) const -> float3 { return safe_normalize(point + float3(0.0F, medium->radius, 0.0F)); }

    // --- [LOSS]

    auto beyond(const Air_level level) const -> float4 { return table_sample(depths, Air_mapping::covering(*medium, depths.get_height()).coordinate(level)); }

    auto above(const float altitude) const -> float4 { return table_sample(depths, float2(0.0F, Air_rows::of(*medium, depths.get_height()).row(altitude))); }

    [[gnu::always_inline]] auto passed(const float3 point, const float3 toward, const float angular_radius = 0.0F) const -> float4 {
        const Air_level level = Air_level::of(point, toward, medium->radius);
        const float clearance = (level.projection + level.rho()) / metal::max(medium->radius * metal::fast::sin(angular_radius), FLT_EPSILON);
        const float chord = metal::clamp(clearance, -1.0F, 1.0F);
        const float visible = metal::saturate(0.5F + M_1_PI_F * (chord * metal::precise::sqrt(1.0F - chord * chord) + metal::asin(chord)));
        return clearance > -1.0F ? visible * metal::fast::exp(-beyond(level)) : float4(0.0F);
    }

    auto transmission(const float3 start, const float3 end, const float3 ray) const -> float4 {
        const float heading = metal::isinf(Air_level::of(start, ray, medium->radius).landing()) ? 1.0F : -1.0F;
        const auto left = [&](const float3 point) { return beyond(Air_level::of(point, heading * ray, medium->radius)); };
        return metal::fast::exp(-metal::max(0.0F, (left(start) - left(end)) * heading));
    }

    // --- [LIGHT]

    auto direct(const float3 point, const effect_sky_source body) const -> float4 { return float4(body.irradiance) * passed(point, float3(body.direction), body.angular_radius); }

    auto from_above_and_below(const float3 point, const effect_sky_source body) const -> metal::float2x4 {
        const Air_level level = Air_level::of(point, float3(body.direction), medium->radius);
        const float cosine = level.projection / (medium->radius + level.altitude);
        const float across = 0.5F + 0.5F * metal::copysign(metal::fast::sqrt(metal::abs(cosine)), cosine);
        const uint rows = scattered.get_height() / 2U;
        const float row = Air_rows::of(*medium, rows).row(level.altitude) * float(rows - 1U);
        const auto half_of = [&](const uint first) { return float4(body.irradiance) * table_sample(scattered, float2(across, (float(first) + row) / float(2U * rows - 1U))); };
        return metal::float2x4(half_of(0U), half_of(rows));
    }

    auto diffuse(const float3 point, const effect_sky_source body) const -> float4 { return from_above_and_below(point, body) * float2(1.0F); }

    auto shone(const float3 point, const constant effect_sky_sight& sight) const -> float4 {
        const auto risen = [&] {
            const float altitude = metal::max(Air_level::of(point, float3(0.0F), medium->radius).altitude, 1.0F);
            const float4 lost = metal::max(above(0.0F) - above(altitude), 0.0F);
            return fold(Steps<effect_sky_most_towns>(sight.glow_count), float4(0.0F), [&](const uint index, const float4 held) {
                const effect_sky_glow town = sight.glows[index];
                const float beside = town.beside(point);
                const float outside = beside > 1.0F ? metal::length(point.xz - float2(town.center)) * (1.0F - metal::rsqrt(beside)) / altitude : 0.0F;
                const float slant = metal::sqrt(metal::fma(outside, outside, 1.0F));
                return held + float4(town.radiance) * (0.5F * disc_solid_angle_share(beside, town.raised(altitude))) * metal::fast::exp(-slant * lost);
            });
        };
        return sight.glow_count > 0U ? risen() : float4(0.0F);
    }

    auto glowing(const float3 point, const constant effect_sky_sight& sight) const -> float4 {
        constexpr float edge = 0.0025F;
        return fold(Steps<effect_sky_most_towns>(sight.glow_count), float4(0.0F), [&](const uint index, const float4 held) {
            const effect_sky_glow town = sight.glows[index];
            return held + float4(town.radiance) * disc_form_factor(town.beside(point), edge);
        });
    }

    // --- [VIEW]

    template <typename Open>
    auto between(const float3 origin, const float3 ray, const float farthest, const constant effect_sky_sight& sight, const Open open) const -> shading::Transported<4> {
        const Air_phases phases = Air_phases::along(ray, *medium, sight);
        const Air_crossing path = Air_crossing::of(Air_level::of(origin, ray, medium->radius), *medium, farthest);
        const auto lit = [&](const float3 point, const auto scattering, const auto toward) {
            return fold(Steps<effect_sky_most_bodies>(sight.count), shone(point, sight) * scattering, [&](const uint index, const float4 held) {
                const effect_sky_source body = sight.bodies[index];
                return held + direct(point, body) * open(point, index) * toward(index, float3(body.direction)) + diffuse(point, body) * scattering;
            });
        };
        const auto crossed = [&](const shading::Traversal<4> held, const float3 point, const Air_sample here, const float first, const float width) {
            return held.through({here.extinction - here.scattering, here.scattering}, first, first + 0.5F * width, width, 0.5F, [&](const shading::Medium<4>, const shading::Segment<4> segment) {
                return segment.attenuated() * lit(point, here.scattering, [&](const uint index, const float3) { return here.toward[index]; });
            });
        };
        const shading::Transported<4> seen = air_marched(origin, ray, path.inside, *medium, phases, Steps<effect_sky_most_samples>(sight.samples), shading::Traversal<4>{}, crossed).light;
        const auto reflected = [&] {
            const float3 point = origin + ray * path.ground;
            const float3 facing = normal(point);
            const float4 back(medium->ground);
            const float4 arriving = lit(point, back, [&](const uint, const float3 toward) { return back * (M_1_PI_F * metal::saturate(metal::dot(facing, toward))); });
            return seen.then({arriving + glowing(point, sight), float4(0.0F), float2(0.0F)});
        };
        return metal::isfinite(path.ground) ? reflected() : seen;
    }
};

#endif
