#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#include "primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#elif defined(__cplusplus) && __STDC_HOSTED__
#include <algorithm>
#include <numbers>
#include <ranges>
#endif

// --- [VALUES] --------------------------------------------------------------------------

CONSTANT float shading_weather_wind_height = 10.0F;
CONSTANT float shading_weather_surface_layer = 100.0F;
CONSTANT float shading_weather_air_heat_capacity = 1004.0F;
CONSTANT float shading_weather_trace = 0.05F;

#if defined(__METAL_VERSION__) || (defined(__cplusplus) && __STDC_HOSTED__)

namespace graphics::shading::rain {

CONSTANT float wavelength = 0.053F;
CONSTANT float spreading = 0.18F;
CONSTANT float half_width = 0.5F * wavelength;
CONSTANT uint32_t landings = 8U;
CONSTANT float life = 1.0F - 1.0F / float(landings);
CONSTANT float reach = half_width + spreading * life + 3.0F * half_width;
CONSTANT float widest = 0.008F;

}

#endif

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

// --- [RINGS]

typedef struct shading_weather_rings {
    float least;
    float mean_excess;
    float chance;
    float gain;
    float crowd;
    float hidden;
    uint32_t seed;
#if defined(__METAL_VERSION__) || (defined(__cplusplus) && __STDC_HOSTED__)
    static auto of(shading_weather_precipitation fall) -> shading_weather_rings;
#endif
#ifdef __METAL_VERSION__
    auto operator()(float2 point, float time, float footprint = 0.0F) const -> Dual<2>;
#endif
} shading_weather_rings;

static_assert(sizeof(shading_weather_wind) == 32U && alignof(shading_weather_wind) == 4U && __builtin_offsetof(shading_weather_wind, gust_length) == 20U);
static_assert(sizeof(shading_weather_level) == 24U && alignof(shading_weather_level) == 4U && __builtin_offsetof(shading_weather_level, wind) == 12U);
static_assert(sizeof(shading_weather_precipitation) == 20U && alignof(shading_weather_precipitation) == 4U);
static_assert(sizeof(shading_weather_spell) == 72U && __builtin_offsetof(shading_weather_spell, seconds) == 52U && sizeof(shading_weather_storm) == 580U && alignof(shading_weather_storm) == 4U);
static_assert(sizeof(shading_weather_drops) == 8U && sizeof(shading_weather_pace) == 8U && sizeof(shading_weather_approach) == 12U);
static_assert(sizeof(shading_weather_rings) == 28U && alignof(shading_weather_rings) == 4U);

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
    const float above = SCALAR(fmax)(height, 0.0F);
    const float share = PRECISE(log)(1.0F + above / wind.roughness) / PRECISE(log)(1.0F + shading_weather_wind_height / wind.roughness);
    const packed_float3 found = {share * wind.velocity.x, share * wind.velocity.y, share * wind.velocity.z};
    return found;
}

static inline packed_float3 shading_weather_wind_between(
    const shading_weather_wind wind, const shading_weather_level below, const shading_weather_level above, const float ground, const float height) {
    const float top = above.height - ground;
    const float bottom = below.height - ground;
    const float base = SCALAR(fmax)(bottom, shading_weather_surface_layer);
    const packed_float3 near = bottom > shading_weather_surface_layer ? below.wind : shading_weather_wind_at(wind, shading_weather_surface_layer);
    const float share = top > base ? SCALAR(fmin)((height - base) / (top - base), 1.0F) : 1.0F;
    const packed_float3 mixed = {near.x + share * (above.wind.x - near.x), near.y + share * (above.wind.y - near.y), near.z + share * (above.wind.z - near.z)};
    return height <= shading_weather_surface_layer || top <= shading_weather_surface_layer ? shading_weather_wind_at(wind, height) : mixed;
}

#ifndef __METAL_VERSION__
#pragma clang unsafe_buffer_usage begin

static inline uint32_t shading_weather_level_after(
    const shading_weather_level* _Nullable COUNTED_BY(count) const levels __attribute__((noescape)), const uint32_t count, const float base, const float height) {
    uint32_t first = 0U;
    uint32_t last = count;
    while (first < last) {
        const uint32_t middle = first + (last - first) / 2U;
        const bool lower = levels[middle].height - base <= height;
        first = lower ? middle + 1U : first;
        last = lower ? last : middle;
    }
    return first;
}

