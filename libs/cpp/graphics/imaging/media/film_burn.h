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
    float spreading PARAMETER(parameter_unit_micrometer, 0.0F, 1.0E+4F, "Distance heat travels through the film in a second");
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

PRESET Film_burn film_burn_stuck_frame = {.seconds = 6.0F, .heating = 0.42F, .cooling = 0.14F, .beam = 2300.0F, .spreading = 420.0F, .absorption = 0.3F, .unevenness = 0.17F, .tongues = 2600.0F, .failing = {0.2F, 0.45F, 1.0F}, .browning = 1.5F, .boiling = 0.42F, .blister = 270.0F, .blister_spread = 0.48F, .scattering = 1.7F, .swelling = 500.0F, .defocus = 0.3F, .slip = {60.0F, 380.0F}, .shards = 1100.0F, .lamp = {1.0F, 0.93F, 0.75F}, .falloff = 14000.0F};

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
        const float variance = burn.beam * burn.beam + burn.spreading * burn.spreading * held;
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
    float tone;

    auto joined(const Blister next) const -> Blister {
        const bool deeper = next.inside > inside;
        return deeper ? Blister{next.inside, inside, next.radius, next.away, next.tone} : Blister{inside, metal::max(other, next.inside), radius, away, tone};
    }

    auto depth() const -> float {
        const float border = 0.5F * (inside - metal::max(other, -radius));
        return metal::saturate(2.0F * inside * border / metal::max((inside + border) * radius, FLT_MIN));
    }
};

struct Foam {
    float covered;
    float walls;
    float tone;
    float2 lift;
};

