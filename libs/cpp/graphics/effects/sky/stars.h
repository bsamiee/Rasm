#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#ifdef __METAL_VERSION__
#include "air.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_sky_most_stars = 1048576 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(light) effect_sky_star {
    packed_float3 direction MEANING("Unit direction toward it at the equator and equinox of 2000. x points to that equinox and z to the north pole");
    float magnitude PARAMETER(parameter_unit_one, -5.0F, 25.0F, "Brightness to the eye above the air. A star 2.5 less is ten times brighter. -1.46 for Sirius") USUAL(-1.5F, 9.0F);
    float temperature PARAMETER(parameter_unit_kelvin, 1000.0F, 60000.0F, "Temperature of its face, which gives its color") USUAL(3000.0F, 20000.0F);
} effect_sky_star;

typedef struct SUBJECT(light) effect_sky_night {
    metal_packed_float3x3 turn SUPPLIED("Turn of a star's direction into the scene, as effect_sky_bodies gives it");
    uint32_t count SUPPLIED("Stars in the list given, up to effect_sky_most_stars. 0 draws at random as many as the sky holds down to the faintest");
    float faintest PARAMETER(parameter_unit_one, -1.0F, 10.9F, "Magnitude of the faintest star drawn at random. 6.5 is where the eye ends, with 8,800 stars over the whole sky") USUAL(4.0F, 9.0F);
    float gathered PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those that lie along the Milky Way") USUAL(0.2F, 0.5F);
    float gain PARAMETER(parameter_unit_stop, -16.0F, 16.0F, "Light every star gains") USUAL(0.0F, 6.0F);
    float color PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Share of its own color a star keeps, 0 for white stars") USUAL(0.5F, 2.0F);
    float spread PARAMETER(parameter_unit_radian, 1.0e-6F, 0.05F, "Deviation of a star's image, by the air, the lens and the eye") USUAL(2.0e-5F, 1.0e-3F);
    float twinkle PARAMETER(parameter_unit_stop, 0.0F, 8.0F, "Swing of a star's light at the zenith, more toward the horizon") USUAL(0.0F, 2.0F);
    float twinkle_rate PARAMETER(parameter_unit_hertz, 0.0F, 1000.0F, "Swings each second") USUAL(1.0F, 30.0F);
    float twinkle_color PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Parting of the swings of red and blue for each depth of air past the first");
    float time SUPPLIED("Seconds on the clock of the picture as the shutter closes, which twinkling follows");
    float shutter PARAMETER(parameter_unit_second, 0.0F, 3600.0F, "Time it was open. The turning Earth draws stars into trails, and twinkling averages out") USUAL(0.0F, 30.0F);
    float airglow PARAMETER(parameter_unit_candela_per_square_meter, 0.0F, INFINITY, "Light of the upper air overhead, which grows toward the horizon") USUAL(5.0e-5F, 5.0e-4F);
    float zodiacal PARAMETER(parameter_unit_candela_per_square_meter, 0.0F, INFINITY, "Sunlight on dust between the planets, along their plane a quarter turn from the sun") USUAL(1.0e-4F, 2.0e-4F);
    float starlight PARAMETER(parameter_unit_candela_per_square_meter, 0.0F, INFINITY, "Light of the Milky Way's unseen stars, in the middle of its band") USUAL(1.0e-4F, 5.0e-4F);
    metal_seed_parameters seed;
} effect_sky_night;

static_assert(sizeof(effect_sky_star) == 20U && alignof(effect_sky_star) == 4U);
static_assert(sizeof(effect_sky_night) == 104U && alignof(effect_sky_night) == 4U && __builtin_offsetof(effect_sky_night, count) == 36U);

// --- [PRESETS]

PRESET effect_sky_night effect_sky_night_clear = {
    .turn = {.c0 = {1.0F, 0.0F, 0.0F}, .c1 = {0.0F, 1.0F, 0.0F}, .c2 = {0.0F, 0.0F, 1.0F}},
    .faintest = 6.5F,
    .gathered = 0.35F,
    .color = 1.0F,
    .spread = 1.5e-4F,
    .twinkle = 0.6F,
    .twinkle_rate = 8.0F,
    .twinkle_color = 0.3F,
    .airglow = 1.2e-4F,
    .zodiacal = 1.7e-4F,
    .starlight = 2.5e-4F
};

