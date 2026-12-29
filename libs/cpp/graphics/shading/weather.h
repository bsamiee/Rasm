#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

CONSTANT float shading_weather_wind_height = 10.0F;
CONSTANT float shading_weather_surface_layer = 100.0F;
CONSTANT float shading_weather_air_heat_capacity = 1004.0F;

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [WIND]

typedef struct SUBJECT(motion) shading_weather_wind {
    packed_float3 velocity PARAMETER(parameter_unit_meter_per_second, -100.0F, 100.0F, "Mean velocity 10 m above the ground, y up");
    float roughness PARAMETER(parameter_unit_meter, 0.00001F, 10.0F, "Height at which the mean wind ends. 0.0002 over open water, 0.03 over grass, 1 in a town") USUAL(0.0002F, 1.0F);
    float gustiness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of the speed over its mean") USUAL(0.05F, 0.3F);
    float gust_length PARAMETER(parameter_unit_meter, 0.1F, 10000.0F, "Distance along the wind from one gust to the next") USUAL(5.0F, 100.0F);
    float gust_life PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time a gust keeps its shape as the wind carries it, 0 for ever") USUAL(1.0F, 60.0F);
    uint32_t seed SEED("Draw of the gusts");
#ifdef __METAL_VERSION__
    auto operator()(const float3 point, const float time, const float footprint = 0.0F) const -> float3;
#endif
} shading_weather_wind;

typedef struct SUBJECT(motion) shading_weather_level {
    float height PARAMETER(parameter_unit_meter, -500.0F, 30000.0F, "Height above sea level. Rows rise, and the first stands on the ground");
    float temperature PARAMETER(parameter_unit_kelvin, 150.0F, 340.0F, "Temperature of the air");
    float dew_point PARAMETER(parameter_unit_kelvin, 100.0F, 340.0F, "Temperature at which that air would be saturated");
    packed_float3 wind PARAMETER(parameter_unit_meter_per_second, -150.0F, 150.0F, "Mean velocity, y up");
} shading_weather_level;

// --- [PRECIPITATION]

typedef enum __attribute__((enum_extensibility(closed))) shading_weather_form : uint32_t { shading_weather_form_rain, shading_weather_form_snow } shading_weather_form;

typedef struct SUBJECT(motion) shading_weather_precipitation {
    float rate PARAMETER(parameter_unit_millimeter_per_hour, 0.0F, 500.0F, "Depth of water level ground receives in an hour") USUAL(0.5F, 50.0F);
    float frozen PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that water that falls as snow. Between the ends it is sleet");
    float temperature PARAMETER(parameter_unit_kelvin, 200.0F, 300.0F, "Air in which the crystals grew. Plates near 271 and 261, needles near 268, stars at 258") USUAL(250.0F, 273.0F);
    float mist PARAMETER(parameter_unit_per_meter, 0.0F, 1.0F, "Light lost to droplets the rate leaves out") USUAL(0.0F, 0.01F);
    uint32_t seed SEED("Draw of what falls");
} shading_weather_precipitation;

// --- [STORMS]

enum { shading_weather_most_spells = 8 };

typedef struct SUBJECT(motion) shading_weather_spell {
    shading_weather_wind wind;
    shading_weather_precipitation fall;
    float seconds PARAMETER(parameter_unit_second, 0.0F, 1.0e9F, "How long it lasts") USUAL(60.0F, 36000.0F);
    float onset PARAMETER(parameter_unit_second, 0.0F, 1.0e6F, "Time over which it comes on while the spell before dies down") USUAL(0.0F, 600.0F);
    float drying PARAMETER(parameter_unit_millimeter_per_hour, 0.0F, 10.0F, "Water the air takes from a wet face. 0.05 on a still night, 0.8 in sun and wind") USUAL(0.05F, 0.8F);
    float air PARAMETER(parameter_unit_kelvin, 200.0F, 330.0F, "Temperature of the air near the ground, which thaws lying snow from 273 up") USUAL(255.0F, 300.0F);
    float sunshine PARAMETER(parameter_unit_watt_per_square_meter, 0.0F, 1500.0F, "Sunlight on a face turned to the sun, which thaws snow in such air where it strikes") USUAL(0.0F, 1000.0F);
} shading_weather_spell;

