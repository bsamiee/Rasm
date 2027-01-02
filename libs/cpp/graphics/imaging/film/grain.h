#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"

#include "emulsions.h"
#include "frame.h"
#include "stocks.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) imaging_film_crystals {
    imaging_film_granularity developed MEANING("Crystals as their development leaves them, the shares of a layer adding up to 1");
    packed_float4 ceiling PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Most image each layer forms");
    uint32_t unexposed PARAMETER(parameter_unit_one, 0, 1, "1 where the crystals no light reached take the dye, as in a slide");

#ifdef __METAL_VERSION__
    auto mass(const int speed) const -> float4 {
        return lanes_of<imaging_film_layer_limit, float>([&](const int layer) { return developed.layers[layer].speeds[speed].mass; });
    }

    auto share(const int speed) const -> float4 {
        return lanes_of<imaging_film_layer_limit, float>([&](const int layer) { return developed.layers[layer].speeds[speed].share; });
    }

    auto formed(const float4 image) const -> metal::float3x4 {
        const float4 filled = metal::saturate(safe_div(image, float4(ceiling)));
        const float4 exposed = unexposed != 0U ? 1.0F - filled : filled;
        const float4 waiting = 1.0F - metal::saturate(safe_div(exposed, 2.0F * share(0), float4(1.0F)));
        const float4 late = metal::saturate(safe_div(exposed - 1.0F + 2.0F * share(2), 2.0F * share(2)));
        const float4 fast = 1.0F - waiting * waiting;
        const float4 slow = late * late;
        const float4 medium = metal::saturate(safe_div(exposed - share(0) * fast - share(2) * slow, share(1)));
        const auto taken = [&](const float4 grains) { return unexposed != 0U ? 1.0F - grains : grains; };
        return {taken(fast), taken(medium), taken(slow)};
    }

    auto clear(const float4 image) const -> float4 {
        const float4 fog = lanes_of<imaging_film_layer_limit, float>([&](const int layer) { return developed.layers[layer].fog; });
        return fog * (1.0F - metal::saturate(safe_div(image, float4(ceiling))));
    }

    auto size_variance() const -> float { return metal::exp(developed.size_spread * developed.size_spread) - 1.0F; }
#endif
} imaging_film_crystals;

typedef struct SUBJECT(pattern) imaging_film_grain {
    imaging_film_frame frame SUPPLIED("Film the picture lies on, and where it lies there");
    packed_float3 amount PARAMETER(parameter_unit_one,
        0.0F,
        100.0F,
        "Grain of the fast, medium and slow crystals against a diffuse densitometer, about 1.3 for dyes and 1.6 for silver in a scan from a collimated lamp. Fast crystals take the faintest light, "
        "so they carry the shadows of a negative") USUAL(0.0F, 3.0F);
    imaging_film_crystals crystals MEANING("Crystals of the stage the picture is made on, which imaging_film_crystals_of gives");
} imaging_film_grain;

typedef struct SUBJECT(pattern) imaging_picture_grain {
    shading_texture_table scan MEANING("Normal scores of a scanned grain as large as the picture, none to draw crystals");
    imaging_film_grain grain;
    float chroma PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 gives the three layers one grain, 1 each its own");
} imaging_picture_grain;

static_assert(sizeof(imaging_film_crystals) == 144U && alignof(imaging_film_crystals) == 4U);
static_assert(sizeof(imaging_film_grain) == 212U && alignof(imaging_film_grain) == 4U);
static_assert(sizeof(imaging_picture_grain) == 224U && alignof(imaging_picture_grain) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Masses that give the three cloud radii of one layer, in speed order for a single size per speed and from narrow to wide otherwise") static inline packed_float3 imaging_film_cloud_masses(
    const imaging_film_layer_crystals layer, const float spread) {
    const packed_float3 speeds = {layer.speeds[0].mass, layer.speeds[1].mass, layer.speeds[2].mass};
    const float largest = __builtin_fmaxf(speeds.x, __builtin_fmaxf(speeds.y, speeds.z));
    const float slow = speeds.x > 0.0F || layer.fog > 0.0F ? speeds.x : largest;
    const float medium = speeds.y > 0.0F ? speeds.y : largest;
    const float fast = speeds.z > 0.0F ? speeds.z : largest;
    const float smallest = __builtin_fminf(slow, __builtin_fminf(medium, fast));
    const float middle = __builtin_fmaxf(__builtin_fminf(slow, medium), __builtin_fminf(__builtin_fmaxf(slow, medium), fast));
    const float ratio = middle > 0.0F ? smallest / middle : 0.0F;
    const float deviation = __builtin_sqrtf(spread);
    const float single = 1.0F / (1.0F + spread);
    const float narrow = 1.0F / (1.0F + 1.1F * deviation + 8.5F * spread);
    const packed_float3 mixture = {smallest * (single + (narrow - single) * ratio * ratio), smallest + single * (middle - smallest), middle * (1.0F + 3.0F * deviation) + single * (largest - middle)};
    return spread > 0.0F ? mixture : speeds;
}

