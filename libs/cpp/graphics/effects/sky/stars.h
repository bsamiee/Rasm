#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/effects/effect.h"
#include "graphics/effects/particles/populations.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"

#include "air.h"
#else
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

enum { effect_sky_most_stars = 1048576, effect_star_most_visits = 2048, effect_star_most_cells = 4, effect_star_most_spikes = 64 };

// --- [NIGHT_SKY]

typedef struct SUBJECT(light) effect_sky_star {
    packed_float3 direction MEANING("Unit direction toward it at the equator and equinox of 2000. x points to that equinox and z to the north pole");
    float magnitude PARAMETER(parameter_unit_one, -5.0F, 25.0F, "Brightness to the eye above the air. A star 2.5 less is ten times brighter. -1.46 for Sirius") USUAL(-1.5F, 9.0F);
    float temperature PARAMETER(parameter_unit_kelvin, 1000.0F, 60000.0F, "Temperature of its face, which gives its color") USUAL(3000.0F, 20000.0F);
} effect_sky_star;

typedef struct SUBJECT(light) effect_sky_night {
    packed_float3x3 turn SUPPLIED("Turn of a star's direction into the scene, as effect_sky_bodies gives it");
    uint32_t count SUPPLIED("Stars in the list given, up to effect_sky_most_stars. 0 draws at random as many as the sky holds down to the faintest");
    float faintest PARAMETER(parameter_unit_one, -1.0F, 10.9F, "Magnitude of the faintest star drawn at random. 6.5 is where the eye ends, with 8,800 stars over the whole sky") USUAL(4.0F, 9.0F);
    float gathered PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those of magnitude 4.5 that lie along the Milky Way. Fainter ones crowd it more, twice as much 5 magnitudes on")
        USUAL(0.0F, 0.5F);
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
    shading_random_seed seed;
} effect_sky_night;

static_assert(sizeof(effect_sky_star) == 20U && alignof(effect_sky_star) == 4U);
static_assert(sizeof(effect_sky_night) == 104U && alignof(effect_sky_night) == 4U && __builtin_offsetof(effect_sky_night, count) == 36U);

typedef struct effect_sky_star_counts {
    float first MEANING("Logarithm of the stars brighter than magnitude 0.5");
    float rise MEANING("Its growth with each magnitude there");
    float bend MEANING("Loss of that growth, as the disc of the galaxy ends");
} effect_sky_star_counts;

// --- [STAR_FIELD]

typedef struct SUBJECT(light) effect_star_spread {
#ifdef __METAL_VERSION__
    metal::texture2d<float, metal::access::sample> instrument;
    metal::texture2d<float, metal::access::sample> reach;
#else
    shading_texture_table instrument MEANING("Light an instrument spreads each star over, a share of the whole in each texel, as imaging_diffraction_plan draws it");
    shading_texture_table reach MEANING("Greatest share on each ring of that table or past it, as the same plan gives it. Without it every star is drawn as wide as the table");
#endif
    float instrument_radius PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Half width of that spread, 0 for the halo and spikes below");
    float halo PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light scattered into a halo") USUAL(0.0F, 0.2F);
    float halo_radius PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Radius at which the halo starts to fall") USUAL(0.001F, 0.01F);
    float halo_falloff PARAMETER(parameter_unit_one, 1.0F, 8.0F, "Half the power of distance the halo falls by") USUAL(1.2F, 3.0F);
    float spikes PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light in the spikes") USUAL(0.0F, 0.3F);
    float spike_length PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Distance at which a spike has half its light") USUAL(0.001F, 0.03F);
    float spike_width PARAMETER(parameter_unit_one, 1.0e-6F, INFINITY, "Width of a spike over that of the core") USUAL(0.5F, 2.0F);
    float spike_count PARAMETER(parameter_unit_one, 0.0F, effect_star_most_spikes, "Spikes of each star") USUAL(4.0F, 8.0F);
    float spike_angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of the spikes, one for the whole instrument") USUAL(-3.1415927F, 3.1415927F);
    float floor PARAMETER(parameter_unit_one, 0x1p-126F, INFINITY, "Light under which a star ends") USUAL(1.0e-5F, 1.0e-3F) SUBJECT(quality);
} effect_star_spread;