typedef struct SUBJECT(motion) shading_weather_storm {
    shading_weather_spell spells MEANING("Spells of weather one after another, as drizzle, a downpour, a night of snow and a thaw. The last goes on for good")[shading_weather_most_spells];
    uint32_t count COUNTS("spells");
} shading_weather_storm;

// --- [DROPS]

typedef struct shading_weather_drops {
    float crowding MEANING("Drops in a cubic meter for each meter of width, toward the smallest, in 1/m4");
    float slope MEANING("Rate at which wider ones grow rare, in 1/m. A width is that of the melted drop");
} shading_weather_drops;

typedef struct shading_weather_pace {
    float speed MEANING("Mean speed of the water as it falls, in m/s");
    float slowness MEANING("Mean of one over that speed");
} shading_weather_pace;

typedef struct shading_weather_approach {
    packed_float2 slant MEANING("Meters crossed along x and z for each meter fallen, averaged by water");
    float spread MEANING("Deviation of that distance over its mean, as small drops drift farther and gusts carry all");
} shading_weather_approach;

static_assert(sizeof(shading_weather_wind) == 32U && alignof(shading_weather_wind) == 4U && __builtin_offsetof(shading_weather_wind, gust_length) == 20U);
static_assert(sizeof(shading_weather_level) == 24U && alignof(shading_weather_level) == 4U && __builtin_offsetof(shading_weather_level, wind) == 12U);
static_assert(sizeof(shading_weather_precipitation) == 20U && alignof(shading_weather_precipitation) == 4U);
static_assert(sizeof(shading_weather_spell) == 72U && __builtin_offsetof(shading_weather_spell, seconds) == 52U && sizeof(shading_weather_storm) == 580U && alignof(shading_weather_storm) == 4U);
static_assert(sizeof(shading_weather_drops) == 8U && sizeof(shading_weather_pace) == 8U && sizeof(shading_weather_approach) == 12U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROFILE]

MEANING("Velocity of a wind of so many meters a second that comes from a bearing, clockwise from north, as a weather station reports it. North lies in the scene this far from -z toward x, as its sky "
        "states it") static inline packed_float3
shading_weather_wind_from(const float speed, const float bearing, const float north) {
    const float turned = bearing + north;
    const packed_float3 velocity = {-speed * PRECISE(sin)(turned), 0.0F, speed * PRECISE(cos)(turned)};
    return velocity;
}

static inline packed_float3 shading_weather_wind_at(const shading_weather_wind wind, const float height) {
    const float above = height > 0.0F ? height : 0.0F;
    const float share = PRECISE(log)(1.0F + above / wind.roughness) / PRECISE(log)(1.0F + shading_weather_wind_height / wind.roughness);
    const packed_float3 found = {share * wind.velocity.x, share * wind.velocity.y, share * wind.velocity.z};
    return found;
}

static inline packed_float3 shading_weather_wind_between(
    const shading_weather_wind wind, const shading_weather_level below, const shading_weather_level above, const float ground, const float height) {
    const float top = above.height - ground;
    const float base = below.height - ground > shading_weather_surface_layer ? below.height - ground : shading_weather_surface_layer;
    const packed_float3 near = below.height - ground > shading_weather_surface_layer ? below.wind : shading_weather_wind_at(wind, shading_weather_surface_layer);
    const float climbed = top > base ? (height - base) / (top - base) : 1.0F;
    const float share = climbed < 1.0F ? climbed : 1.0F;
    const packed_float3 mixed = {near.x + share * (above.wind.x - near.x), near.y + share * (above.wind.y - near.y), near.z + share * (above.wind.z - near.z)};
    return height <= shading_weather_surface_layer || top <= shading_weather_surface_layer ? shading_weather_wind_at(wind, height) : mixed;
}