[[gnu::always_inline]] static inline float imaging_film_gain(const imaging_film_stage stage, const imaging_film_layer layer) {
    return imaging_film_image(stage.stock.image, stage.development) == imaging_film_image_crystals_unexposed
               ? 1.0F
               : imaging_film_vigor(layer.completion, imaging_film_dose(stage.stock.developer, stage.development));
}

static inline imaging_film_layer_crystals imaging_film_layer_crystals_of(const imaging_film_layer_crystals published, const float gain, const float area) {
    const float whole = published.speeds[0].share + published.speeds[1].share + published.speeds[2].share;
    const float part = whole > 0.0F ? 1.0F / whole : 0.0F;
    const imaging_film_population fast = {.mass = area * gain * published.speeds[0].mass, .share = part * published.speeds[0].share};
    const imaging_film_population medium = {.mass = area * gain * published.speeds[1].mass, .share = part * published.speeds[1].share};
    const imaging_film_population slow = {.mass = area * gain * published.speeds[2].mass, .share = part * published.speeds[2].share};
    const imaging_film_layer_crystals developed = {.speeds = {fast, medium, slow}, .fog = area * gain * gain * published.fog};
    return developed;
}

MEANING("Crystals of a stage as its development leaves them, at their size on that gauge") [[gnu::always_inline]] static inline imaging_film_crystals imaging_film_crystals_of(
    const imaging_film_stage stage) {
    const imaging_film_stock stock = stage.stock;
    const float area = stage.crystal_size * stage.crystal_size;
    const uint32_t unexposed = imaging_film_image(stock.image, stage.development) == imaging_film_image_crystals_unexposed ? 1U : 0U;
    const packed_float4 gain = {
        imaging_film_gain(stage, stock.layers[0]), imaging_film_gain(stage, stock.layers[1]), imaging_film_gain(stage, stock.layers[2]), imaging_film_gain(stage, stock.layers[3])
    };
    const imaging_film_granularity developed = {
        .layers =
            {imaging_film_layer_crystals_of(stock.grain.layers[0], gain.x, area),
                imaging_film_layer_crystals_of(stock.grain.layers[1], gain.y, area),
                imaging_film_layer_crystals_of(stock.grain.layers[2], gain.z, area),
                imaging_film_layer_crystals_of(stock.grain.layers[3], gain.w, area)},
        .size_spread = stock.grain.size_spread,
        .cloud_density = stock.grain.cloud_density,
        .cloud_spread = stock.grain.cloud_spread
    };
    const packed_float4 ceiling = {
        gain.x * imaging_film_ceiling(stock.layers[0].curve),
        gain.y * imaging_film_ceiling(stock.layers[1].curve),
        gain.z * imaging_film_ceiling(stock.layers[2].curve),
        gain.w * imaging_film_ceiling(stock.layers[3].curve)
    };
    const imaging_film_crystals crystals = {.developed = developed, .ceiling = ceiling, .unexposed = unexposed};
    return crystals;
}

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Dye_clouds {
    metal::float3x4 masses;
    float density;
    float spread;

    static auto of(const imaging_film_granularity& grain) -> Dye_clouds {
        const auto layer = [&](const int index) { return float3(imaging_film_cloud_masses(grain.layers[index], grain.cloud_spread)); };
        return {metal::transpose(metal::float4x3(layer(0), layer(1), layer(2), layer(3))), grain.cloud_density, grain.cloud_spread};
    }

    auto radius(const int plane) const -> float4 {
        return lanes_of<imaging_film_layer_limit, float>([&](const int layer) { return imaging_film_cloud_radius(masses[plane][layer], density); });
    }

    auto weights(const float4 mass) const -> metal::float3x4 {
        const float4 frequency_squared = 1.3F * metal::sqrt(metal::saturate(safe_div(4.0F * mass, masses[2], float4(1.0F))));
        const auto amplitude = [&](const float4 q) { return metal::exp(-0.5F * safe_div(log1p(spread * q), float4(spread), q)); };
        const auto response = [&](const int plane) { return metal::exp(-0.5F * frequency_squared * safe_div(masses[plane], mass)); };
        const float4 x = response(0);
        const float4 y = response(1);
        const float4 z = response(2);
        const float4 first = metal::clamp(amplitude(frequency_squared), z, x);
        const float4 outer = safe_div(first - z, x - z, float4(1.0F));
        const auto fourth = [](const float4 value) { return value * value * value * value; };
        const float4 above = metal::mix(fourth(z), fourth(x), outer) - amplitude(4.0F * frequency_squared);
        const float4 gap = (y - z) * (x - y) * (x * x + y * y + z * z + x * y + y * z + z * x);
        const float4 limit = metal::min(safe_div(first - z, y - z), safe_div(x - first, x - y));
        const float4 middle = metal::clamp(safe_div(above, gap), float4(0.0F), metal::saturate(limit));
        const float4 fine = metal::clamp(outer - middle * safe_div(y - z, x - z), float4(0.0F), 1.0F - middle);
        return {fine, middle, 1.0F - middle - fine};
    }

    auto mixed(const thread imaging_film_crystals& film, const metal::float3x4 grain) const -> metal::float3x4 {
        const auto portion = [&](const int speed) {
            const metal::float3x4 fraction = weights(film.mass(speed));
            return metal::float3x4(fraction[0] * grain[speed], fraction[1] * grain[speed], fraction[2] * grain[speed]);
        };
        return portion(0) + portion(1) + portion(2);
    }

    auto attenuation(const float4 mass, const float pixel) const -> float4 {
        const float4 area(density * pixel * pixel);
        const auto combined = [&] {
            const metal::float3x4 fraction = weights(mass);
            const auto pair = [&](const int first, const int second) { return fraction[first] * fraction[second] * safe_div(area, area + masses[first] + masses[second], float4(1.0F)); };
            return metal::sqrt(pair(0, 0) + pair(1, 1) + pair(2, 2) + 2.0F * (pair(0, 1) + pair(0, 2) + pair(1, 2)));
        };
        return spread > 0.0F ? combined() : metal::sqrt(safe_div(area, area + 2.0F * mass, float4(1.0F)));
    }
};