MEANING("Air at a height above sea level, interpolated between levels. Uses the nearest level beyond the ends and reports NaN readings for an empty profile") static inline shading_weather_level
shading_weather_level_at(const shading_weather_level* _Nullable COUNTED_BY(count) const levels __attribute__((noescape)), const uint32_t count, const float height) {
    const uint32_t next = shading_weather_level_after(levels, count, 0.0F, height);
    const float missing = __builtin_nanf("");
    const shading_weather_level empty = {height, missing, missing, {missing, missing, missing}};
    const shading_weather_level below = next > 0U ? levels[next - 1U] : count > 0U ? levels[0] : empty;
    const shading_weather_level above = next < count ? levels[next] : below;
    const float span = above.height - below.height;
    const float share = span > 0.0F ? (height - below.height) / span : 0.0F;
    const packed_float3 wind = {below.wind.x + share * (above.wind.x - below.wind.x), below.wind.y + share * (above.wind.y - below.wind.y), below.wind.z + share * (above.wind.z - below.wind.z)};
    const shading_weather_level met = {
        below.height + share * span, below.temperature + share * (above.temperature - below.temperature), below.dew_point + share * (above.dew_point - below.dew_point), wind
    };
    return met;
}

static inline packed_float3 shading_weather_wind_aloft(
    const shading_weather_wind wind, const shading_weather_level* _Nullable COUNTED_BY(count) const levels __attribute__((noescape)), const uint32_t count, const float height) {
    if (count <= 1U) {
        return shading_weather_wind_at(wind, height);
    }
    const uint32_t below = shading_weather_level_after(levels + 1U, count - 2U, levels[0].height, height);
    return shading_weather_wind_between(wind, levels[below], levels[below + 1U], levels[0].height, height);
}

#pragma clang unsafe_buffer_usage end
#else
template <typename Levels>
static inline auto shading_weather_wind_aloft(const shading_weather_wind wind, const Levels levels, const uint count, const float height) -> packed_float3 {
    const auto between = [&] {
        const uint next = partition_point(1U, count - 1U, [&](const uint row) { return levels[row].height - levels[0].height <= height; });
        return shading_weather_wind_between(wind, levels[next - 1U], levels[next], levels[0].height, height);
    };
    return count > 1U ? between() : shading_weather_wind_at(wind, height);
}
#endif

// --- [SIZES]

static inline shading_weather_drops shading_weather_drops_of(const shading_weather_precipitation fall, const shading_weather_form form) {
    const bool snow = form == shading_weather_form_snow;
    const float rate = fall.rate * (snow ? fall.frozen : 1.0F - fall.frozen);
    const float level = PRECISE(log)(SCALAR(fmax)(rate, shading_weather_trace));
    const float share = SCALAR(fmin)(rate / shading_weather_trace, 1.0F);
    const shading_weather_drops drops = {snow ? share * 3.8e6F * PRECISE(exp)(-0.87F * level) : share * 8.0e6F, (snow ? 2550.0F : 4100.0F) * PRECISE(exp)((snow ? -0.48F : -0.21F) * level)};
    return drops;
}

static inline float shading_weather_drop_count(const shading_weather_drops drops, const float least, const float most) {
    return drops.crowding / drops.slope * (PRECISE(exp)(-drops.slope * least) - PRECISE(exp)(-drops.slope * most));
}

static inline float shading_weather_flake_width(const float melted) {
    const float grown = melted > 0.0F ? 49.19F * PRECISE(exp)(1.4437F * PRECISE(log)(melted)) : 0.0F;
    return SCALAR(fmax)(grown, melted);
}

// --- [FALL]

static inline float shading_weather_fall_speed(const shading_weather_form form, const float melted) {
    if (form == shading_weather_form_rain) {
        return melted < 0.0005F ? 4000.0F * melted : 9.65F - 10.3F * PRECISE(exp)(-600.0F * melted);
    }
    const float width = shading_weather_flake_width(melted);
    return width > 0.0F ? 0.8F * PRECISE(exp)(0.16F * PRECISE(log)(1000.0F * width)) : 0.0F;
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
    const float rain = SCALAR(fmax)(rate, shading_weather_trace);
#ifdef __METAL_VERSION__
    return 0.2222222F * metal::powr(rain, -0.1111111F);
#else
    return 0.2222222F * __builtin_powf(rain, -0.1111111F);
#endif
}