#ifndef __METAL_VERSION__
#pragma clang unsafe_buffer_usage begin

MEANING("Air at a height above sea level, between the two levels around it. Past the ends that of the nearest") static inline shading_weather_level shading_weather_level_at(
    const shading_weather_level* _Nonnull const levels, const uint32_t count, const float height) {
    uint32_t next = 0U;
    while (next < count && levels[next].height <= height) {
        next++;
    }
    const shading_weather_level above = levels[next < count ? next : count - 1U];
    const shading_weather_level below = levels[next > 0U ? next - 1U : 0U];
    const float span = above.height - below.height;
    const float share = span > 0.0F ? (height - below.height) / span : 0.0F;
    const packed_float3 wind = {below.wind.x + share * (above.wind.x - below.wind.x), below.wind.y + share * (above.wind.y - below.wind.y), below.wind.z + share * (above.wind.z - below.wind.z)};
    const shading_weather_level met = {
        below.height + share * span, below.temperature + share * (above.temperature - below.temperature), below.dew_point + share * (above.dew_point - below.dew_point), wind
    };
    return met;
}

static inline packed_float3 shading_weather_wind_aloft(const shading_weather_wind wind, const shading_weather_level* _Nonnull const levels, const uint32_t count, const float height) {
    uint32_t next = 1U;
    while (next + 1U < count && levels[next].height - levels[0].height <= height) {
        next++;
    }
    return count > 1U ? shading_weather_wind_between(wind, levels[next - 1U], levels[next], levels[0].height, height) : shading_weather_wind_at(wind, height);
}

#pragma clang unsafe_buffer_usage end
#else
template <typename Levels>
static inline auto shading_weather_wind_aloft(const shading_weather_wind wind, const Levels levels, const uint count, const float height) -> packed_float3 {
    const auto between = [&] {
        const uint next = metal::max(partition_point(0U, count - 1U, [&](const uint row) { return levels[row].height - levels[0].height <= height; }), 1U);
        return shading_weather_wind_between(wind, levels[next - 1U], levels[next], levels[0].height, height);
    };
    return count > 1U ? between() : shading_weather_wind_at(wind, height);
}
#endif

// --- [SIZES]

static inline shading_weather_drops shading_weather_drops_of(const shading_weather_precipitation fall, const shading_weather_form form) {
    const float trace = 0.05F;
    const float rate = fall.rate * (form == shading_weather_form_snow ? fall.frozen : 1.0F - fall.frozen);
    const float level = PRECISE(log)(rate > trace ? rate : trace);
    const float share = rate < trace ? rate / trace : 1.0F;
    const shading_weather_drops rain = {share * 8.0e6F, 4100.0F * PRECISE(exp)(-0.21F * level)};
    const shading_weather_drops snow = {share * 3.8e6F * PRECISE(exp)(-0.87F * level), 2550.0F * PRECISE(exp)(-0.48F * level)};
    return form == shading_weather_form_snow ? snow : rain;
}

static inline float shading_weather_drop_count(const shading_weather_drops drops, const float least, const float most) {
    return drops.crowding / drops.slope * (PRECISE(exp)(-drops.slope * least) - PRECISE(exp)(-drops.slope * most));
}

static inline float shading_weather_flake_width(const float melted) {
    const float grown = melted > 0.0F ? 49.19F * PRECISE(exp)(1.4437F * PRECISE(log)(melted)) : 0.0F;
    return grown > melted ? grown : melted;
}

// --- [FALL]

static inline float shading_weather_fall_speed(const shading_weather_form form, const float melted) {
    const float drizzle = 0.0005F;
    const float rain = melted < drizzle ? 4000.0F * melted : 9.65F - 10.3F * PRECISE(exp)(-600.0F * melted);
    const float width = shading_weather_flake_width(melted);
    const float snow = width > 0.0F ? 0.8F * PRECISE(exp)(0.16F * PRECISE(log)(1000.0F * width)) : 0.0F;
    return form == shading_weather_form_snow ? snow : rain;
}

