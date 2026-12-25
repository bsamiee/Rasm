#pragma once

#include "../../shading/hash.h"
#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "emulsions.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Film_burn {
    Film_format format;
    metal_grid_origin origin MEANING("Pixel of the frame at the first pixel of the picture");
    packed_float2 frame PARAMETER(parameter_unit_micrometer, 1000.0F, 3.0E+5F, "Width and height of the frame on the film");
    packed_float2 center PARAMETER(parameter_unit_micrometer, -1.0E+5F, 1.0E+5F, "Hottest place of the lamp from the middle of the frame");
    float seconds PARAMETER(parameter_unit_second, 0.0F, 1.0E+4F, "Time the frame has stood still before the lamp") USUAL(0.0F, 20.0F);
    float heating PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Heat the lamp gives its hottest place each second, 1 being the heat that opens the base") USUAL(0.05F, 1.0F);
    float cooling PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Share of its heat the film loses each second") USUAL(0.0F, 0.5F);
    float beam PARAMETER(parameter_unit_micrometer, 100.0F, 1.0E+5F, "Deviation of the lamp's spot on the film") USUAL(1.0E+3F, 1.0E+4F);
    float spreading PARAMETER(parameter_unit_micrometer, 0.0F, 1.0E+4F, "Distance heat travels through the film in the first second");
    float absorption PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the heat that dark parts of the picture take and clear parts let pass");
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of the heat from place to place") USUAL(0.0F, 0.4F);
    float tongues PARAMETER(parameter_unit_micrometer, 10.0F, 1.0E+5F, "Distance over which it deviates");
    packed_float3 failing PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Heat at which half of the cyan, magenta and yellow dye is gone");
    float browning PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density gelatin takes in blue by the time the base opens");
    float boiling PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Heat at which the emulsion starts to blister");
    float blister PARAMETER(parameter_unit_micrometer, 1.0F, 5000.0F, "Median diameter of the largest blisters");
    float blister_spread PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Deviation of the logarithm of that diameter");
    float scattering PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density of a steep blister wall, which throws light past the lens");
    float swelling PARAMETER(parameter_unit_micrometer, 0.0F, 5000.0F, "Height the film swells out of focus before it goes");
    float defocus PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Blur for each um out of focus, the reciprocal of the f-number");
    packed_float2 slip PARAMETER(parameter_unit_micrometer, -1.0E+5F, 1.0E+5F, "Travel of the softened picture in the gate by the time the base opens");
    float shards PARAMETER(parameter_unit_micrometer, 10.0F, 1.0E+5F, "Size of the pieces the base tears away in");
    packed_float3 lamp MEANING("Light of the bare lamp against clear film, linear");
    float falloff PARAMETER(parameter_unit_micrometer, 100.0F, 1.0E+6F, "Deviation of that light over the frame");
    metal_seed_parameters seed;
} Film_burn;

static_assert(sizeof(Film_burn) == 144U && alignof(Film_burn) == 4U);

// --- [VALUES] --------------------------------------------------------------------------

PRESET Film_burn film_burn_stuck_frame = {.seconds = 6.0F, .heating = 0.42F, .cooling = 0.14F, .beam = 2300.0F, .spreading = 420.0F, .absorption = 0.3F, .unevenness = 0.17F, .tongues = 2600.0F, .failing = {0.2F, 0.45F, 1.0F}, .browning = 1.5F, .boiling = 0.42F, .blister = 270.0F, .blister_spread = 0.32F, .scattering = 1.7F, .swelling = 500.0F, .defocus = 0.3F, .slip = {60.0F, 380.0F}, .shards = 1100.0F, .lamp = {1.0F, 0.93F, 0.75F}, .falloff = 14000.0F};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

#include "../../shading/color.h"
#include "../../shading/fields.h"
#include "../../shading/gradient_noise.h"
#include "../../shading/sampling.h"

struct Film_heat {
    Film_burn burn;
    uint field;
    float given;
    float variance;

    static auto of(const Film_burn burn) -> Film_heat {
        const float held = burn.cooling > 0.0F ? (1.0F - metal::exp(-burn.cooling * burn.seconds)) / burn.cooling : burn.seconds;
        const float variance = burn.beam * burn.beam + burn.spreading * burn.spreading * burn.seconds;
        return {burn, seeded(burn.seed), burn.heating * held * burn.beam * burn.beam / variance, variance};
    }