static inline auto foam(const Film_heat heat, const float2 at, const float reached, const float packed, const float2 pull, const float focus) -> Foam {
    constexpr uint scales = 3U;
    constexpr float finer = 0.5F;
    constexpr float crowding = 0.7F;
    const Film_burn burn = heat.burn;
    const float pixel = burn.format.pixel;
    const auto stretched = [&](const float2 apart) { return apart - pull * metal::dot(apart, pull); };
    return fold(Steps<scales>(), Foam{0.0F, 0.0F, 0.0F, float2(0.0F)}, [&](const uint scale, const Foam held) {
        const float size = burn.blister * metal::powr(finer, float(scale));
        const float ripe = metal::saturate((reached / burn.boiling - 1.0F - 0.18F * float(scales - 1U - scale)) / 1.0F);
        const float pitch = size / crowding;
        const int2 cell = int2(metal::floor(at / pitch));
        const float2 bent(gradient_noise(1.7F * at / size, branch(heat.field, 11U)), gradient_noise(1.7F * at / size, branch(heat.field, 12U)));
        const Blister found = fold(Steps<9U>(), Blister{-INFINITY, -INFINITY, 1.0F, float2(0.0F), 0.0F}, [&](const uint index, const Blister best) {
            const int2 near = cell + int2(uint2(index % 3U, index / 3U)) - 1;
            const float4 draw = unit_draws(int4(near, int(scale), 0), heat.field);
            const float2 apart = stretched(at + bent * (0.08F * size) - (float2(near) + draw.xy) * pitch);
            const float grown = metal::saturate(2.2F * (metal::mix(ripe * ripe, ripe, 0.35F) * (2.1F + 0.6F * packed) / (1.0F + 0.35F * float(scale)) - draw.w) + 0.25F * packed);
            const float radius = 0.5F * size * metal::exp(burn.blister_spread * metal::clamp(normal_quantile(draw.z), -2.0F, 1.5F)) * metal::sqrt(grown);
            return best.joined({grown > 0.0F ? radius - metal::length(apart) : -INFINITY, -INFINITY, radius, apart, metal::fract(17.0F * draw.w)});
        });
        const float share = field_coverage(-found.inside, pixel + focus) * (1.0F - held.covered);
        const float unsharp = 0.7F * focus / found.radius;
        const float steep = 1.0F - metal::smoothstep(0.1F + 0.25F * found.tone - unsharp, 0.42F + 0.45F * found.tone + unsharp, found.depth());
        const float resolved = metal::saturate(found.radius / (pixel + 0.8F * focus));
        return Foam{held.covered + share, held.walls + share * metal::mix(0.3F, metal::max(steep, 0.45F * metal::fract(5.0F * found.tone) * (1.0F - packed) + 0.3F * packed * found.tone), resolved), held.tone + share * metal::saturate(found.tone + 0.55F * safe_div(found.away.x + found.away.y, found.radius) - 0.7F * metal::exp(-9.0F * metal::length_squared(safe_div(found.away, float2(found.radius)) + 0.2F))), held.lift + share * resolved * steep * safe_div(found.away, float2(found.radius)) * (0.35F * size)};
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
    const float packed = metal::smoothstep(0.735F, 0.8F, reached);
    const float front = metal::exp(-metal::powr(metal::abs(reached - 0.735F) / (0.005F + 0.02F * metal::saturate(0.4F + gradient_noise(at / (0.3F * burn.shards), branch(heat.field, 28U)))), 2.0F));
    const float pitch = burn.shards;
    const int2 cell = int2(metal::floor(at / pitch));
    const float even = metal::mix(1.0F, taken, 0.1F);
    const float2 pieces = fold(Steps<9U>(), float2(0.0F, FLT_MIN), [&](const uint index, const float2 held) {
        const int2 near = cell + int2(uint2(index % 3U, index / 3U)) - 1;
        const float2 site = (float2(near) + unit_draws(int4(near, 0, 7), heat.field).xy) * pitch;
        const float weight = metal::exp(-14.0F * metal::length(at - site) / pitch);
        return held + weight * float2(heat(site, even), 1.0F);
    });
    const float nicked = gradient_noise(at / (0.12F * pitch), branch(heat.field, 21U));
    const float torn = metal::mix(heat(at, even), pieces.x / pieces.y, 0.6F) + 0.004F * nicked;
    const float membrane = metal::smoothstep(0.84F, 0.92F, torn);
    const float apart = metal::length(at);
    const float soft = metal::smoothstep(0.08F, 0.5F, reached);
    const auto buckled = [&](const uint stream) { return gradient_noise(at / (0.9F * pitch), branch(heat.field, stream)) + 0.45F * gradient_noise(at / (0.38F * pitch), branch(heat.field, stream + 2U)); };
    const float2 buckle(buckled(16U), buckled(17U));
    const float2 folded = at + 0.22F * pitch * buckle;
    const float reach = metal::max(metal::length(folded), FLT_MIN);
    const float3 around(1.5F * folded / reach, reach / (6.0F * pitch));
    const float across = gradient_noise(around, branch(heat.field, 5U)) * reach / (1.5F * (16.0F + 60.0F * metal::max(buckle.y, 0.0F)));
    const float crease = metal::smoothstep(0.4F, 0.62F, reached) * metal::smoothstep(0.02F, 0.25F, gradient_noise(1.3F * around, branch(heat.field, 6U))) * (0.55F + 1.5F * across) * metal::exp(-across * across);
    const float2 pulled = at + 1.8F * pitch * buckle;
    const float2 pull = metal::normalize(pulled + FLT_MIN) * metal::sqrt(0.55F * metal::smoothstep(0.78F, 0.96F, reached) * metal::saturate(0.5F + 1.6F * buckle.y) * metal::smoothstep(0.1F * burn.beam, 0.6F * burn.beam, metal::length(pulled)));
    const float focus = 0.6F * burn.swelling * burn.defocus * soft * metal::abs(gradient_noise(at / (3.0F * pitch), branch(heat.field, 20U)));
    const Foam froth = foam(heat, at, reached, packed, pull, focus);
    const float ripe = metal::saturate(reached);
    const float2 moved = place - (float2(burn.slip) * ripe * ripe + froth.lift + 0.45F * burn.swelling * soft * buckle) / pixel;
    const float out = burn.swelling * metal::smoothstep(0.05F, 0.45F, reached);
    const float4 seen = gathered(moved, 0.5F * out * burn.defocus / pixel);
    const float3 dyes = metal::clamp(-metal::log10(metal::max(unpremultiply_translucent(seen).rgb, FLT_MIN)), 0.0F, 3.0F);
    const float3 failing(burn.failing);
    const auto crusted = [&](const float size, const uint stream) { return gradient_noise(at / size, branch(heat.field, stream)); };
    const float mottled = crusted(0.62F * burn.blister, 8U) + 0.7F * crusted(0.24F * burn.blister, 9U) + 0.6F * crusted(0.09F * burn.blister, 10U);
    const float grain = crusted(0.035F * burn.blister, 25U) + 0.8F * crusted(0.09F * burn.blister, 26U);
    const float3 kept = float3(0.08F, 0.3F, 0.24F) + float3(0.92F, 0.7F, 0.76F) / (1.0F + metal::exp((reached * (1.0F + 0.3F * mottled * metal::smoothstep(0.35F, 1.1F, reached / burn.boiling)) - failing) / (0.13F * failing + FLT_MIN)));
    const float3 gelatin = float3(0.0F, 0.55F, 0.7F) * (packed * (0.15F + 1.9F * froth.tone)) + burn.browning * float3(0.0F, 0.29F, 1.35F) * metal::smoothstep(0.2F, 0.85F, reached) * (1.0F - 0.55F * froth.covered * (1.0F - froth.tone));
    const float walls = burn.scattering * froth.walls * (1.0F - membrane);
    const float window = metal::smoothstep(0.3F, 0.9F, froth.covered - froth.walls);
    const float band = burn.scattering * packed * (0.95F - 0.9F * window * (1.0F - membrane) + 1.2F * membrane);
    const float lip = metal::smoothstep(0.96F - 0.16F * metal::max(buckle.y, 0.0F), 0.995F, torn);
    const float thinned = 0.6F * metal::smoothstep(0.08F, 0.4F, gradient_noise(at / (0.4F * pitch), branch(heat.field, 27U)));
    const float bead = metal::exp(-metal::powr(metal::abs(torn - 0.993F) / 0.006F, 2.0F));
    constexpr float3 scorched(0.75F, 1.7F, 2.2F);
    const float haze = soft * (0.12F + 0.2F * buckle.x) + 0.42F * metal::powr(metal::smoothstep(0.45F, 0.76F, reached), 2.0F);
    const float3 film = metal::exp10(-(dyes * kept + gelatin + scorched * metal::max(haze + walls + band * (1.0F - 0.88F * lip) * (1.0F - thinned) + 0.28F * soft * grain + 0.9F * front + 0.7F * bead + 0.36F * burn.scattering * crease, 0.0F)));

    const float slope = metal::max(apart, 0.4F * burn.beam) / heat.variance;
    const float strand = metal::abs(gradient_noise(at / (1.3F * pitch), branch(heat.field, 23U))) * pitch / 11.0F;
    const float drawn_out = metal::exp(-strand * strand) * metal::smoothstep(0.2F, 0.3F, gradient_noise(at / (2.0F * pitch), branch(heat.field, 24U))) * metal::smoothstep(1.35F, 1.1F, torn);
    const float open = metal::smoothstep(0.0F, 1.0F, 0.5F + 0.4F * (torn - 1.0F) / (slope * pixel)) * (1.0F - 0.9F * drawn_out);
    const float3 bare = float3(burn.lamp) * metal::exp(-0.5F * metal::dot(at, at) / (burn.falloff * burn.falloff));
    const float curl = 14.0F + 420.0F * metal::max(gradient_noise(0.7F * at / pitch, branch(heat.field, 15U)), 0.0F);
    const float skin = metal::exp(-metal::max(torn - 1.0F, 0.0F) / (slope * curl));
    return float4(metal::mix(film, bare * metal::exp10(-skin * float3(0.08F, 0.35F, 0.95F)), open) * seen.a, seen.a);
}
#endif