static inline shading_weather_pace shading_weather_mean_pace(const shading_weather_form form, const shading_weather_drops drops) {
    const float first = shading_weather_fall_speed(form, 1.490555F / drops.slope);
    const float second = shading_weather_fall_speed(form, 3.581334F / drops.slope);
    const float third = shading_weather_fall_speed(form, 6.626996F / drops.slope);
    const float fourth = shading_weather_fall_speed(form, 10.94442F / drops.slope);
    const float fifth = shading_weather_fall_speed(form, 17.3567F / drops.slope);
    const shading_weather_pace mean = {
        0.2084973F * first + 0.5397595F * second + 0.2316975F * third + 0.0198402F * fourth + 0.0002054635F * fifth,
        0.2084973F / first + 0.5397595F / second + 0.2316975F / third + 0.0198402F / fourth + 0.0002054635F / fifth
    };
    return mean;
}

MEANING("Meters rain of so many mm/h is carried for each meter it falls in a wind of 1 m/s, by the driving rain of ISO 15927-3") static inline float shading_weather_rain_drift(const float rate) {
    const float trace = 0.05F;
    const float rain = rate > trace ? rate : trace;
#ifdef __METAL_VERSION__
    return 0.2222222F * metal::powr(rain, -0.1111111F);
#else
    return 0.2222222F * __builtin_powf(rain, -0.1111111F);
#endif
}

MEANING("Speed at which what falls through still air comes down where the air rises, in m/s. A strong updraft holds it back and never carries it away") static inline float shading_weather_descent(
    const float speed, const float rising) {
    const float slowest = 0.05F;
    const float fallen = speed - rising;
    return fallen > slowest ? fallen : slowest;
}

static inline shading_weather_approach shading_weather_slant(const shading_weather_wind wind, const shading_weather_precipitation fall, const float height) {
    const shading_weather_pace rain = shading_weather_mean_pace(shading_weather_form_rain, shading_weather_drops_of(fall, shading_weather_form_rain));
    const shading_weather_pace snow = shading_weather_mean_pace(shading_weather_form_snow, shading_weather_drops_of(fall, shading_weather_form_snow));
    const packed_float3 carried = shading_weather_wind_at(wind, height);
    const float watery = 1.0F - fall.frozen;
    const float rained = shading_weather_descent(1.0F / shading_weather_rain_drift(watery * fall.rate), carried.y);
    const float snowed = shading_weather_descent(snow.speed, carried.y);
    const float mean = watery / rained + fall.frozen / snowed;
    const float squared = watery * rain.speed * rain.slowness / (rained * rained) + fall.frozen * snow.speed * snow.slowness / (snowed * snowed);
    const float excess = (1.0F + wind.gustiness * wind.gustiness) * squared / (mean * mean) - 1.0F;
    const shading_weather_approach approach = {{mean * carried.x, mean * carried.z}, __builtin_sqrtf(excess > 0.0F ? excess : 0.0F)};
    return approach;
}

MEANING("Water a face takes over what level ground takes, from what falls at a slant. Its normal is stated along the axes of the wind") static inline float shading_weather_received(
    const packed_float2 slant, const packed_float3 normal) {
    const float met = normal.y - slant.x * normal.x - slant.y * normal.z;
    return met > 0.0F ? met : 0.0F;
}

// --- [THAW]

MEANING("Water that melts out of lying snow in m/s, by the enhanced temperature index of Pellicciotti et al. 2005, for sunlight the snow keeps in W/m2") static inline float shading_weather_thaw(
    const float air, const float kept) {
    const float over = air > 273.15F ? air - 273.15F : 0.0F;
    const float open = over < 1.0F ? over : 1.0F;
    return open * (0.05F * over + 0.0094F * kept) / 3.6e6F;
}

// --- [VISIBILITY]

