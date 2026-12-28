#pragma once

#include "graphics/shading/fields/scatter.h"
#include "parameter.h"
#include "primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

enum { metal_star_budget = 2048, metal_star_most_spikes = 64 };

typedef struct SUBJECT(light) metal_star_parameters {
    metal_population_parameters population MEANING("Places, core radii and central light of the stars");
#ifdef __METAL_VERSION__
    metal::texture2d<float, metal::access::sample> instrument;
#else
    metal_table_texture instrument MEANING("Light an instrument spreads each star over, a share of the whole in each texel and the widest reach of a level of light in the first row's alpha");
#endif
    packed_float2 streak MEANING("Distance the field moves while the shutter is open");
    packed_float3 zenith MEANING("Angle from the zenith in radians, its rise along x and y and its value at the origin");
    packed_float3 extinction MEANING("Optical depth of red, green and blue air at the zenith");
    float flight PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Levels flown past while the shutter is open");
    float instrument_radius PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Half width of the instrument's spread");
    float halo PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light scattered into a halo");
    float halo_radius PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Radius at which the halo starts to fall");
    float halo_falloff PARAMETER(parameter_unit_one, 1.0F, 8.0F, "Half the power of distance the halo falls by");
    float spikes PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light in the spikes");
    float spike_length PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Distance at which a spike has half its light");
    float spike_width PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Width of a spike over that of the core");
    float spike_count PARAMETER(parameter_unit_one, 0.0F, metal_star_most_spikes, "Spikes of each star");
    float spike_angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Turn of the spikes, one for the whole instrument");
    float twinkle PARAMETER(parameter_unit_stop, 0.0F, __FLT_MAX__, "Swing of a star's light at the zenith") USUAL(0.0F, 2.0F);
    float twinkle_rate PARAMETER(parameter_unit_hertz, 0.0F, __FLT_MAX__, "Swings each second") USUAL(1.0F, 30.0F);
    float twinkle_color PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Parting of the swings of red and blue for each air mass past the first");
    float shutter PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time the shutter stays open, over which twinkling averages out");
    float floor PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Light under which a star ends") USUAL(1e-5F, 1e-3F);
    float crowding PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Stars of a level a pixel holds before it takes their mean, 0 for never") USUAL(1.0F, 8.0F);
} metal_star_parameters;

static_assert(sizeof(metal_star_parameters) == 744U && alignof(metal_star_parameters) == 8U);

#ifdef __METAL_VERSION__

struct Star_spread {
    float core;
    float halo;
    float halo_height;
    float spike_height;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COLOR]

template <typename Emission>
static inline auto star_palette(const uint count, const float draw, const Emission emission) -> float3 {
    const auto interpolated = [&] {
        const uint last = count - 1U;
        const float at = metal::saturate(draw) * float(last);
        const uint first = metal::min(uint(at), last);
        const float3 near = emission(first);
        return first < last ? metal::mix(near, emission(first + 1U), at - float(first)) : near;
    };
    return count != 0U ? interpolated() : float3(0.0F);
}

// --- [AIR]

static inline auto air_mass(const float zenith) -> float {
    constexpr float3 kasten_young(0.50572F, 96.07995F, -1.6364F);
    const float angle = metal::clamp(metal::abs(zenith), 0.0F, 0.5F * M_PI_F);
    return 1.0F / (metal::cos(angle) + kasten_young.x * metal::powr(kasten_young.y - angle * (180.0F * M_1_PI_F), kasten_young.z));
}

[[gnu::noinline]] static inline auto star_swing(const float time, const float rate, const uint key, const float parting) -> float3 {
    const auto phase = lattice_at(time, rate);
    const float2 step(parting, 0.0F);
    const float middle = perlin_noise(phase, key);
    return parting == 0.0F ? float3(middle) : float3(perlin_noise(phase.shifted(-step), key), middle, perlin_noise(phase.shifted(step), key));
}

template <typename Stars>
static inline auto star_twinkle(const Stars stars, const float time, const uint key, const float air) -> float3 {
    constexpr float depth_power = 11.0F / 12.0F;
    const float swing = stars.twinkle * metal::powr(air, depth_power) * metal::rsqrt(1.0F + 2.0F * stars.twinkle_rate * stars.shutter);
    const float deviation = swing / noise_reach;
    return metal::exp2(swing * star_swing(time, stars.twinkle_rate, key, stars.twinkle_color * (air - 1.0F)) - 0.5F * M_LN2_F * deviation * deviation);
}