    auto operator()(const float2 at, const float taken) const -> float {
        const auto drawn = [&](const float finer, const uint stream) { return gradient_noise(finer * at / burn.tongues, branch(field, stream)); };
        const float uneven = drawn(1.0F, 0U) + 0.5F * drawn(2.3F, 1U) + 0.3F * drawn(6.1F, 2U);
        return given * metal::exp(-0.5F * metal::dot(at, at) / variance) * metal::max(1.0F + 1.6F * burn.unevenness * uneven, 0.0F) * metal::mix(1.0F, taken, burn.absorption);
    }
};

struct Blister {
    float inside;
    float other;
    float radius;
    float2 away;

    auto joined(const Blister next) const -> Blister {
        const bool deeper = next.inside > inside;
        return deeper ? Blister{next.inside, inside, next.radius, next.away} : Blister{inside, metal::max(other, next.inside), radius, away};
    }

    auto depth() const -> float {
        const float border = 0.5F * (inside - metal::max(other, -radius));
        return metal::saturate(2.0F * inside * border / metal::max((inside + border) * radius, FLT_MIN));
    }
};

struct Shard {
    float2 site;
    float near;
    float next;
};

struct Foam {
    float covered;
    float walls;
    float2 lift;
};

static inline auto foam(const Film_heat heat, const float2 at, const float reached, const float packed) -> Foam {
    constexpr uint scales = 3U;
    constexpr float finer = 0.5F;
    constexpr float crowding = 0.7F;
    const Film_burn burn = heat.burn;
    const float pixel = burn.format.pixel;
    const float2 outward = metal::normalize(at + FLT_MIN);
    const auto stretched = [&](const float2 apart) { return apart - outward * metal::dot(apart, outward) * (0.55F * packed); };
    return fold(Steps<scales>(), Foam{0.0F, 0.0F, float2(0.0F)}, [&](const uint scale, const Foam held) {
        const float size = burn.blister * metal::powr(finer, float(scale));
        const float ripe = metal::saturate((reached / burn.boiling - 1.0F - 0.18F * float(scales - 1U - scale)) / 0.7F);
        const float pitch = size / crowding;
        const int2 cell = int2(metal::floor(at / pitch));
        const float2 bent(gradient_noise(1.7F * at / size, branch(heat.field, 11U)), gradient_noise(1.7F * at / size, branch(heat.field, 12U)));
        const Blister found = fold(Steps<9U>(), Blister{-INFINITY, -INFINITY, 1.0F, float2(0.0F)}, [&](const uint index, const Blister best) {
            const int2 near = cell + int2(uint2(index % 3U, index / 3U)) - 1;
            const float4 draw = unit_draws(int4(near, int(scale), 0), heat.field);
            const float2 apart = stretched(at + bent * (0.08F * size) - (float2(near) + draw.xy) * pitch);
            const float grown = metal::saturate(2.2F * (ripe * (0.85F + 0.9F * packed) / (1.0F + 0.35F * float(scale)) - draw.w) + 0.25F * packed);
            const float radius = 0.5F * size * metal::exp(burn.blister_spread * metal::clamp(normal_quantile(draw.z), -2.0F, 1.5F)) * metal::sqrt(grown);
            return best.joined({grown > 0.0F ? radius - metal::length(apart) : -INFINITY, -INFINITY, radius, apart});
        });
        const float share = field_coverage(-found.inside, pixel) * (1.0F - held.covered);
        const float steep = 1.0F - metal::smoothstep(0.22F, 0.6F, found.depth());
        const float resolved = metal::saturate(found.radius / pixel);
        return Foam{held.covered + share, held.walls + share * metal::mix(0.3F, steep, resolved), held.lift + share * resolved * steep * safe_div(found.away, float2(found.radius)) * (0.35F * size)};
    });
}