// --- [OPERATIONS] ----------------------------------------------------------------------

typedef struct effect_sky_star_counts {
    float first MEANING("Logarithm of the stars brighter than magnitude 0.5");
    float rise MEANING("Its growth with each magnitude there");
    float bend MEANING("Loss of that growth, as the disc of the galaxy ends");
} effect_sky_star_counts;

PRESET effect_sky_star_counts effect_sky_counted_stars = {.first = 0.865F, .rise = 0.545F, .bend = 0.00533F};

MEANING("Logarithm to base 10 of the stars over the whole sky that are brighter than a magnitude") static inline float effect_sky_star_count_log(const float magnitude) {
    const float past = magnitude - 0.5F;
    return effect_sky_counted_stars.first + past * (effect_sky_counted_stars.rise - effect_sky_counted_stars.bend * past);
}

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant metal::float3x3 galactic_axes(
    float3(-0.0548755604F, -0.8734370902F, -0.4838350155F), float3(0.4941094279F, -0.4448296300F, 0.7469822445F), float3(-0.8676661490F, -0.1980763734F, 0.4559837762F));
constexpr constant float3 ecliptic_pole(0.0F, -0.3977772F, 0.9174821F);
constexpr constant metal::array<float, 7> star_temperatures{{3000.0F, 3900.0F, 5300.0F, 6000.0F, 7300.0F, 10000.0F, 25000.0F}};

// --- [TWINKLING]

[[gnu::noinline]] static inline auto star_swing(const float time, const float rate, const uint key, const float parting) -> float3 {
    const auto phase = lattice_at(time, rate);
    const float2 step(parting, 0.0F);
    const float middle = perlin_noise(phase, key);
    return parting == 0.0F ? float3(middle) : float3(perlin_noise(phase.shifted(-step), key), middle, perlin_noise(phase.shifted(step), key));
}

template <typename Stars>
[[gnu::always_inline]] static inline auto star_twinkle(const Stars stars, const float time, const uint key, const float air) -> float3 {
    constexpr float depth_power = 11.0F / 12.0F;
    const float swing = stars.twinkle * metal::powr(air, depth_power) * metal::rsqrt(1.0F + 2.0F * stars.twinkle_rate * stars.shutter);
    const float deviation = swing / noise_reach;
    return metal::exp2(swing * star_swing(time, stars.twinkle_rate, key, stars.twinkle_color * (air - 1.0F)) - 0.5F * M_LN2_F * deviation * deviation);
}

// --- [LIGHT]

static inline auto with_luminance(const float4 spectrum, const float level) -> float4 { return spectrum * (level / luminance(air_seen(spectrum))); }

static inline auto glowing(const float temperature) -> float4 {
    return metal_thermal_emitter{.temperature = temperature, .optical_depth = INFINITY}(Wavelengths{float4(daylit_air.wavelengths), float4(0.0F)});
}

static inline auto star_light(const effect_sky_star star, const float color) -> float4 {
    constexpr float one_lux = -13.98F;
    const float4 white = with_luminance(float4(daylit_air.irradiance), 1.0F);
    const float4 hue = metal::max(metal::mix(white, with_luminance(glowing(star.temperature), 1.0F), color), 0.0F);
    return with_luminance(hue, metal::exp10(-0.4F * (star.magnitude - one_lux)));
}

// --- [PLACES]

static inline auto star_temperature(const float draw, const float magnitude) -> float {
    constexpr float cool = 0.43F;
    constexpr float white = 0.2F;
    const float blue = metal::clamp(0.31F - 0.05F * (magnitude - 3.3F), 0.04F, 0.35F);
    const float yellow = 0.25F * (1.0F - cool - white - blue);
    const metal::array<float, 7> shares{{0.0F, 0.11F, cool, cool + yellow, cool + 4.0F * yellow, 1.0F - blue, 1.0F}};
    return fold(Steps<6U>(), star_temperatures[0], [&](const uint index, const float held) {
        const float share = metal::saturate((draw - shares[index]) / (shares[index + 1U] - shares[index]));
        return draw > shares[index] ? metal::exp2(metal::mix(metal::log2(star_temperatures[index]), metal::log2(star_temperatures[index + 1U]), share)) : held;
    });
}