typedef struct SUBJECT(light) effect_star_field {
    shading_scatter_settings stars MEANING("Places, core radii and central light of the stars, in short sides of the picture from its middle");
    shading_scatter_settings clusters MEANING("Places of the clusters more of them gather in. Size is their radius and gain their count of stars");
    effect_cluster cluster;
    effect_star_spread spread;
    packed_float2 streak PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Distance the field moves while the shutter is open");
    float flight PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Levels of stars flown past while it is open");
    float shutter PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time it stays open, over which twinkling averages out");
    packed_float3 zenith PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Angle from the zenith, its rise along x and y and its value in the middle");
    packed_float3 extinction PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Optical depth of red, green and blue air at the zenith") USUAL(0.0F, 0.5F);
    float twinkle PARAMETER(parameter_unit_stop, 0.0F, INFINITY, "Swing of a star's light at the zenith") USUAL(0.0F, 2.0F);
    float twinkle_rate PARAMETER(parameter_unit_hertz, 0.0F, INFINITY, "Swings each second") USUAL(1.0F, 30.0F);
    float twinkle_color PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Parting of the swings of red and blue for each depth of air past the first");
    float crowding PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Stars of a level a pixel holds before it takes their mean, 0 for never") USUAL(1.0F, 8.0F) SUBJECT(quality);
    uint32_t colors SUPPLIED("Colors of the stars, the first of those given");
    uint32_t gas_colors SUPPLIED("Colors of the gas, which follow them");
    float gas PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light of the gas behind the stars. It follows a noise to lie in clouds") USUAL(0.0F, 1.0F);
    float gas_color PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Place along the colors of the gas, which follows the same noise");
    float dust PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Optical depth of dust before stars and gas") USUAL(0.0F, 4.0F);
    packed_float3 reddening PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Share of that depth red, green and blue light meets") USUAL(0.5F, 1.5F);
    float dimming PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the picture's own light the sky takes");
    float turn PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of stars, clusters and the way they move about the middle of the picture") USUAL(-3.1415927F, 3.1415927F);
} effect_star_field;

#ifndef __METAL_VERSION__

typedef enum __attribute__((enum_extensibility(open))) effect_star_field_role : uint32_t {
    effect_star_field_role_picture MEANING("The scene with the stars before it, premultiplied"),
    effect_star_field_role_scene MEANING("What they are drawn over, premultiplied, which the caller gives. Without it they shine before black"),
    effect_star_field_role_sites MEANING("Places of the stars, for shading_scatter_settings.sites"),
    effect_star_field_role_stream MEANING("Directions they align to, for shading_scatter_settings.stream"),
    effect_star_field_role_cluster_sites MEANING("The same for the clusters"),
    effect_star_field_role_cluster_stream,
    effect_star_field_role_instrument MEANING("Light a telescope spreads a star over, as imaging_diffraction_role_picture holds it"),
    effect_star_field_role_reach MEANING("The most of it on each ring, as imaging_diffraction_role_reach holds it"),
    effect_star_field_role_followed MEANING("First picture the fields read. The others take the roles after it, by their number in the chain")
} effect_star_field_role;

typedef struct effect_star_field_scene {
    effect_star_field field MEANING("Its tables are bound by their roles, or hold textures the caller keeps resident");
    effect_canvas canvas MEANING("Colors of the stars, then those of the gas");
} effect_star_field_scene;

#endif

typedef struct effect_star_shares {
    float core MEANING("Share of its light in the disc of a star");
    float halo;
    float halo_height MEANING("Light in the middle of the halo, over that of the whole star");
    float spike_height MEANING("Light in the middle of a spike, over the same");
} effect_star_shares;

static_assert(sizeof(effect_star_spread) == 56U && alignof(effect_star_spread) == 8U);
static_assert(sizeof(effect_star_field) == 696U && alignof(effect_star_field) == 8U);
static_assert(__builtin_offsetof(effect_star_field, spread) == 544U && __builtin_offsetof(effect_star_field, streak) == 600U && __builtin_offsetof(effect_star_field, gas) == 664U);

// --- [VALUES] --------------------------------------------------------------------------

CONSTANT float effect_sky_star_support = 3.0F;

