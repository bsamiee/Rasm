#pragma once

#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#ifdef __METAL_VERSION__
#include "air.h"
#include "graphics/effects/effect.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/sequences.h"
#include "stars.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

enum { effect_star_most_visits = 2048, effect_star_most_spikes = 64 };

typedef struct SUBJECT(light) effect_star_spread {
#ifdef __METAL_VERSION__
    metal::texture2d<float, metal::access::sample> instrument;
    metal::texture2d<float, metal::access::sample> reach;
#else
    metal_table_texture instrument MEANING("Light an instrument spreads each star over, a share of the whole in each texel, as imaging_diffraction_plan draws it");
    metal_table_texture reach MEANING("Greatest share on each ring of that table or past it, as the same plan gives it. Without it every star is drawn as wide as the table");
#endif
    float instrument_radius PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Half width of that spread, 0 for the halo and spikes below");
    float halo PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light scattered into a halo") USUAL(0.0F, 0.2F);
    float halo_radius PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Radius at which the halo starts to fall") USUAL(0.001F, 0.01F);
    float halo_falloff PARAMETER(parameter_unit_one, 1.0F, 8.0F, "Half the power of distance the halo falls by") USUAL(1.2F, 3.0F);
    float spikes PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light in the spikes") USUAL(0.0F, 0.3F);
    float spike_length PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Distance at which a spike has half its light") USUAL(0.001F, 0.03F);
    float spike_width PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Width of a spike over that of the core") USUAL(0.5F, 2.0F);
    float spike_count PARAMETER(parameter_unit_one, 0.0F, effect_star_most_spikes, "Spikes of each star") USUAL(4.0F, 8.0F);
    float spike_angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Turn of the spikes, one for the whole instrument");
    float floor PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light under which a star ends") USUAL(1.0e-5F, 1.0e-3F) SUBJECT(quality);
} effect_star_spread;

typedef struct SUBJECT(light) effect_star_field {
    metal_scatter_parameters stars MEANING("Places, core radii and central light of the stars, in short sides of the picture from its middle");
    metal_scatter_parameters clusters MEANING("Places of the clusters more of them gather in. Size is their radius and gain their count of stars");
    metal_cluster_parameters cluster;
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
    float turn PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Turn of stars, clusters and the way they move about the middle of the picture");
} effect_star_field;

static_assert(sizeof(effect_star_spread) == 56U && alignof(effect_star_spread) == 8U);
static_assert(sizeof(effect_star_field) == 696U && alignof(effect_star_field) == 8U);
static_assert(__builtin_offsetof(effect_star_field, spread) == 544U && __builtin_offsetof(effect_star_field, streak) == 600U && __builtin_offsetof(effect_star_field, gas) == 664U);

#ifdef __METAL_VERSION__

struct Star_shares {
    float core;
    float halo;
    float halo_height;
    float spike_height;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REACH]

static inline auto star_shares(const effect_star_spread spread, const float size) -> Star_shares {
    const float width = metal::max(spread.spike_width, FLT_MIN) * size;
    const float lit = spread.spike_count * (0.5F * M_PI_F * spread.spike_length) * (metal::sqrt(math_tau) * width);
    const float spikes = lit > 0.0F ? spread.spikes : 0.0F;
    const float halo = spread.halo_radius > 0.0F && spread.halo_falloff > 1.0F ? spread.halo : 0.0F;
    return {1.0F - halo - spikes, halo, halo * safe_div(spread.halo_falloff - 1.0F, M_PI_F * spread.halo_radius * spread.halo_radius), safe_div(spikes, lit)};
}

static inline auto star_total(const float size, const float gain) -> float { return math_tau * size * size * gain; }

static inline auto star_recorded(const effect_star_spread spread) -> bool { return spread.instrument_radius > 0.0F && !metal::is_null_texture(spread.instrument); }

[[gnu::always_inline]] static inline auto star_reach(const effect_star_spread spread, const float size, const float gain, const float pixel) -> float {
    const float light = star_total(size, gain);
    const auto modeled = [&] {
        const Star_shares shares = star_shares(spread, size);
        const float width = metal::length(float2(size, pixel));
        const float3 heights = metal::max(light * float3(shares.core / (math_tau * width * width), shares.halo_height, shares.spike_height) / spread.floor, 1.0F);
        const float core = width * metal::sqrt(2.0F * metal::log(heights.x)) + pixel;
        const float halo = shares.halo > 0.0F ? spread.halo_radius * metal::sqrt(metal::powr(heights.y, 1.0F / spread.halo_falloff) - 1.0F) : 0.0F;
        const float spikes = spread.spike_length * metal::sqrt(heights.z - 1.0F);
        return metal::max3(core, halo, spikes);
    };
    const auto recorded = [&] {
        const float texel = 2.0F * spread.instrument_radius / float(spread.instrument.get_width());
        const auto ranked = [&] {
            return texel * float(partition_point<14U>(0U, spread.reach.get_width(), [&](const uint ring) { return spread.reach.read(uint2(ring, 0U)).r * light > spread.floor * texel * texel; }));
        };
        return metal::is_null_texture(spread.reach) ? spread.instrument_radius : ranked();
    };
    return star_recorded(spread) ? recorded() + pixel : modeled();
}

// --- [SPREAD]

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