struct Film_noise {
    float pitch;
    uint field;

    auto operator()(const float2 corner) const -> float4 {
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
                const uint level = uint(finest + int(halving)) * uint(imaging_film_layer_limit);
                const float4 added = lanes_of<imaging_film_layer_limit, float>(
                    [&](const int layer) { return metal::dot(weight, normal_quantile(unit_draws(pcg(uint4(uint2(int2(parent)), field, level + uint(layer)))))); });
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
            return lanes_of<imaging_film_layer_limit, float>([&](const int layer) {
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

[[gnu::always_inline]] static inline auto sample_grain_density(const thread imaging_film_grain& grain, const float4 image, const float2 corner) -> metal::float3x4 {
    constexpr float least_population = 1.0F;
    constexpr float dense_population = 4.0F;
    const imaging_film_frame frame = grain.frame;
    const imaging_film_crystals& film = grain.crystals;
    const float4 ceiling = film.ceiling;
    const float2 at = frame.cells(corner);
    const uint2 cell = uint2(int2(metal::floor(at)));
    const uint field = branch(frame.draws(0U), uint(frame.index));
    const float pixel = frame.pixel;
    const float area = pixel * pixel;
    const float size_variance = film.size_variance();
    const metal::float3x4 shares = film.formed(image);
    const float4 noise = Film_noise{pixel, field}(at);
    const auto density = [&](const int speed) { return safe_div(film.share(speed) * ceiling, film.mass(speed)); };
    const auto counts = [&](const int speed) { return Crystal_count_distribution{density(speed) * area, shares[speed], size_variance}; };
    const auto dense = [&](const int speed) { return metal::smoothstep(least_population, dense_population, counts(speed).population); };
    const auto together = [&](const int speed) { return dense(speed) * counts(speed).spread() * film.mass(speed) / area; };
    const metal::float3x4 joined{together(0), together(1), together(2)};
    const float4 fog = metal::sqrt(film.clear(image) / area);
    const float4 whole = metal::sqrt(joined[0] * joined[0] + joined[1] * joined[1] + joined[2] * joined[2] + fog * fog);
    const auto fluctuation = [&](const int speed) {
        const Crystal_count_distribution drawn = counts(speed);
        const float4 mean = drawn.population * drawn.share;
        const float4 part = dense(speed);
        const float4 counted = part * safe_div(joined[speed], whole) * (drawn(noise, pcg(uint4(cell, field, uint(speed)))) - mean);
        const bool4 loose = drawn.population > 0.0F && part < 1.0F;
        const auto placed = [&](const int layer) {
            const uint stream = branch(field, uint(3 * layer + speed) + 1U);
            const auto seen = [&] { return Crystal_lattice{metal::rsqrt(density(speed)[layer]), drawn.share[layer], film.developed.size_spread}(at * pixel, (at + 1.0F) * pixel, stream); };
            return loose[layer] ? metal::sqrt(1.0F - part[layer] * part[layer]) * (seen() - mean[layer]) : 0.0F;
        };
        const float4 change = metal::any(loose) ? counted + lanes_of<imaging_film_layer_limit, float>(placed) : counted;
        return change * film.mass(speed) / area;
    };
    const float4 veil = safe_div(fog * fog, whole) * noise;
    return {grain.amount[0] * (fluctuation(0) + veil), grain.amount[1] * fluctuation(1), grain.amount[2] * fluctuation(2)};
}

[[gnu::always_inline]] static inline auto apply_picture_grain(
    const float4 color, const float2 corner, const thread imaging_film_grain& grain, const float chroma, const shading_texture_table scan = {}) -> float4 {
    const imaging_film_crystals& film = grain.crystals;
    const imaging_film_frame frame = film.unexposed != 0U ? with<&imaging_film_frame::stage>(grain.frame, imaging_film_stage_kind_print) : grain.frame;
    const float4 ceiling = film.ceiling;
    const float pixel = frame.pixel;
    const float4 image = metal::min(float4(frame.density(unpremultiply(color).rgb), 0.0F), ceiling);
    const Dye_clouds clouds = Dye_clouds::of(film.developed);
    const auto optical = [&](const int speed) { return clouds.attenuation(film.mass(speed), pixel); };
    const auto simulated_grain = [&] {
        const metal::float3x4 drawn = sample_grain_density(grain, image, corner);
        return (drawn[0] * optical(0) + drawn[1] * optical(1) + drawn[2] * optical(2)).xyz;
    };
    const auto scanned_grain = [&] {
        const metal::float3x4 shares = film.formed(image);
        const float size_variance = film.size_variance();
        const float4 clear = grain.amount[0] * optical(0);
        const auto variance = [&](const int speed, const float4 passed) {
            return passed * passed * film.mass(speed) * film.share(speed) * ceiling * shares[speed] * (1.0F - shares[speed] + size_variance);
        };
        return metal::sqrt((variance(0, clear) + variance(1, grain.amount[1] * optical(1)) + variance(2, grain.amount[2] * optical(2)) + clear * clear * film.clear(image)) / (pixel * pixel)).xyz
               * texel(scan, int2(metal::floor(corner)), shading_texture_wrap_periodic, shading_texture_wrap_periodic).rgb;
    };
    const float3 change = metal::is_null_texture(scan) ? simulated_grain() : scanned_grain();
    const bool3 used = ceiling.xyz > 0.0F;
    const float3 shared = metal::dot(change, safe_normalize(float3(used)));
    const float3 own = metal::select(float3(change.x), change, used);
    const float slope = frame.stage == imaging_film_stage_kind_camera ? imaging_film_frame::contrast : -1.0F;
    const float3 log_gain = M_LN10_F * slope * metal::mix(shared, own, chroma);
    const float3 gain = metal::precise::tanh(log_gain);
    const float3 light = metal::max(color.rgb, color.a * metal::exp10(-imaging_film_frame::darkest));
    return float4(color.rgb + metal::select(color.rgb, light, gain > 0.0F) * gain, color.a);
}

#endif