PRESET(effect_sky_night, clear) SOURCE(
    "Stars that crowd the Milky Way, counted in Gaia DR3 to magnitude 11 (doi.org/10.1051/0004-6361/202243940). Airglow, zodiacal light, spread and twinkling are estimated") = {
    .turn = {.c0 = {1.0F, 0.0F, 0.0F}, .c1 = {0.0F, 1.0F, 0.0F}, .c2 = {0.0F, 0.0F, 1.0F}},
    .faintest = 6.5F,
    .gathered = 0.31F,
    .color = 1.0F,
    .spread = 1.5e-4F,
    .twinkle = 0.6F,
    .twinkle_rate = 8.0F,
    .twinkle_color = 0.3F,
    .airglow = 1.2e-4F,
    .zodiacal = 1.7e-4F,
    .starlight = 2.5e-4F
};

PRESET(effect_sky_star_counts, counted) SOURCE("Within 2% of Gaia DR3 to magnitude 10 and 7% above it at 11 (doi.org/10.1051/0004-6361/202243940)") = {.first = 0.865F, .rise = 0.545F, .bend = 0.00533F};

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Angle of the trail a star draws on the equator of the sky while the shutter is open") static inline float effect_sky_star_trail(const effect_sky_night night) {
    return 7.292115e-5F * night.shutter;
}

MEANING("Logarithm to base 10 of the stars over the whole sky that are brighter than a magnitude") static inline float effect_sky_star_count_log(const float magnitude) {
    const float past = magnitude - 0.5F;
    return effect_sky_star_counts_counted.first + past * (effect_sky_star_counts_counted.rise - effect_sky_star_counts_counted.bend * past);
}

static inline float effect_star_light(const float size, const float gain) { return 6.2831853F * size * size * gain; }

static inline effect_star_shares effect_star_shared(const effect_star_spread spread, const float size) {
    const float width = __builtin_fmaxf(spread.spike_width, __FLT_MIN__) * size;
    const float lit = spread.spike_count * (1.5707964F * spread.spike_length) * (2.5066283F * width);
    const float spikes = lit > 0.0F ? spread.spikes : 0.0F;
    const float halo = spread.halo_radius > 0.0F && spread.halo_falloff > 1.0F ? spread.halo : 0.0F;
    const float middle = halo > 0.0F ? (spread.halo_falloff - 1.0F) / (3.1415927F * spread.halo_radius * spread.halo_radius) : 0.0F;
    const effect_star_shares shares = {1.0F - halo - spikes, halo, halo * middle, lit > 0.0F ? spikes / lit : 0.0F};
    return shares;
}

MEANING("Farthest a star shows from its middle before its light falls to the floor, by the halo and spikes of its spread") [[gnu::always_inline]] static inline float effect_star_modeled_reach(
    const effect_star_spread spread, const float size, const float gain, const float pixel) {
    const effect_star_shares shares = effect_star_shared(spread, size);
    const float light = effect_star_light(size, gain) / spread.floor;
    const float squared = size * size + pixel * pixel;
    const float core = __builtin_sqrtf(squared * 2.0F * __builtin_logf(__builtin_fmaxf(light * shares.core / (6.2831853F * squared), 1.0F))) + pixel;
#ifdef __METAL_VERSION__
    const float halo = shares.halo > 0.0F ? spread.halo_radius * metal::sqrt(metal::precise::powr(metal::max(light * shares.halo_height, 1.0F), 1.0F / spread.halo_falloff) - 1.0F) : 0.0F;
#else
    const float halo = shares.halo > 0.0F ? spread.halo_radius * __builtin_sqrtf(__builtin_powf(__builtin_fmaxf(light * shares.halo_height, 1.0F), 1.0F / spread.halo_falloff) - 1.0F) : 0.0F;
#endif
    const float spikes = spread.spike_length * __builtin_sqrtf(__builtin_fmaxf(light * shares.spike_height, 1.0F) - 1.0F);
    return __builtin_fmaxf(core, __builtin_fmaxf(halo, spikes));
}

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

[[gnu::nothrow]] MEANING("Whether a pixel of a layer of this extent can visit every place the field asks for, both in points and the texel being one pixel. Past that the picture would miss stars. "
                         "Where not, the refusal names the control to change, its value and the nearest one that passes. "
                         "Ask with a crowding of 0 where the density follows a field, as a level crowded at the density the record states is walked where the field lowers it") bool