// --- [SPREAD]

static inline auto star_spread(const metal_star_parameters stars, const float size) -> Star_spread {
    const float width = metal::max(stars.spike_width, FLT_MIN) * size;
    const float lit = stars.spike_count * (0.5F * M_PI_F * stars.spike_length) * (metal::sqrt(math_tau) * width);
    const float spikes = lit > 0.0F ? stars.spikes : 0.0F;
    const float halo = stars.halo_radius > 0.0F && stars.halo_falloff > 1.0F ? stars.halo : 0.0F;
    return {1.0F - halo - spikes, halo, halo * safe_div(stars.halo_falloff - 1.0F, M_PI_F * stars.halo_radius * stars.halo_radius), safe_div(spikes, lit)};
}

static inline auto star_light(const float size, const float gain) -> float { return math_tau * size * size * gain; }

static inline auto star_has_instrument(const metal_star_parameters& stars) -> bool { return stars.instrument_radius > 0.0F && !metal::is_null_texture(stars.instrument); }

[[gnu::always_inline]] static inline auto star_reach(const metal_star_parameters stars, const float size, const float gain, const float pixel) -> float {
    const float light = star_light(size, gain);
    const auto modeled = [&] {
        const Star_spread spread = star_spread(stars, size);
        const float width = metal::length(float2(size, pixel));
        const float3 heights = metal::max(light * float3(spread.core / (math_tau * width * width), spread.halo_height, spread.spike_height) / stars.floor, 1.0F);
        const float core = width * metal::sqrt(2.0F * metal::log(heights.x)) + pixel;
        const float halo = spread.halo > 0.0F ? stars.halo_radius * metal::sqrt(metal::powr(heights.y, 1.0F / stars.halo_falloff) - 1.0F) : 0.0F;
        const float spikes = stars.spike_length * metal::sqrt(heights.z - 1.0F);
        return metal::max3(core, halo, spikes);
    };
    const auto recorded = [&] {
        const uint half_width = stars.instrument.get_width() / 2U;
        const float texel = stars.instrument_radius / float(metal::max(half_width, 1U));
        const uint ring = partition_point<14U>(0U, half_width, [&](const uint index) { return stars.instrument.read(uint2(index, 0U)).a * light > stars.floor * texel * texel; });
        return texel * float(ring);
    };
    return star_has_instrument(stars) ? recorded() + pixel : modeled();
}

static inline auto star_core(const float2 offset, const float size, const float pixel) -> float {
    const auto covered = [&](const float at) { return metal::max(normal_survival((at - 0.5F * pixel) / size) - normal_survival((at + 0.5F * pixel) / size), 0.0F); };
    const float2 apart = metal::abs(offset);
    return covered(apart.x) * covered(apart.y) / (pixel * pixel);
}

static inline auto star_core(const float2 offset, const float2 along, const float span, const float size) -> float {
    const float middle = metal::dot(offset, along) + 0.5F * span;
    const float mass = normal_survival((metal::abs(middle) - 0.5F * span) / size) - normal_survival((metal::abs(middle) + 0.5F * span) / size);
    const float across = metal::dot(offset, float2(-along.y, along.x)) / size;
    return normal_density(across) * metal::max(mass, 0.0F) / (size * span);
}

static inline auto star_glare(const metal_star_parameters stars, const Star_spread spread, const float2 offset, const float span, const float size) -> float3 {
    constexpr float3 wavelengths(0.61F / 0.55F, 1.0F, 0.465F / 0.55F);
    const float squared = metal::length_squared(offset);
    const auto scattered = [&] {
        const float steepness = stars.halo_falloff - 1.0F;
        const float smeared = 1.0F + span * steepness / (stars.halo_radius * metal::sqrt(M_PI_F * steepness + 1.0F));
        return spread.halo_height * metal::fast::powr(1.0F + squared / (stars.halo_radius * stars.halo_radius), -stars.halo_falloff) / smeared;
    };
    const auto rayed = [&] {
        const float width = stars.spike_width * size;
        const float slenderness = stars.spike_length / width;
        const float smeared = 1.0F + span * metal::log(1.0F + slenderness * slenderness) / (M_PI_F * M_PI_F * stars.spike_length);
        const float cycles = (metal::precise::atan2(offset.y, offset.x) - stars.spike_angle) / math_tau * stars.spike_count;
        const float distance = metal::sqrt(squared);
        const float across = distance * metal::sin(metal::min(metal::abs(cycles - metal::rint(cycles)) * (math_tau / stars.spike_count), M_PI_2_F)) / width;
        const float3 along = distance / (stars.spike_length * wavelengths);
        return spread.spike_height * metal::fast::exp(-0.5F * across * across) / (smeared * wavelengths * (1.0F + along * along));
    };
    return float3(spread.halo_height > 0.0F ? scattered() : 0.0F) + (spread.spike_height > 0.0F ? rayed() : float3(0.0F));
}