template <typename Picture>
static inline auto burned(const Picture picture, const uint2 texel, const Film_burn burn) -> float4 {
    constexpr uint taps = 12U;
    const Film_heat heat = Film_heat::of(burn);
    const float pixel = burn.format.pixel;
    const float2 place = shading::sample_position(texel);
    const float2 at = (place + float2(float(burn.origin.x), float(burn.origin.y))) * pixel - 0.5F * float2(burn.frame) - float2(burn.center);
    const auto gathered = [&](const float2 from, const float radius) {
        return fold(Steps<taps>(), float4(0.0F), [&](const uint tap, const float4 sum) {
            return sum + picture(from + radius * metal::sqrt((float(tap) + 0.5F) / float(taps)) * bearing(math_golden_angle * float(tap)));
        }) / float(taps);
    };
    const float taken = 2.0F * (1.0F - metal::saturate(rec709_luma(gathered(place, 0.12F * burn.tongues / pixel).rgb)));
    const float reached = heat(at, taken);
    const float packed = metal::smoothstep(0.72F, 0.95F, reached);
    const float pitch = burn.shards;
    const int2 cell = int2(metal::floor(at / pitch));
    const Shard shard = fold(Steps<9U>(), Shard{float2(0.0F), INFINITY, INFINITY}, [&](const uint index, const Shard best) {
        const int2 near = cell + int2(uint2(index % 3U, index / 3U)) - 1;
        const float2 site = (float2(near) + unit_draws(int4(near, 0, 7), heat.field).xy) * pitch;
        const float apart = metal::length(at + 0.05F * pitch * metal::sin(5.0F * at.yx / pitch) - site);
        return apart < best.near ? Shard{site, apart, best.near} : Shard{best.site, best.near, metal::min(best.next, apart)};
    });
    const float fold_line = metal::abs(gradient_noise(0.55F * at / pitch, branch(heat.field, 5U))) * pitch / 0.55F;
    const float crease = metal::smoothstep(0.45F, 0.65F, reached) * metal::smoothstep(0.0F, 0.2F, gradient_noise(0.8F * at / pitch, branch(heat.field, 6U))) * metal::exp(-fold_line / 28.0F);
    const float even = metal::mix(1.0F, taken, 0.1F);
    const float2 frayed = at + 26.0F * float2(gradient_noise(at / 260.0F, branch(heat.field, 13U)), gradient_noise(at / 260.0F, branch(heat.field, 14U)));
    const float torn = metal::mix(heat(frayed, even), heat(shard.site, even), 0.6F);
    const float membrane = metal::smoothstep(0.84F, 0.92F, torn);
    const Foam froth = foam(heat, at, reached, packed);
    const float ripe = metal::saturate(reached);
    const float2 moved = place - (float2(burn.slip) * ripe * ripe + froth.lift) / pixel;
    const float out = burn.swelling * metal::smoothstep(0.05F, 0.45F, reached);
    const float4 seen = gathered(moved, 0.5F * out * burn.defocus / pixel);
    const float3 dyes = metal::clamp(-metal::log10(metal::max(unpremultiply_translucent(seen).rgb, FLT_MIN)), 0.0F, 3.0F);
    const float3 failing(burn.failing);
    const float mottled = gradient_noise(at / (0.62F * burn.blister), branch(heat.field, 8U)) + 0.45F * gradient_noise(at / (0.26F * burn.blister), branch(heat.field, 9U));
    const float3 kept = float3(0.06F, 0.16F, 0.16F) + float3(0.94F, 0.84F, 0.84F) / (1.0F + metal::exp((reached * (1.0F + 0.36F * mottled * metal::smoothstep(0.35F, 1.1F, reached / burn.boiling)) - failing) / (0.16F * failing + FLT_MIN)));
    const float3 gelatin = float3(0.0F, 0.55F, 0.7F) * packed + burn.browning * float3(0.0F, 0.2F, 1.1F) * metal::smoothstep(0.2F, 0.85F, reached) * (1.0F - 0.35F * froth.covered);
    const float walls = burn.scattering * froth.walls * (1.0F - membrane);
    const float window = metal::smoothstep(0.3F, 0.9F, froth.covered - froth.walls);
    const float band = burn.scattering * packed * (1.35F - 1.3F * window * (1.0F - membrane) + 1.2F * membrane);
    constexpr float3 scorched(0.75F, 1.7F, 2.2F);
    const float haze = 0.12F * metal::smoothstep(0.1F, 0.4F, reached);
    const float3 film = metal::exp10(-(dyes * kept + gelatin + scorched * (haze + walls + band + 0.6F * burn.scattering * crease)));

    const float slope = metal::max(metal::length(at), 0.4F * burn.beam) / heat.variance;
    const float open = metal::saturate(0.5F + (torn - 1.0F) / (slope * pixel));
    const float3 bare = float3(burn.lamp) * metal::exp(-0.5F * metal::dot(at, at) / (burn.falloff * burn.falloff));
    const float curl = 18.0F + 170.0F * metal::max(gradient_noise(0.7F * at / pitch, branch(heat.field, 15U)), 0.0F);
    const float skin = metal::exp(-metal::max(torn - 1.0F, 0.0F) / (slope * curl));
    return float4(metal::mix(film, bare * metal::exp10(-skin * float3(0.08F, 0.35F, 0.95F)), open) * seen.a, seen.a);
}
#endif