static inline auto star_magnitude(const float count_log) -> float {
    const effect_sky_star_counts law = effect_sky_counted_stars;
    const float past = count_log - law.first;
    return 0.5F + 2.0F * past / (law.rise + metal::sqrt(metal::max(metal::fma(law.rise, law.rise, -4.0F * law.bend * past), 0.0F)));
}

static inline auto star_drawn(const constant effect_sky_night& night, const uint index) -> effect_sky_star {
    constexpr float brightest = -1.5F;
    constexpr float thickness = 0.2F;
    const uint field = seeded(night.seed);
    const float4 place = unit_draws(field, index, 0U);
    const float4 kind = unit_draws(field, index, 1U);
    const float height = kind.x < night.gathered ? metal::sin(metal::clamp(thickness * metal::log(place.x / (1.0F - place.x)), -M_PI_2_F, M_PI_2_F)) : 2.0F * place.x - 1.0F;
    const float3 galactic(metal::sqrt(1.0F - height * height) * bearing(math_tau * place.y), height);
    const float magnitude = metal::max(star_magnitude(effect_sky_star_count_log(night.faintest) + metal::log10(kind.y)), brightest);
    return {packed_float3(galactic_axes * galactic), magnitude, star_temperature(kind.z, magnitude)};
}

// --- [DARK_SKY]

static inline auto brightest_body(const constant effect_sky_sight& sight) -> float3 {
    return fold(Steps<effect_sky_most_bodies>(sight.count), float4(0.0F, -1.0F, 0.0F, 0.0F), [&](const uint index, const float4 held) {
        const float light = float4(sight.bodies[index].irradiance).y;
        return light > held.w ? float4(float3(sight.bodies[index].direction), light) : held;
    }).xyz;
}

static inline auto night_light(const float3 ray, const float3 sun, const constant effect_sky_night& night, const metal::texture2d<float> galaxy) -> float4 {
    constexpr float shell = 6371.0F / 6461.0F;
    constexpr float4 lines(0.4F, 0.5F, 1.0F, 0.7F);
    constexpr float mean_temperature = 5000.0F;
    const float3 fixed = ray * transform(night.turn);
    const float3 galactic = fixed * galactic_axes;
    const auto zodiacal = [&] {
        const float latitude = metal::asin(metal::saturate(metal::abs(metal::dot(fixed, ecliptic_pole))));
        const float apart = metal::max(1.0F - metal::dot(ray, sun), 0.02F);
        return metal::mix(metal::exp(-latitude / 0.45F), 1.0F, 0.3F) * (0.72F + 0.28F * metal::powr(apart, -1.5F));
    };
    const auto banded = [&] { return float3((0.65F + 0.35F * galactic.x) * metal::exp(-metal::abs(metal::asin(metal::clamp(galactic.z, -1.0F, 1.0F))) / 0.2F) + 0.1F); };
    const auto pictured = [&] {
        const float2 turned(metal::precise::atan2(galactic.y, galactic.x) / math_tau, metal::asin(metal::clamp(galactic.z, -1.0F, 1.0F)) * M_1_PI_F);
        return bilinear(galaxy, (0.5F - turned) * float2(texture_extent(galaxy))).rgb;
    };
    const bool smooth = metal::is_null_texture(galaxy);
    const float3 band = smooth ? banded() : pictured();
    const float4 stars = with_luminance(glowing(mean_temperature), night.starlight) * (smooth ? float4(luminance(band)) : float4(shading_air_shares(packed_float3(band))));
    return with_luminance(lines, night.airglow) * metal::rsqrt(1.0F - shell * shell * (1.0F - ray.y * ray.y)) + with_luminance(float4(daylit_air.irradiance), night.zodiacal) * zodiacal() + stars;
}

#endif