static inline float shading_weather_extinction(const shading_weather_precipitation fall) {
    const shading_weather_drops rain = shading_weather_drops_of(fall, shading_weather_form_rain);
    const shading_weather_drops snow = shading_weather_drops_of(fall, shading_weather_form_snow);
    const float dropped = 3.1415927F * rain.crowding / (rain.slope * rain.slope * rain.slope);
    const float drifted = 1.9833e4F * snow.crowding * PRECISE(exp)(-3.8874F * PRECISE(log)(snow.slope));
    return fall.mist + dropped + drifted;
}

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

// --- [GUSTS]

inline auto shading_weather_wind::operator()(const float3 point, const float time, const float footprint) const -> float3 {
    constexpr float finer = 3.0F;
    constexpr float falloff = 0.6934F;
    constexpr float evened = 0.8218F;
    constexpr float3 narrower(1.0F, 3.0F, 3.0F);
    constexpr float3 weights(1.0F, 0.8F, 0.5F);
    const float3 travel(velocity);
    const float3 mean(shading_weather_wind_at(*this, point.y));
    const float2 ahead = metal::any(travel.xz != 0.0F) ? metal::normalize(travel.xz) : float2(1.0F, 0.0F);
    const float3 still = point - travel * time;
    const float3 place = float3(metal::dot(still.xz, ahead), wedge(ahead, still.xz), still.y) * narrower / gust_length;
    const float age = safe_div(time, gust_life);

    struct Eddies {
        float3 swing;
        float scale;
        float weight;
    };

    const Eddies stirred = fold(Steps<2U>(), Eddies{float3(0.0F), 1.0F, 1.0F}, [&](const uint octave, const Eddies held) {
        const float seen = held.weight * frequency_clamp(narrower.y * held.scale * footprint / gust_length);
        const float4 at(place * held.scale, age * held.scale);
        const auto drawn = [&](const uint axis) { return gradient_noise(at, branch(seed, 3U * octave + axis)); };
        return Eddies{held.swing + (seen > 0.0F ? seen * float3(drawn(0U), drawn(1U), drawn(2U)) : float3(0.0F)), finer * held.scale, falloff * held.weight};
    });
    const float3 swing = (evened * gustiness * metal::length(mean.xz)) * weights * stirred.swing;
    const float2 level = rotation(ahead) * swing.xy;
    return mean + float3(level.x, swing.z, level.y);
}

// --- [RINGS]

struct Rain_rings {
    static constexpr constant float wavelength = 0.053F;
    static constexpr constant float crests = 5.7F;
    static constexpr constant float spreading = 0.18F;
    static constexpr constant float half_width = 0.5F * wavelength;
    static constexpr constant uint landings = 8U;
    static constexpr constant float life = 1.0F - 1.0F / float(landings);
    static constexpr constant float reach = half_width + spreading * life + 3.0F * half_width;
    static constexpr constant float widest = 0.008F;

    float least;
    float mean_excess;
    float chance;
    float gain;
    float crowd;
    float hidden;
    uint seed;

    static auto pushed(const float width) -> float { return width * width * width * shading_weather_fall_speed(shading_weather_form_rain, width); }

