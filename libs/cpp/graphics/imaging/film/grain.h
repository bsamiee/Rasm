#pragma once

#include "emulsions.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "stocks.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Film_grain {
    Film_frame frame;
    packed_float3 amount MEANING("Grain of the fast, medium and slow crystals against a diffuse densitometer, about 1.3 for dyes and 1.6 for silver in a scan from a collimated lamp. Fast crystals "
                                 "take the faintest light, so they carry the shadows of a negative");
} Film_grain;

typedef struct SUBJECT(pattern) Picture_grain {
    metal_table_texture scan MEANING("Normal scores of a scanned grain as large as the picture, none to draw crystals");
    Film_grain grain;
    Film_granularity crystals MEANING("Crystals of the stock the picture is made of");
    packed_float4 ceiling PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Most image each layer of that stock forms, which film_ceilings gives");
    film_image_code image MEANING("Crystals of that stock that take the dye, the exposed ones in a negative");
    float chroma PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 gives the three layers one grain, 1 each its own");
} Picture_grain;

static_assert(sizeof(Film_grain) == 56U && alignof(Film_grain) == 4U);
static_assert(sizeof(Picture_grain) == 208U && alignof(Picture_grain) == 8U);

#ifdef __METAL_VERSION__

struct Film_noise {
    float pitch;
    uint field;

    [[gnu::always_inline]] auto operator()(const float2 corner) const -> float4 {
        constexpr int widest = 7;
        constexpr uint most = 13U;
        constexpr uint corners = 4U;
        const int finest = int(metal::floor(metal::log2(pitch)));
        const uint halvings = metal::min(uint(metal::max(widest - finest, 0)), most - 1U);
        const float extent = metal::ldexp(pitch, -finest);
        const float2 first = corner * extent;

        struct Drawn {
            float4 sum;
            float variance;
        };

        const Drawn drawn = fold(Steps<corners * most>(corners * (halvings + 1U)), Drawn{float4(0.0F), 0.0F}, [&](const uint index, const Drawn held) {
            const uint halving = index / corners;
            const float scale = metal::ldexp(1.0F, -int(halving));
            const float2 low = first * scale;
            const float2 high = low + extent * scale;
            const float2 parent = metal::floor(0.5F * low) + float2(float(index & 1U), float((index >> 1U) & 1U));
            const auto covered = [&](const float2 cell) { return metal::max(metal::min(high, cell + 1.0F) - metal::max(low, cell), 0.0F); };
            const float2 before = covered(2.0F * parent);
            const float2 after = covered(2.0F * parent + 1.0F);
            const float4 overlap(before.x * before.y, after.x * before.y, before.x * after.y, after.x * after.y);
            const float whole = metal::dot(overlap, float4(1.0F));
            const auto observed = [&] {
                const float4 weight = scale * (overlap - (halving < halvings ? 0.25F * whole : 0.0F)) / (extent * extent * scale * scale);
                const uint level = uint(finest + int(halving)) * uint(film_layer_limit);
                const float4 added =
                    lanes_of<film_layer_limit, float>([&](const int layer) { return metal::dot(weight, normal_quantile(unit_draws(pcg(uint4(uint2(int2(parent)), field, level + uint(layer)))))); });
                return Drawn{held.sum + added, held.variance + metal::length_squared(weight)};
            };
            return whole > 0.0F ? observed() : held;
        });
        return drawn.sum * metal::rsqrt(drawn.variance);
    }
};

struct Crystal_count_distribution {
    float4 population;
    float4 share;
    float size_variance;

    auto spread() const -> float4 { return metal::sqrt(population * share * (1.0F - share + size_variance)); }

    auto binomial_quantile(const int layer, const float draw) const -> float {
        const float crystals = population[layer];
        const float rare = metal::min(share[layer], 1.0F - share[layer]);
        const float odds = rare / (1.0F - rare);
        const float none = metal::exp(crystals * metal::log(1.0F - rare));
        const float rank = share[layer] > 0.5F ? 1.0F - draw : draw;
        const float found = fold(
            Steps<24U>(),
            float3(0.0F, none, none),
            [&](const uint counted, const float3 held) {
                const float next = held.y * odds * metal::max(crystals - float(counted), 0.0F) / float(counted + 1U);
                return float3(float(counted + 1U), next, held.z + next);
            },
            [&](const float3 held) {
                return rank > held.z && held.x < crystals;
            }).x;
        return share[layer] > 0.5F ? crystals - found : found;
    }

    auto operator()(const float4 normal, const uint4 words) const -> float4 {
        constexpr float normal_approximation_variance = 2.0F;
        const float4 mean = population * share;
        const float4 variance = mean * (1.0F - share);
        const float4 skew = safe_div(1.0F - 2.0F * share, metal::sqrt(variance));
        const float4 normal_estimate = metal::max(mean + spread() * (normal + (normal * normal - 1.0F) * skew / 6.0F), 0.0F);
        const bool4 use_binomial = variance < normal_approximation_variance && mean > 0.0F;
        const auto sparse = [&](const float4 rank, const float4 sizes) {
            return lanes_of<film_layer_limit, float>([&](const int layer) {
                const auto weighed = [&](const float count) {
                    const float logarithmic = metal::log(1.0F + safe_div(size_variance, count));
                    return count * metal::exp(sizes[layer] * metal::sqrt(logarithmic) - 0.5F * logarithmic);
                };
                return use_binomial[layer] ? weighed(binomial_quantile(layer, rank[layer])) : normal_estimate[layer];
            });
        };
        return metal::any(use_binomial) ? sparse(normal_survival(-normal), normal_quantile(unit_draws(words))) : normal_estimate;
    }
};