effect_star_field_fits(const effect_star_field* field, packed_float2 extent, packed_float2 texel, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Pass that draws a field of stars over a picture") size_t effect_star_field_plan(
    const effect_star_field_scene* scene, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant metal::float3x3 galactic_axes(
    float3(-0.0548755604F, -0.8734370902F, -0.4838350155F), float3(0.4941094279F, -0.4448296300F, 0.7469822445F), float3(-0.8676661490F, -0.1980763734F, 0.4559837762F));

// --- [TYPES] ---------------------------------------------------------------------------

struct Star_picture {
    metal::texture2d<float, metal::access::sample> instrument;
    float2 extent;
    float2 texel;

    static auto of(const effect_star_spread spread) -> Star_picture {
        const float2 extent = float2(texture_extent(spread.instrument));
        return {spread.instrument, extent, 2.0F * spread.instrument_radius / extent};
    }

    auto density() const -> float { return safe_div(1.0F, texel.x * texel.y); }

    auto position(const float2 offset) const -> float2 { return offset / texel + metal::floor(0.5F * extent) + 0.5F; }

    auto wide(const float pixel) const -> float2 { return metal::max(pixel - texel, 0.0F) / texel; }

    auto mass(const float2 at) const -> float3 { return metal::all(at > 0.0F && at < extent) ? instrument.sample(edge_linear, at).rgb : float3(0.0F); }

    auto still(const float2 offset, const float pixel) const -> float3 {
        constexpr uint side = 4U;
        const float2 center = position(offset);
        const float2 spread = wide(pixel);
        const uint2 count = metal::select(uint2(1U), uint2(side), spread > 0.0F);
        const float2 step = spread / float(side);
        const uint taps = count.x * count.y;
        const float3 sum = fold(Steps<side * side>(taps), float3(0.0F), [&](const uint tap, const float3 held) {
            const float2 place = count.x == 1U ? float2(0.0F, float(tap)) : float2(tap % side, tap / side);
            return held + mass(center + (place - 0.5F * float(side - 1U)) * step);
        });
        return sum * (density() / float(taps));
    }

    [[gnu::noinline]] auto drawn_out(const float radius, const float2 offset, const float2 along, const float span, const float pixel) const -> float3 {
        constexpr uint taps = 32U;
        const float reach = M_SQRT2_F * radius;
        const float middle = -metal::dot(offset, along);
        const float2 center = position(metal::fma(float2(middle), along, offset));
        const float2 axis = reach * along / texel;
        const float2 beside = float2(-along.y, along.x) * wide(pixel);
        const auto rooted = [&](const float at) {
            const float share = metal::clamp((at - middle) / reach, -1.0F, 1.0F);
            return metal::copysign(metal::sqrt(metal::abs(share)), share);
        };
        const float first = rooted(0.0F);
        const float step = (rooted(span) - first) / float(taps);
        const float3 sum = fold(Steps<taps>(step > 0.0F ? taps : 0U), float3(0.0F), [&](const uint index, const float3 held) {
            const float root = first + (float(index) + 0.5F) * step;
            const float across = golden_sequence(index, 0.5F) - 0.5F;
            return held + mass(center + axis * (root * metal::abs(root)) + across * beside) * metal::abs(root);
        });
        return sum * ((2.0F * reach * step / span) * density());
    }
};

struct Star_walk {
    const thread effect_star_field& record;
    float pixel;
    metal::float2x2 turn MEANING("From the axes of the field to those of the picture");

    auto approach() const -> float { return record.stars.flying != 0U ? M_LN2_F * record.flight : 0.0F; }

    auto smear(const float2 place, const Scatter_lattice lattice) const -> float2 {
        return float2(record.streak) * (metal::fast::exp2(record.stars.parallax * lattice.depth) * lattice.scale) + place * approach();
    }

    auto air(const float2 place) const -> float { return air_mass(metal::dot(float3(record.zenith), float3(place, 1.0F))); }

    auto passed(const float air) const -> float3 { return metal::any(float3(record.extinction) > 0.0F) ? metal::exp(-air * float3(record.extinction)) : float3(1.0F); }

    auto recorded() const -> bool { return record.spread.instrument_radius > 0.0F && !metal::is_null_texture(record.spread.instrument); }

    auto reach(const float size, const float gain) const -> float {
        const effect_star_spread spread = record.spread;
        const auto ringed = [&] {
            const float light = effect_star_light(size, gain);
            const float texel = 2.0F * spread.instrument_radius / float(spread.instrument.get_width());
            const auto ranked = [&] {
                return texel * float(partition_point<14U>(0U, spread.reach.get_width(), [&](const uint ring) { return spread.reach.read(uint2(ring, 0U)).r * light > spread.floor * texel * texel; }));
            };
            return metal::is_null_texture(spread.reach) ? spread.instrument_radius : ranked();
        };
        return recorded() ? ringed() + pixel : effect_star_modeled_reach(spread, size, gain, pixel);
    }

    auto core(const float2 offset, const float size) const -> float {
        const auto covered = [&](const float at) { return metal::max(normal_survival((at - 0.5F * pixel) / size) - normal_survival((at + 0.5F * pixel) / size), 0.0F); };
        const float2 apart = metal::abs(offset);
        return covered(apart.x) * covered(apart.y) / (pixel * pixel);
    }

    static auto core(const float2 offset, const float2 along, const float span, const float size) -> float {
        const float middle = metal::dot(offset, along) + 0.5F * span;
        const float mass = normal_survival((metal::abs(middle) - 0.5F * span) / size) - normal_survival((metal::abs(middle) + 0.5F * span) / size);
        const float across = metal::dot(offset, float2(-along.y, along.x)) / size;
        return normal_density(across) * metal::max(mass, 0.0F) / (size * span);
    }

    auto glare(const effect_star_shares shares, const float2 offset, const float span, const float size) const -> float3 {
        const effect_star_spread spread = record.spread;
        constexpr float3 wavelengths(0.61F / 0.55F, 1.0F, 0.465F / 0.55F);
        const float squared = metal::length_squared(offset);
        const auto scattered = [&] {
            const float steepness = spread.halo_falloff - 1.0F;
            const float smeared = 1.0F + span * steepness / (spread.halo_radius * metal::sqrt(M_PI_F * steepness + 1.0F));
            return shares.halo_height * metal::fast::powr(1.0F + squared / (spread.halo_radius * spread.halo_radius), -spread.halo_falloff) / smeared;
        };
        const auto rayed = [&] {
            const float width = spread.spike_width * size;
            const float slenderness = spread.spike_length / width;
            const float smeared = 1.0F + span * metal::log(1.0F + slenderness * slenderness) / (M_PI_F * M_PI_F * spread.spike_length);
            const float cycles = (metal::precise::atan2(offset.y, offset.x) - spread.spike_angle) / math_tau * spread.spike_count;
            const float distance = metal::sqrt(squared);
            const float across = distance * metal::sin(metal::min(metal::abs(cycles - metal::rint(cycles)) * (math_tau / spread.spike_count), M_PI_2_F)) / width;
            const float3 along = distance / (spread.spike_length * wavelengths);
            return shares.spike_height * metal::fast::exp(-0.5F * across * across) / (smeared * wavelengths * (1.0F + along * along));
        };
        return float3(shares.halo_height > 0.0F ? scattered() : 0.0F) + (shares.spike_height > 0.0F ? rayed() : float3(0.0F));
    }

    template <typename Tint>
    [[gnu::always_inline]] auto light(const Scatter_element star, const float2 offset, const float2 smear, const float radius, const Tint tint) const -> float3;

    template <typename Read, typename Read_cluster, typename Tint>
    [[gnu::always_inline]] auto operator()(const float2 at, const Read read, const Read_cluster read_cluster, const Tint tint) const -> float3;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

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
    return shading_spectrum_thermal{.temperature = temperature, .optical_depth = INFINITY}(Wavelengths{float4(shading_air_light_daylit.wavelengths), float4(0.0F)});
}

static inline auto star_light(const effect_sky_star star, const float color) -> float4 {
    constexpr float one_lux = -13.98F;
    const float4 white = with_luminance(float4(shading_air_light_daylit.irradiance), 1.0F);
    const float4 hue = metal::max(metal::mix(white, with_luminance(glowing(star.temperature), 1.0F), color), 0.0F);
    return with_luminance(hue, metal::exp10(-0.4F * (star.magnitude - one_lux)));
}

// --- [PLACES]

SOURCE("Shares of orange, white and blue stars by magnitude, fitted to counts in Gaia DR3 to 11 (doi.org/10.1051/0004-6361/202243940)")

static inline auto star_drawn(const constant effect_sky_night& night, const uint index) -> effect_sky_star {
    constexpr float brightest = -1.5F;
    constexpr float thickness = 0.2F;
    const auto numbered = [](const float count_log) {
        const effect_sky_star_counts law = effect_sky_star_counts_counted;
        const float past = count_log - law.first;
        return 0.5F + 2.0F * past / (law.rise + metal::sqrt(metal::max(metal::fma(law.rise, law.rise, -4.0F * law.bend * past), 0.0F)));
    };
    const auto heated = [](const float draw, const float magnitude) {
        constexpr metal::array<float, 7> temperatures{{3000.0F, 3900.0F, 5300.0F, 6000.0F, 7300.0F, 10000.0F, 25000.0F}};
        const auto fallen = [magnitude](const float from, const float width) {
            const float past = metal::max(magnitude - from, 0.0F) / width;
            return metal::exp(-past * past);
        };
        const float cool = metal::mix(0.43F, 0.46F, metal::saturate((magnitude - 4.0F) / 2.5F));
        const float white = 0.21F * fallen(6.5F, 4.6F);
        const float blue = metal::min(0.235F * fallen(4.0F, 3.12F) + 0.077F * metal::max(4.0F - magnitude, 0.0F), 0.35F);
        const float yellow = 0.25F * (1.0F - cool - white - blue);
        const metal::array<float, 7> shares{{0.0F, 0.11F, cool, cool + yellow, cool + 4.0F * yellow, 1.0F - blue, 1.0F}};
        return fold(Steps<6U>(), temperatures[0], [&](const uint step, const float held) {
            const float share = metal::saturate((draw - shares[step]) / (shares[step + 1U] - shares[step]));
            return draw > shares[step] ? metal::exp2(metal::mix(metal::log2(temperatures[step]), metal::log2(temperatures[step + 1U]), share)) : held;
        });
    };
    const uint field = seeded(night.seed);
    const float4 place = unit_draws(field, index, 0U);
    const float4 kind = unit_draws(field, index, 1U);
    const float magnitude = metal::max(numbered(effect_sky_star_count_log(night.faintest) + metal::log10(kind.y)), brightest);
    const float gathered = night.gathered * (1.0F + 0.194F * (magnitude - 4.5F));
    const float height = kind.x < gathered ? metal::sin(metal::clamp(thickness * metal::log(place.x / (1.0F - place.x)), -M_PI_2_F, M_PI_2_F)) : 2.0F * place.x - 1.0F;
    const float3 galactic(metal::sqrt(1.0F - height * height) * bearing(math_tau * place.y), height);
    return {packed_float3(galactic_axes * galactic), magnitude, heated(kind.z, magnitude)};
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
        constexpr float3 ecliptic_pole(0.0F, -0.3977772F, 0.9174821F);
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
    return with_luminance(lines, night.airglow) * metal::rsqrt(1.0F - shell * shell * (1.0F - ray.y * ray.y)) + with_luminance(float4(shading_air_light_daylit.irradiance), night.zodiacal) * zodiacal()
           + stars;
}

// --- [SPREAD]

template <typename Tint>
[[gnu::always_inline]] inline auto Star_walk::light(const Scatter_element star, const float2 offset, const float2 smear, const float radius, const Tint tint) const -> float3 {
    const effect_star_spread spread = record.spread;
    const float length = metal::length(smear);
    const bool moving = length > pixel * metal::sqrt(FLT_EPSILON);
    const float2 delta = moving ? segment_offset(offset, -smear, float2(0.0F)) : offset;
    const float squared = metal::length_squared(delta);
    const auto shone = [&]() __attribute__((always_inline)) {
        const float edge = 1.0F - squared / (radius * radius);
        const auto modeled = [&] {
            const effect_star_shares shares = effect_star_shared(spread, star.size);
            const float width = metal::length(float2(star.size, pixel * metal::rsqrt(12.0F)));
            const float middle = moving ? core(offset, smear / length, length, width) : core(offset, star.size);
            return shares.core * middle + glare(shares, delta, length, star.size) * (edge * edge);
        };
        const auto pictured = [&] {
            const Star_picture picture = Star_picture::of(spread);
            return (moving ? picture.drawn_out(spread.instrument_radius, offset, smear / length, length, pixel) : picture.still(offset, pixel)) * (edge * edge);
        };
        const float depth = air(turn * star.site);
        const float3 swung = record.twinkle > 0.0F ? star_twinkle(record, record.stars.time, star.key, depth) : float3(1.0F);
        return tint(star.draw.x) * passed(depth) * swung * (recorded() ? pictured() : modeled()) * (effect_star_light(star.size, star.gain) * star.share);
    };
    return squared < radius * radius && star.gain > 0.0F ? shone() : float3(0.0F);
}

template <typename Read, typename Read_cluster, typename Tint>
[[gnu::always_inline]] inline auto Star_walk::operator()(const float2 at, const Read read, const Read_cluster read_cluster, const Tint tint) const -> float3 {
    constexpr float widest = float(effect_star_most_cells);
    const shading_scatter_settings elements = record.stars;
    const float remaining = metal::max(1.0F - metal::max(approach(), 0.0F), FLT_EPSILON);
    const auto radius = [&](const float size, const float gain, const Scatter_lattice lattice) { return metal::min(reach(size, gain), widest * lattice.pitch); };
    const auto reached = [&](const float size, const float gain, const Scatter_lattice lattice) { return metal::min(radius(size, gain, lattice) / remaining, widest * lattice.pitch); };
    const auto sweep = [&](const Scatter_lattice lattice) {
        const float2 whole = smear(at, lattice) / remaining;
        return whole * metal::min(1.0F, safe_div(widest * lattice.pitch, metal::length(whole), 1.0F));
    };
    const auto lit = [&](const float3 held, const Scatter_element star, const float2 offset, const Scatter_lattice lattice) {
        return held + light(star, turn * offset, turn * smear(star.site, lattice), radius(star.size, star.gain, lattice), tint);
    };
    const Scatter drawn(elements);
    const auto mean = [&](const Scatter_lattice level) {
        const float2 moments = drawn.moments(level);
        return drawn.tint(level, tint) * (moments.x * moments.y);
    };
    const auto averaged = [&](const float3 held, const float count, const Scatter_lattice lattice, const float3 color) {
        const Scatter_numbers there = read(elements, at);
        const float2 values = metal::max(float2(there.size, there.gain), 0.0F);
        return held + color * passed(air(turn * at)) * (count * lattice.scale * lattice.scale * effect_star_light(values.x, values.y));
    };
    const Population_view view{at, pixel * pixel, record.crowding};
    return Population{{elements, record.clusters, record.cluster}}.fold<effect_star_most_visits>(view, reached, read, read_cluster, float3(0.0F), lit, mean, averaged, sweep);
}

// --- [DRAWING]

template <typename Layer, typename Element>
[[gnu::always_inline]] static inline auto drawn(const thread effect_star_field& record, const Layer_site<Layer> at, const Element elements) -> float4 {
    const Site site = at;
    const float side = site.side();
    const metal::float2x2 turn = rotation(record.turn);
    const auto color = [&](const uint index) { return site.light(index).rgb; };
    const auto inked = [&](const uint begins, const uint count, const float draw) {
        const auto interpolated = [&] {
            const uint last = count - 1U;
            const float place = metal::saturate(draw) * float(last);
            const uint first = metal::min(uint(place), last);
            const float3 near = color(begins + first);
            return first < last ? metal::mix(near, color(begins + first + 1U), place - float(first)) : near;
        };
        return count != 0U ? interpolated() : float3(0.0F);
    };
    const auto tint = [&](const float draw) { return inked(0U, record.colors, draw); };
    const auto read = [&](const uint first) __attribute__((always_inline)) { return elements.scatter(first, site.middle(), side * turn); };
    const auto shone = [&] {
        return Star_walk{record, site.pixel() / side, turn}(
            site.centered() / side * turn, read(__builtin_offsetof(effect_star_field, stars)), read(__builtin_offsetof(effect_star_field, clusters)), tint);
    };
    const auto glowing = [&] { return record.gas * inked(record.colors, record.gas_colors, record.gas_color); };
    const float3 light = (record.colors > 0U ? shone() : float3(0.0F)) + (record.gas > 0.0F ? glowing() : float3(0.0F));
    const float3 seen = record.dust > 0.0F ? light * metal::exp(-record.dust * float3(record.reddening)) : light;
    const float4 under = site.linear(site.color);
    return site.shown(float4((1.0F - record.dimming) * under.rgb + under.a * seen, under.a));
}

#endif