    static auto of(const shading_weather_precipitation fall) -> Rain_rings {
        constexpr float finest = 0.0005F;
        constexpr float expected = 0.5F * float(landings);
        constexpr float2 speeds(9.65F, -10.3F);
        constexpr float faded = 45.5625F / 105.0F;
        constexpr float packet = M_PI_F * wavelength * half_width * 0.5F * M_2_SQRTPI_F * M_PI_F * life * faded;
        constexpr Steps<16U> widths;
        constexpr float span = widest / float(widths.count);
        const shading_weather_drops drops = shading_weather_drops_of(fall, shading_weather_form_rain);
        const float2 slopes = drops.slope + float2(0.0F, 600.0F);
        const auto landed = [&](const float width) { return drops.crowding * metal::dot(speeds, metal::exp(-slopes * width) / slopes) * reach * reach; };
        const float smallest =
            fold(Steps<4U>(), finest, [&](const uint, const float width) { return metal::max(finest, width + metal::log(metal::max(landed(width), FLT_MIN) / expected) / drops.slope); });
        const float arrivals = landed(smallest);
        const float pace = safe_div(arrivals * drops.slope, reach * reach * drops.crowding * metal::exp(-drops.slope * smallest));
        const float2 struck = fold(widths, float2(0.0F), [&](const uint at, const float2 held) {
            const float width = (float(at) + 0.5F) * span;
            const float push = pushed(width);
            const float met = push * push * drops.crowding * metal::exp(-drops.slope * width) * span;
            return held + met * float2(shading_weather_fall_speed(shading_weather_form_rain, width), pace * metal::saturate((width - smallest) / span + 0.5F));
        });
        const float raised = 7.26e4F / (1.0F + fall.rate * (1.0F - fall.frozen) / 48.7F);
        const float2 heights = raised * struck;
        return {smallest, 1.0F / drops.slope, metal::min(arrivals / float(landings), 1.0F), metal::sqrt(raised / packet), metal::sqrt(metal::max(heights.x - heights.y, 0.0F)), heights.x, fall.seed};
    }

    auto operator()(const float2 point, const float time, const float footprint = 0.0F) const -> Dual<2> {
        constexpr uint3 around(3U, 3U, landings);
        constexpr float wave = math_tau / wavelength;
        constexpr float steepness = wave * wave + 0.5F / (half_width * half_width);
        const float visible = frequency_clamp(footprint / wavelength);
        const auto rippled = [&] {
            const int2 home = int2(metal::floor(point / reach));
            const auto ring = [&](const uint index) {
                const uint landing = index / (around.x * around.y);
                const int2 cell = home + int2(uint2(index % around.x, index / around.x % around.y)) - 1;
                const float start = time + (float(landing) + unit_draws(int3(cell, 0), seed).x) / float(landings);
                const float cycle = metal::floor(start);
                const float4 draw = unit_draws(int4(cell, int(landing), int(cycle)), branch(seed, 1U));
                const float age = (start - cycle - draw.w / float(landings)) / life;
                const float radius = half_width + spreading * life * age;
                const auto offset = Dual_vector<2, 2>::variables(point - (float2(cell) + draw.xy) * reach);
                const auto spread = [&] {
                    const Dual<2> distance = length(offset);
                    const Dual<2> beyond = distance - radius;
                    const float width = least - mean_excess * metal::log(draw.z / chance);
                    const float push = width < widest ? pushed(width) : 0.0F;
                    const float fading = 6.75F * age * (1.0F - age) * (1.0F - age);
                    return exp(squared(beyond) * (-0.5F / (half_width * half_width))) * cospi(distance * (2.0F / wavelength) - 2.0F * crests * life * age)
                           * (gain * push * fading * metal::sqrt(wavelength / radius));
                };
                const bool near = metal::abs(metal::length(offset.value()) - radius) < 3.0F * half_width;
                return draw.z < chance && age > 0.0F && age < 1.0F && near ? spread() : Dual<2>();
            };
            const float pitch = 0.594F * wavelength;
            const Dual<3> churned = gradient_noise<Dual<3>>(float3(point / pitch, crests * time), branch(seed, 2U));
            const Dual<2> crowded = along(churned, float3(1.0F / pitch, 0.0F, 0.0F), float3(0.0F, 1.0F / pitch, 0.0F)) * crowd;
            return visible * fold(Steps<around.x * around.y * around.z>(), crowded, [&](const uint index, const Dual<2> held) { return held + ring(index); });
        };
        const float lost = hidden * (1.0F - visible * visible);
        const Dual<2> seen = visible > 0.0F && hidden > 0.0F ? rippled() : Dual<2>();
        return seen + Dual<2>(0.0F, float2(0.0F), metal::float2x2(0.0F), lost, lost * steepness);
    }
};

#endif