struct Crystal_lattice {
    float spacing;
    float share;
    float size_spread;

    auto operator()(const float2 low, const float2 high, const uint field) const -> float {
        constexpr uint most = 4U;
        const int2 first = int2(metal::floor(low / spacing));
        const uint2 count = uint2(metal::clamp(metal::ceil(high / spacing) - float2(first), 1.0F, float(most)));
        return fold(Steps<most * most>(count.x * count.y), 0.0F, [&](const uint index, const float held) {
            const uint2 cell = uint2(first + int2(uint2(index % count.x, index / count.x)));
            const float4 draw = unit_draws(pcg(uint4(cell, field, 0U)));
            const float2 at = (float2(int2(cell)) + draw.xy) * spacing;
            const bool counted = draw.z < share && metal::all(at >= low && at < high);
            return held + (counted ? metal::exp(size_spread * (normal_quantile(draw.w) - 0.5F * size_spread)) : 0.0F);
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto sample_grain_density(const Film_crystals film, const float4 image, const float2 corner, const Film_grain grain) -> metal::float3x4 {
    constexpr float least_population = 1.0F;
    constexpr float dense_population = 4.0F;
    const Film_frame frame = grain.frame;
    const float2 at = corner + float2(float(frame.origin.x), float(frame.origin.y));
    const uint2 cell = uint2(int2(metal::floor(at)));
    const uint field = branch(frame.draws(0U), uint(frame.index));
    const float pixel = frame.pixel;
    const float area = pixel * pixel;
    const metal::float3x4 shares = film.formed(image);
    const float4 noise = Film_noise{pixel, field}(at);
    const auto density = [&](const int speed) { return safe_div(film.share[speed] * film.ceiling, film.mass[speed]); };
    const auto counts = [&](const int speed) { return Crystal_count_distribution{density(speed) * area, shares[speed], film.size_variance()}; };
    const auto dense = [&](const int speed) { return metal::smoothstep(least_population, dense_population, density(speed) * area); };
    const auto together = [&](const int speed) { return dense(speed) * counts(speed).spread() * film.mass[speed] / area; };
    const float4 fog = metal::sqrt(film.clear(image) / area);
    const metal::float3x4 joined{together(0), together(1), together(2)};
    const float4 whole = metal::sqrt(joined[0] * joined[0] + joined[1] * joined[1] + joined[2] * joined[2] + fog * fog);
    const auto fluctuation = [&](const int speed) {
        const Crystal_count_distribution drawn = counts(speed);
        const float4 mean = drawn.population * drawn.share;
        const float4 part = dense(speed);
        const float4 counted = part * safe_div(joined[speed], whole) * (drawn(noise, pcg(uint4(cell, field, uint(speed)))) - mean);
        const bool4 loose = drawn.population > 0.0F && part < 1.0F;
        const auto placed = [&](const int layer) {
            const uint stream = branch(field, uint(3 * layer + speed) + 1U);
            const auto seen = [&] { return Crystal_lattice{metal::rsqrt(density(speed)[layer]), drawn.share[layer], film.size_spread}(at * pixel, (at + 1.0F) * pixel, stream); };
            return loose[layer] ? metal::sqrt(1.0F - part[layer] * part[layer]) * (seen() - mean[layer]) : 0.0F;
        };
        const float4 change = metal::any(loose) ? counted + lanes_of<film_layer_limit, float>(placed) : counted;
        return change * film.mass[speed] / area;
    };
    const float4 veil = safe_div(fog * fog, whole) * noise;
    return {grain.amount[0] * (fluctuation(0) + veil), grain.amount[1] * fluctuation(1), grain.amount[2] * fluctuation(2)};
}

[[gnu::always_inline]] static inline auto apply_picture_grain(
    const float4 color, const float2 corner, const Film_crystals film, const Film_grain grain, const float chroma, const metal_table_texture scan = {}) -> float4 {
    const Film_frame frame = grain.frame;
    const float pixel = frame.pixel;
    const float3 held = frame.density(unpremultiply(color).rgb);
    const float4 image = metal::min(float4(held, 0.0F), film.ceiling);
    const auto optical_attenuation = [&](const int speed) {
        const float4 cloud = film.cloud(speed) / pixel;
        return metal::rsqrt(1.0F + 4.0F * M_PI_F * cloud * cloud);
    };
    const auto simulated_grain = [&] {
        const metal::float3x4 drawn = sample_grain_density(film, image, corner, grain);
        return (drawn[0] * optical_attenuation(0) + drawn[1] * optical_attenuation(1) + drawn[2] * optical_attenuation(2)).xyz;
    };
    const auto scanned_grain = [&] {
        const metal::float3x4 shares = film.formed(image);
        const auto variance = [&](const int speed) {
            const float4 passed = grain.amount[speed] * optical_attenuation(speed);
            return passed * passed * film.mass[speed] * film.share[speed] * film.ceiling * shares[speed] * (1.0F - shares[speed] + film.size_variance());
        };
        const float4 clear = grain.amount[0] * optical_attenuation(0);
        return metal::sqrt((variance(0) + variance(1) + variance(2) + clear * clear * film.clear(image)) / (pixel * pixel)).xyz * scan.read(uint2(metal::max(corner, 0.0F))).rgb;
    };
    const float3 change = metal::is_null_texture(scan) ? simulated_grain() : scanned_grain();
    const bool3 used = film.ceiling.xyz > 0.0F;
    const float3 shared = metal::dot(change, float3(used)) * metal::rsqrt(metal::dot(float3(used), float3(1.0F)));
    const float3 own = metal::select(float3(change.x), change, used);
    return frame.shown(color, held, held + metal::mix(shared, own, chroma));
}
#endif