MEANING("Speed at which what falls through still air comes down where the air rises, in m/s. A strong updraft holds it back and never carries it away") static inline float shading_weather_descent(
    const float speed, const float rising) {
    return SCALAR(fmax)(speed - rising, 0.05F);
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
    const shading_weather_approach approach = {{mean * carried.x, mean * carried.z}, SCALAR(sqrt)(SCALAR(fmax)(excess, 0.0F))};
    return approach;
}

MEANING("Water a face takes over what level ground takes, from what falls at a slant. Its normal is stated along the axes of the wind") static inline float shading_weather_received(
    const packed_float2 slant, const packed_float3 normal) {
    return SCALAR(fmax)(normal.y - slant.x * normal.x - slant.y * normal.z, 0.0F);
}

// --- [THAW]

MEANING("Water that melts out of lying snow in m/s, by the enhanced temperature index of Pellicciotti et al. 2005, for sunlight the snow keeps in W/m2") static inline float shading_weather_thaw(
    const float air, const float kept) {
    const float over = SCALAR(fmax)(air - 273.15F, 0.0F);
    return SCALAR(fmin)(over, 1.0F) * (0.05F * over + 0.0094F * kept) / 3.6e6F;
}

// --- [VISIBILITY]

static inline float shading_weather_extinction(const shading_weather_precipitation fall) {
    const shading_weather_drops rain = shading_weather_drops_of(fall, shading_weather_form_rain);
    const shading_weather_drops snow = shading_weather_drops_of(fall, shading_weather_form_snow);
    const float dropped = 0.5F * math_tau * rain.crowding / (rain.slope * rain.slope * rain.slope);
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

#endif

// --- [RINGS]

#if defined(__METAL_VERSION__) || (defined(__cplusplus) && __STDC_HOSTED__)

inline auto shading_weather_rings::of(const shading_weather_precipitation fall) -> shading_weather_rings {
    using graphics::shading::rain::landings;
    using graphics::shading::rain::reach;
    using graphics::shading::rain::wavelength;
    constexpr uint32_t widths = 16U;
    constexpr float span = graphics::shading::rain::widest / float(widths);
    constexpr float finest = 0.0005F;
    constexpr float expected = 0.5F * float(landings);
    const shading_weather_drops drops = shading_weather_drops_of(fall, shading_weather_form_rain);
    const auto landed = [&](const float width) {
        const auto above = [&](const float slope) { return PRECISE(exp)(-slope * width) / slope; };
        return drops.crowding * (9.65F * above(drops.slope) - 10.3F * above(drops.slope + 600.0F)) * reach * reach;
    };
    const auto adjusted = [&](const uint32_t, const float width) { return SCALAR(fmax)(finest, width + PRECISE(log)(SCALAR(fmax)(landed(width), __FLT_MIN__) / expected) / drops.slope); };
#ifdef __METAL_VERSION__
    constexpr float circle = M_PI_F;
    constexpr float inverse_root = 0.5F * M_2_SQRTPI_F;
    const float smallest = fold(Steps<4U>(), finest, adjusted);
#else
    constexpr float circle = std::numbers::pi_v<float>;
    constexpr float inverse_root = std::numbers::inv_sqrtpi_v<float>;
    const float smallest = std::ranges::fold_left(std::views::indices(4U), finest, [&](float width, uint32_t at) { return adjusted(at, width); });
#endif
    constexpr float packet = circle * wavelength * graphics::shading::rain::half_width * inverse_root * circle * graphics::shading::rain::life * (45.5625F / 105.0F);
    const float arrivals = landed(smallest);
    const float density = reach * reach * drops.crowding * PRECISE(exp)(-drops.slope * smallest);
    const float pace = density > __FLT_MIN__ ? arrivals * drops.slope / density : 0.0F;
    const auto impact = [&](const uint32_t at, const packed_float2 held) {
        const float width = (float(at) + 0.5F) * span;
        const float speed = shading_weather_fall_speed(shading_weather_form_rain, width);
        const float push = width * width * width * speed;
        const float met = push * push * drops.crowding * PRECISE(exp)(-drops.slope * width) * span;
        const float struck = SCALAR(fmin)(SCALAR(fmax)((width - smallest) / span + 0.5F, 0.0F), 1.0F);
        return packed_float2{held.x + met * speed, held.y + met * (pace * struck)};
    };
#ifdef __METAL_VERSION__
    const packed_float2 struck = fold(Steps<widths>(), packed_float2{}, impact);
#else
    const auto struck = std::ranges::fold_left(std::views::indices(widths), packed_float2{}, [&](packed_float2 held, uint32_t at) { return impact(at, held); });
#endif
    const float raised = 7.26e4F / (1.0F + fall.rate * (1.0F - fall.frozen) / 48.7F);
    const float variance = raised * struck.x;
    return {smallest, 1.0F / drops.slope, SCALAR(fmin)(arrivals / float(landings), 1.0F), SCALAR(sqrt)(raised / packet), SCALAR(sqrt)(SCALAR(fdim)(variance, raised * struck.y)), variance, fall.seed};
}

#endif

#ifdef __METAL_VERSION__

inline auto shading_weather_rings::operator()(const float2 point, const float time, const float footprint) const -> Dual<2> {
    using graphics::shading::rain::half_width;
    using graphics::shading::rain::landings;
    using graphics::shading::rain::life;
    using graphics::shading::rain::reach;
    using graphics::shading::rain::wavelength;
    constexpr float crests = 5.7F;
    constexpr uint side = 3U;
    constexpr uint neighbors = side * side;
    constexpr float wave = math_tau / wavelength;
    constexpr float steepness = wave * wave + 0.5F / (half_width * half_width);
    const float visible = frequency_clamp(footprint / wavelength);
    const auto rippled = [&] {
        const int2 home = int2(metal::floor(point / reach));
        const auto site = [&](const uint at) { return home + int2(uint2(at % side, at / side)) - 1; };
        const auto phases = collected<neighbors>([&](const uint at) { return unit_draws(int3(site(at), 0), seed).x; });
        const auto ring = [&](const uint index) {
            const uint landing = index / neighbors;
            const uint at = index % neighbors;
            const int2 cell = site(at);
            const float start = time + (float(landing) + phases[at]) / float(landings);
            const float cycle = metal::floor(start);
            const float4 draw = unit_draws(int4(cell, int(landing), int(cycle)), branch(seed, 1U));
            const float age = (start - cycle - draw.w / float(landings)) / life;
            const float radius = half_width + graphics::shading::rain::spreading * life * age;
            const float2 offset = point - (float2(cell) + draw.xy) * reach;
            const auto spread = [&] {
                const Dual<2> distance = Dual<2>::rooted(offset, metal::float2x2(1.0F));
                const Dual<2> beyond = distance - radius;
                const float width = least - mean_excess * metal::log(draw.z / chance);
                const float push = width < graphics::shading::rain::widest ? width * width * width * shading_weather_fall_speed(shading_weather_form_rain, width) : 0.0F;
                const float fading = 6.75F * age * (1.0F - age) * (1.0F - age);
                return exp(squared(beyond) * (-0.5F / (half_width * half_width))) * cospi(distance * (2.0F / wavelength) - 2.0F * crests * life * age)
                       * (gain * push * fading * metal::sqrt(wavelength / radius));
            };
            const bool near = metal::abs(metal::length(offset) - radius) < 3.0F * half_width;
            return draw.z < chance && age > 0.0F && age < 1.0F && near ? spread() : Dual<2>();
        };
        const float pitch = 0.594F * wavelength;
        const Dual<3> churned = gradient_noise<Dual<3>>(float3(point / pitch, crests * time), branch(seed, 2U));
        const Dual<2> crowded = along(churned, float3(1.0F / pitch, 0.0F, 0.0F), float3(0.0F, 1.0F / pitch, 0.0F)) * crowd;
        return visible * fold(Steps<neighbors * landings>(), crowded, [&](const uint index, const Dual<2> held) { return held + ring(index); });
    };
    const float lost = hidden * (1.0F - visible * visible);
    const Dual<2> seen = visible > 0.0F && hidden > 0.0F ? rippled() : Dual<2>();
    return seen + Dual<2>(0.0F, float2(0.0F), metal::float2x2(0.0F), lost, lost * steepness);
}

#endif