struct Star_picture {
    metal::texture2d<float, metal::access::sample> instrument;
    float2 extent;
    float2 texel;

    static auto of(const metal_star_parameters& stars) -> Star_picture {
        const float2 extent = float2(texture_extent(stars.instrument));
        return {stars.instrument, extent, 2.0F * stars.instrument_radius / extent};
    }

    auto density() const -> float { return safe_div(1.0F, texel.x * texel.y); }

    auto position(const float2 offset) const -> float2 { return offset / texel + 0.5F * extent; }

    auto spread(const float pixel) const -> float2 { return metal::max(pixel - texel, 0.0F) / texel; }

    auto mass(const float2 at) const -> float3 {
        constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
        return metal::all(at > 0.0F && at < extent) ? instrument.sample(linear, at).rgb : float3(0.0F);
    }
};

static inline auto star_recorded(const Star_picture picture, const float2 offset, const float pixel) -> float3 {
    constexpr uint side = 4U;
    const float2 center = picture.position(offset);
    const float2 spread = picture.spread(pixel);
    const uint2 count = metal::select(uint2(1U), uint2(side), spread > 0.0F);
    const float2 step = spread / float(side);
    const uint taps = count.x * count.y;
    const float3 sum = fold(Steps<side * side>(taps), float3(0.0F), [&](const uint tap, const float3 held) {
        const float2 place = count.x == 1U ? float2(0.0F, float(tap)) : float2(tap % side, tap / side);
        return held + picture.mass(center + (place - 0.5F * float(side - 1U)) * step);
    });
    return sum * (picture.density() / float(taps));
}

[[gnu::noinline]] static inline auto star_recorded(const Star_picture picture, const float radius, const float2 offset, const float2 along, const float span, const float pixel) -> float3 {
    constexpr uint taps = 32U;
    const float reach = M_SQRT2_F * radius;
    const float middle = -metal::dot(offset, along);
    const float2 center = picture.position(metal::fma(float2(middle), along, offset));
    const float2 axis = reach * along / picture.texel;
    const float2 beside = float2(-along.y, along.x) * picture.spread(pixel);
    const auto rooted = [&](const float at) {
        const float share = metal::clamp((at - middle) / reach, -1.0F, 1.0F);
        return metal::copysign(metal::sqrt(metal::abs(share)), share);
    };
    const float first = rooted(0.0F);
    const float step = (rooted(span) - first) / float(taps);
    const float3 sum = fold(Steps<taps>(step > 0.0F ? taps : 0U), float3(0.0F), [&](const uint index, const float3 held) {
        const float root = first + (float(index) + 0.5F) * step;
        const float across = golden_sequence(index, 0.5F) - 0.5F;
        return held + picture.mass(center + axis * (root * metal::abs(root)) + across * beside) * metal::abs(root);
    });
    return sum * ((2.0F * reach * step / span) * picture.density());
}

// --- [LIGHT]

static inline auto star_approach(const metal_star_parameters stars) -> float { return stars.population.elements.flying != 0U ? M_LN2_F * stars.flight : 0.0F; }

static inline auto star_smear(const metal_star_parameters stars, const float2 place, const float depth, const float scale) -> float2 {
    return float2(stars.streak) * (metal::fast::exp2(stars.population.elements.parallax * depth) * scale) + place * star_approach(stars);
}

