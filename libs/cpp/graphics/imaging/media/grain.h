#pragma once

#include "../../shading/hash.h"
#include "../../shading/parameter.h"
#include "emulsions.h"
#ifdef __METAL_VERSION__
#include "../../shading/color.h"
#include "film_stocks.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Film_grain {
    Film_format format;
    metal_grid_origin origin MEANING("Pixel of the frame at the first pixel of the picture");
    metal_seed_parameters seed;
    packed_float3 amount MEANING("Grain of the fast, medium and slow crystals against a diffuse densitometer, about 1.3 for dyes and 1.6 for silver in a scan from a collimated lamp");
} Film_grain;

typedef struct Picture_grain {
    metal_table_texture scan MEANING("Normal scores of a scanned grain as large as the picture, none to draw crystals");
    Film_grain grain;
    film_stock_code stock MEANING("Stock whose crystals the picture is made of");
    float chroma PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 gives the three layers one grain, 1 each its own");
} Picture_grain;

static_assert(sizeof(Picture_grain) == 56U && alignof(Picture_grain) == 8U);
static_assert(sizeof(Film_grain) == 40U && alignof(Film_grain) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

struct Counted_crystals {
    float3 population;
    float3 share;
    float size_variance;

    auto listed(const int layer, const float draw) const -> float {
        const float crystals = population[layer];
        const float rare = metal::min(share[layer], 1.0F - share[layer]);
        const float odds = rare / (1.0F - rare);
        const float none = metal::exp(crystals * metal::log(1.0F - rare));
        const float found = fold(
            Steps<24U>(),
            float3(0.0F, none, none),
            [&](const uint counted, const float3 held) {
                const float next = held.y * odds * metal::max(crystals - float(counted), 0.0F) / float(counted + 1U);
                return float3(float(counted + 1U), next, held.z + next);
            },
            [&](const float3 held) {
                return draw > held.z && held.x < crystals;
            }).x;
        return share[layer] > 0.5F ? crystals - found : found;
    }

    auto operator()(const uint4 words) const -> float3 {
        constexpr float bell_variance = 2.0F;
        const float3 draw = unit_draws(words).xyz;
        const float3 normal = normal_quantile(draw);
        const float3 mean = population * share;
        const float3 variance = mean * (1.0F - share);
        const float3 spread = metal::sqrt(variance + mean * size_variance);
        const float3 skew = safe_div(1.0F - 2.0F * share, metal::sqrt(variance));
        const float3 smooth = metal::max(mean + spread * (normal + (normal * normal - 1.0F) * skew / 6.0F), 0.0F);
        const bool3 few = variance < bell_variance && mean > 0.0F;
        const float3 sizes = metal::sqrt(12.0F * size_variance) * (unit_draws(pcg(words)).xyz - 0.5F);
        const auto sparse = [&](const int layer) {
            const auto weighed = [&](const float count) { return count + metal::sqrt(count) * sizes[layer]; };
            return few[layer] ? weighed(listed(layer, draw[layer])) : smooth[layer];
        };
        return metal::any(few) ? float3(sparse(0), sparse(1), sparse(2)) : smooth;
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

[[gnu::always_inline]] static inline auto film_grain(const Film_crystals film, const float3 dye, const uint2 at, const Film_grain grain) -> metal::float3x3 {
    constexpr float resolved = 2.0F;
    const uint field = seeded(grain.seed);
    const float pixel = grain.format.pixel;
    const float area = pixel * pixel;
    const float3 filled = film.filled(dye);
    const metal::float3x3 shares = Film_crystals::developed(filled);
    const auto formed = [&](const int speed) {
        const float3 mass = film.mass[speed];
        const float3 share = shares[speed];
        const float3 density = safe_div(crystal_shares[speed] * film.ceiling, mass);
        const float3 population = density * area;
        const float3 counted = Counted_crystals{population, share, film.size_variance()}(pcg(uint4(at, field, uint(speed))));
        const auto crystal = [&](const int layer) {
            const uint stream = branch(field, uint(3 * speed + layer));
            const auto seen = [&] { return Crystal_lattice{metal::rsqrt(density[layer]), share[layer], film.size_spread}(float2(at) * pixel, float2(at + 1U) * pixel, stream); };
            return population[layer] > 0.0F && population[layer] < resolved ? seen() : counted[layer];
        };
        const float3 amount = metal::any(population > 0.0F && population < resolved) ? float3(crystal(0), crystal(1), crystal(2)) : counted;
        return (amount - population * share) * mass / area;
    };
    const float3 fog = metal::sqrt(film.fog * (1.0F - filled) / area) * normal_quantile(unit_draws(pcg(uint4(at, field, 3U))).xyz);
    return {grain.amount[0] * (formed(0) + fog), grain.amount[1] * formed(1), grain.amount[2] * formed(2)};
}

static inline auto grained(const float4 color, const uint2 at, const Picture_grain picture) -> float4 {
    const Film_crystals film = Film_crystals::of({film_stock(picture.stock, nullptr), {}});
    const float3 dyes = metal::max(-metal::log10(metal::max(unpremultiply_translucent(color).rgb, FLT_MIN)), 0.0F);
    const float3 dye = metal::min(dyes, film.ceiling);
    const float area = picture.grain.format.pixel * picture.grain.format.pixel;
    const auto softened = [&](const int speed) {
        const float3 cloud = film.cloud(speed) / picture.grain.format.pixel;
        return metal::rsqrt(1.0F + 4.0F * M_PI_F * cloud * cloud);
    };
    const auto drawn = [&] {
        const metal::float3x3 grain = film_grain(film, dye, at + uint2(picture.grain.origin.x, picture.grain.origin.y), picture.grain);
        return grain[0] * softened(0) + grain[1] * softened(1) + grain[2] * softened(2);
    };
    const auto scanned = [&] {
        const float3 filled = film.filled(dye);
        const metal::float3x3 shares = Film_crystals::developed(filled);
        const auto variance = [&](const int speed) {
            const float3 passed = picture.grain.amount[speed] * softened(speed);
            return passed * passed * film.mass[speed] * crystal_shares[speed] * film.ceiling * shares[speed] * (1.0F - shares[speed] + film.size_variance());
        };
        const float3 clear = picture.grain.amount[0] * softened(0);
        return metal::sqrt((variance(0) + variance(1) + variance(2) + clear * clear * film.fog * (1.0F - filled)) / area) * picture.scan.read(at).rgb;
    };
    const float3 change = metal::is_null_texture(picture.scan) ? drawn() : scanned();
    const bool3 used = film.ceiling > 0.0F;
    const float3 shared = metal::dot(change, float3(used)) * metal::rsqrt(metal::dot(float3(used), float3(1.0F)));
    const float3 own = metal::select(float3(change.x), change, used);
    return float4(color.rgb * metal::exp10(-metal::mix(shared, own, picture.chroma)), color.a);
}
#endif