static inline auto star_glare(const effect_star_spread spread, const Star_shares shares, const float2 offset, const float span, const float size) -> float3 {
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

    auto mass(const float2 at) const -> float3 {
        constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
        return metal::all(at > 0.0F && at < extent) ? instrument.sample(linear, at).rgb : float3(0.0F);
    }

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

// --- [LIGHT]

template <typename Color>
static inline auto palette_light(const uint count, const float draw, const Color color) -> float3 {
    const auto interpolated = [&] {
        const uint last = count - 1U;
        const float at = metal::saturate(draw) * float(last);
        const uint first = metal::min(uint(at), last);
        const float3 near = color(first);
        return first < last ? metal::mix(near, color(first + 1U), at - float(first)) : near;
    };
    return count != 0U ? interpolated() : float3(0.0F);
}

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

    template <typename Tint>
    [[gnu::always_inline]] auto light(const Scattered star, const float2 offset, const float2 smear, const float radius, const Tint tint) const -> float3 {
        const effect_star_spread spread = record.spread;
        const float length = metal::length(smear);
        const bool moving = length > pixel * metal::sqrt(FLT_EPSILON);
        const float2 delta = moving ? segment_offset(offset, -smear, float2(0.0F)) : offset;
        const float squared = metal::length_squared(delta);
        const auto shone = [&]() __attribute__((always_inline)) {
            const float edge = 1.0F - squared / (radius * radius);
            const auto modeled = [&] {
                const Star_shares shares = star_shares(spread, star.size);
                const float width = metal::length(float2(star.size, pixel * metal::rsqrt(12.0F)));
                const float core = moving ? star_core(offset, smear / length, length, width) : star_core(offset, star.size, pixel);
                return shares.core * core + star_glare(spread, shares, delta, length, star.size) * (edge * edge);
            };
            const auto recorded = [&] {
                const Star_picture picture = Star_picture::of(spread);
                return (moving ? picture.drawn_out(spread.instrument_radius, offset, smear / length, length, pixel) : picture.still(offset, pixel)) * (edge * edge);
            };
            const float depth = air(turn * star.site);
            const float3 swung = record.twinkle > 0.0F ? star_twinkle(record, record.stars.time, star.key, depth) : float3(1.0F);
            return tint(star.draw.x) * passed(depth) * swung * (star_recorded(spread) ? recorded() : modeled()) * (star_total(star.size, star.gain) * star.share);
        };
        return squared < radius * radius && star.gain > 0.0F ? shone() : float3(0.0F);
    }

    template <typename Read, typename Read_cluster, typename Tint>
    [[gnu::always_inline]] auto operator()(const float2 at, const Read read, const Read_cluster read_cluster, const Tint tint) const -> float3 {
        constexpr float widest = 4.0F;
        const metal_scatter_parameters elements = record.stars;
        const float remaining = metal::max(1.0F - metal::max(approach(), 0.0F), FLT_EPSILON);
        const auto radius = [&](const float size, const float gain, const Scatter_lattice lattice) { return metal::min(star_reach(record.spread, size, gain, pixel), widest * lattice.pitch); };
        const auto reach = [&](const float size, const float gain, const Scatter_lattice lattice) { return metal::min(radius(size, gain, lattice) / remaining, widest * lattice.pitch); };
        const auto sweep = [&](const Scatter_lattice lattice) {
            const float2 whole = smear(at, lattice) / remaining;
            return whole * metal::min(1.0F, safe_div(widest * lattice.pitch, metal::length(whole), 1.0F));
        };
        const auto lit = [&](const float3 held, const Scattered star, const float2 offset, const Scatter_lattice lattice)
                             __attribute__((always_inline)) { return held + light(star, turn * offset, turn * smear(star.site, lattice), radius(star.size, star.gain, lattice), tint); };
        const Scatter_population drawn(elements);
        const auto mean = [&](const Scatter_lattice level) {
            const float2 moments = scatter_moments(drawn, level);
            return scatter_tint(elements, level, tint) * (moments.x * moments.y);
        };
        const auto averaged = [&](const float3 held, const float count, const Scatter_lattice lattice, const float3 color) {
            const Scatter_numbers there = read(elements, at);
            const float2 values = metal::max(float2(there.size, there.gain), 0.0F);
            return held + color * passed(air(turn * at)) * (count * lattice.scale * lattice.scale * star_total(values.x, values.y));
        };
        const Population_view view{at, pixel * pixel, record.crowding};
        return population_fold<effect_star_most_visits>({elements, record.clusters, record.cluster}, view, reach, read, read_cluster, float3(0.0F), lit, mean, averaged, sweep);
    }
};

// --- [DRAWING]

template <typename Layer, typename Element>
[[gnu::always_inline]] static inline auto drawn(const thread effect_star_field& record, const Layer_site<Layer> at, const Effect_elements<Element> elements) -> float4 {
    const Site site = at;
    const float side = site.side();
    const metal::float2x2 turn = rotation(record.turn);
    const auto color = [&](const uint index) __attribute__((always_inline)) { return site.linear(site.colors[index]).rgb; };
    const auto tint = [&](const float draw) __attribute__((always_inline)) { return palette_light(record.colors, draw, color); };
    const auto read = [&](const uint first) __attribute__((always_inline)) { return elements.scatter(first, site.middle(), side * turn); };
    const auto shone = [&] {
        return Star_walk{record, site.pixel / side, turn}(
            site.centered() / side * turn, read(__builtin_offsetof(effect_star_field, stars)), read(__builtin_offsetof(effect_star_field, clusters)), tint);
    };
    const auto glowing = [&] { return record.gas * palette_light(record.gas_colors, record.gas_color, [&](const uint index) { return color(record.colors + index); }); };
    const float3 light = (record.colors > 0U ? shone() : float3(0.0F)) + (record.gas > 0.0F ? glowing() : float3(0.0F));
    const float3 seen = record.dust > 0.0F ? light * metal::exp(-record.dust * float3(record.reddening)) : light;
    const float4 under = site.linear(site.color);
    return site.shown(float4((1.0F - record.dimming) * under.rgb + under.a * seen, under.a));
}

#endif