template <typename Tint>
[[gnu::always_inline]] static inline auto star_radiance(
    const metal_star_parameters stars, const Scattered star, const float2 offset, const float2 smear, const float radius, const float pixel, const Tint tint) -> float3 {
    const float length = metal::length(smear);
    const bool moving = length > pixel * metal::sqrt(FLT_EPSILON);
    const float2 delta = moving ? segment_offset(offset, -smear, float2(0.0F)) : offset;
    const float squared = metal::length_squared(delta);
    const auto shone = [&]() __attribute__((always_inline)) {
        const float edge = 1.0F - squared / (radius * radius);
        const auto modeled = [&] {
            const Star_spread spread = star_spread(stars, star.size);
            const float width = metal::length(float2(star.size, pixel * metal::rsqrt(12.0F)));
            const float core = moving ? star_core(offset, smear / length, length, width) : star_core(offset, star.size, pixel);
            return spread.core * core + star_glare(stars, spread, delta, length, star.size) * (edge * edge);
        };
        const auto recorded = [&] {
            const float reach = stars.instrument_radius;
            const Star_picture picture = Star_picture::of(stars);
            return (moving ? star_recorded(picture, reach, offset, smear / length, length, pixel) : star_recorded(picture, offset, pixel)) * (edge * edge);
        };
        const float3 seen = star_has_instrument(stars) ? recorded() : modeled();
        const float air = air_mass(metal::dot(float3(stars.zenith), float3(star.site, 1.0F)));
        const float3 passed = metal::any(float3(stars.extinction) > 0.0F) ? metal::exp(-air * float3(stars.extinction)) : float3(1.0F);
        const float3 swung = stars.twinkle > 0.0F ? star_twinkle(stars, stars.population.elements.time, star.key, air) : float3(1.0F);
        return tint(star.draw.x) * passed * swung * seen * (star_light(star.size, star.gain) * star.share);
    };
    return squared < radius * radius && star.gain > 0.0F ? shone() : float3(0.0F);
}

template <uint Most = metal_star_budget, typename Read, typename Read_cluster, typename Tint>
[[gnu::always_inline]] static inline auto star_field(const metal_star_parameters stars, const float2 at, const float pixel, const Read read, const Read_cluster read_cluster, const Tint tint)
    -> float3 {
    constexpr float widest = 4.0F;
    const metal_scatter_parameters elements = stars.population.elements;
    const auto smeared = [&](const float2 place, const Scatter_lattice lattice) { return star_smear(stars, place, lattice.depth, lattice.scale); };
    const float remaining = metal::max(1.0F - metal::max(star_approach(stars), 0.0F), FLT_EPSILON);
    const auto radius = [&](const float size, const float gain, const Scatter_lattice lattice) { return metal::min(star_reach(stars, size, gain, pixel), widest * lattice.pitch); };
    const auto reach = [&](const float size, const float gain, const Scatter_lattice lattice) { return metal::min(radius(size, gain, lattice) / remaining, widest * lattice.pitch); };
    const auto sweep = [&](const Scatter_lattice lattice) {
        const float2 smear = smeared(at, lattice) / remaining;
        return smear * metal::min(1.0F, safe_div(widest * lattice.pitch, metal::length(smear), 1.0F));
    };
    const auto lit = [&](const float3 held, const Scattered star, const float2 offset, const Scatter_lattice lattice)
                         __attribute__((always_inline)) { return held + star_radiance(stars, star, offset, smeared(star.site, lattice), radius(star.size, star.gain, lattice), pixel, tint); };
    const Scatter_population drawn(elements);
    const auto mean = [&](const Scatter_lattice level) {
        const float2 moments = scatter_moments(drawn, level);
        return scatter_tint(elements, level, tint) * (moments.x * moments.y);
    };
    const auto averaged = [&](const float3 held, const float count, const Scatter_lattice lattice, const float3 light) {
        const Scatter_numbers there = read(elements, at);
        const float2 values = metal::max(float2(there.size, there.gain), 0.0F);
        const float air = air_mass(metal::dot(float3(stars.zenith), float3(at, 1.0F)));
        return held + light * metal::exp(-air * float3(stars.extinction)) * (count * lattice.scale * lattice.scale * star_light(values.x, values.y));
    };
    return population_fold<Most>(stars.population, Population_view{at, pixel * pixel, stars.crowding}, reach, read, read_cluster, float3(0.0F), lit, mean, averaged, sweep);
}
#endif
