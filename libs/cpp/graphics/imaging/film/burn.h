#pragma once

#include "emulsions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Film_burn {
    Film_format format;
    metal_grid_origin origin MEANING("Pixel of the frame at the first pixel of the picture");
    packed_float2 frame PARAMETER(parameter_unit_micrometer, 1000.0F, 3.0e+5F, "Width and height of the frame on the film");
    packed_float2 center PARAMETER(parameter_unit_micrometer, -1.0e+5F, 1.0e+5F, "Hottest place of the lamp from the middle of the frame");
    float seconds PARAMETER(parameter_unit_second, 0.0F, 1.0e+4F, "Time the frame has stood still before the lamp") USUAL(0.0F, 20.0F);
    float heating PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Heat the lamp gives its hottest place each second, 1 being the heat that opens the base") USUAL(0.05F, 1.0F);
    float cooling PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Share of its heat the film loses each second") USUAL(0.0F, 0.5F);
    float beam PARAMETER(parameter_unit_micrometer, 100.0F, 1.0e+5F, "Deviation of the lamp's spot on the film") USUAL(1.0e+3F, 1.0e+4F);
    float spreading PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+4F, "Distance heat travels through the film in a second");
    float absorption PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the heat that dark parts of the picture take and clear parts let pass");
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of the heat from place to place") USUAL(0.0F, 0.4F);
    float tongues PARAMETER(parameter_unit_micrometer, 10.0F, 1.0e+5F, "Distance over which it deviates");
    packed_float3 failing PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Heat at which half of the cyan, magenta and yellow dye is gone");
    packed_float3 residue PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of each dye that no heat takes");
    packed_float3 browning PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density of cooked gelatin in red, green and blue");
    packed_float3 soot PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Color of what blocks the light, as density in red, green and blue for a density of 1");
    float crusting PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Deviation of the heat from crust to crust while dyes fail");
    float grain PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Density of the grain a softened emulsion shows");
    float softening PARAMETER(parameter_unit_one, 0.01F, 2.0F, "Heat at which the film softens, buckles and leaves focus");
    float boiling PARAMETER(parameter_unit_one, 0.01F, 2.0F, "Heat at which the emulsion starts to blister");
    float packing PARAMETER(parameter_unit_one, 0.01F, 2.0F, "Heat of the melt front, where blisters press against each other");
    float baring PARAMETER(parameter_unit_one, 0.01F, 2.0F, "Heat at which blisters burst and leave the base");
    float front PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density of the ridge along the melt front");
    float scorch PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density the film takes on its way to that front");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Optical density of the packed foam behind the melt front");
    float clearing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of dye, foam and gelatin that runs off behind the front and leaves clear base");
    float thinning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its density the foam lacks where it is thin");
    float blister PARAMETER(parameter_unit_micrometer, 1.0F, 5000.0F, "Median diameter of the largest blisters");
    float blister_spread PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Deviation of the logarithm of that diameter");
    float fineness PARAMETER(parameter_unit_one, 0.25F, 1.0F, "Size of each finer generation of blisters against the one before");
    float crowding PARAMETER(parameter_unit_one, 0.1F, 1.0F, "Diameter of a blister against the distance between them");
    float stretch PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Share by which blisters lengthen toward the hole");
    float scattering PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density of a steep blister wall, which throws light past the lens");
    float swelling PARAMETER(parameter_unit_micrometer, 0.0F, 5000.0F, "Height the film swells out of focus before it goes");
    float defocus PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Blur for each um out of focus, the reciprocal of the f-number");
    float buckling PARAMETER(parameter_unit_micrometer, 0.0F, 5000.0F, "Distance the buckled film shifts the picture");
    packed_float2 slip PARAMETER(parameter_unit_micrometer, -1.0e+5F, 1.0e+5F, "Travel of the softened picture in the gate by the time the base opens");
    float crease PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density of the wrinkles that run out from the burn");
    float crease_width PARAMETER(parameter_unit_micrometer, 1.0F, 1000.0F, "Width of a wrinkle");
    float shards PARAMETER(parameter_unit_micrometer, 10.0F, 1.0e+5F, "Size of the pieces the base tears away in");
    float facets PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the opening that follows those pieces and not the heat of each place");
    float lip PARAMETER(parameter_unit_micrometer, 0.1F, 5000.0F, "Reach of the thin film that hangs inside the hole");
    float bead PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density of the rolled edge around the hole");
    packed_float3 lamp MEANING("Light of the bare lamp against clear film, linear");
    float falloff PARAMETER(parameter_unit_micrometer, 100.0F, 1.0e+6F, "Deviation of that light over the frame");
    metal_seed_parameters seed;
} Film_burn;

static_assert(sizeof(Film_burn) == 252U && alignof(Film_burn) == 4U);

#ifdef __METAL_VERSION__

struct Film_heating {
    Film_burn burn;
    uint field;
    float held;
    float2 precision;

    static auto time_from_exposure(const float time, const float cooling) -> float {
        const float lost = metal::min(cooling * time, 1.0F - FLT_EPSILON);
        return lost < 0.01F ? time * (1.0F + lost * (0.5F + lost / 3.0F)) : -metal::log(1.0F - lost) / cooling;
    }

    [[gnu::always_inline]] static auto of(const Film_burn burn) -> Film_heating {
        const float held = burn.seconds * shading::survival_integral(burn.cooling * burn.seconds);
        const float node = 0.5F * metal::rsqrt(3.0F);
        const float2 ages(time_from_exposure(held * (0.5F - node), burn.cooling), time_from_exposure(held * (0.5F + node), burn.cooling));
        return {burn, seeded(burn.seed), held, 1.0F / (burn.beam * burn.beam + burn.spreading * burn.spreading * ages)};
    }

    auto radial_exposure(const float2 at) const -> float {
        const float2 density = metal::exp(-0.5F * metal::length_squared(at) * precision);
        return 0.5F * burn.beam * burn.beam * burn.heating * held * metal::dot(precision, density);
    }

    [[gnu::always_inline]] auto operator()(const float2 at, const float absorptance) const -> float {
        const auto drawn = [&](const float finer, const uint stream) { return gradient_noise(finer * at / burn.tongues, branch(field, stream)); };
        const auto uneven = [&] { return drawn(1.0F, 0U) + 0.5F * drawn(2.3F, 1U) + 0.3F * drawn(6.1F, 2U); };
        const float absorbed = metal::mix(1.0F, absorptance, burn.absorption);
        return radial_exposure(at) * absorbed * (burn.unevenness > 0.0F ? metal::max(1.0F + 1.6F * burn.unevenness * uneven(), 0.0F) : 1.0F);
    }

    auto time_above_threshold(const float heat_exposure, const float threshold) const -> float {
        const float share = safe_div(threshold, heat_exposure, 1.0F);
        return share < 1.0F ? metal::max(burn.seconds - time_from_exposure(held * share, burn.cooling), 0.0F) : 0.0F;
    }
};

struct Blister {
    float inside;
    float other;
    float radius;
    float2 away;
    float tone;

    auto retain_nearest(const Blister next) const -> Blister {
        const bool deeper = next.inside > inside;
        return deeper ? Blister{next.inside, inside, next.radius, next.away, next.tone} : Blister{inside, metal::max(other, next.inside), radius, away, tone};
    }

    auto depth() const -> float {
        const float border = 0.5F * (inside - metal::max(other, -radius));
        return metal::saturate(2.0F * inside * border / metal::max((inside + border) * radius, FLT_MIN));
    }
};

struct Blister_layer {
    float covered;
    float walls;
    float tone;
    float2 lift;
};

#endif

// --- [VALUES] --------------------------------------------------------------------------

PRESET Film_burn film_burn_stuck_frame = {
    .seconds = 6.0F,
    .heating = 0.42F,
    .cooling = 0.14F,
    .beam = 2300.0F,
    .spreading = 420.0F,
    .absorption = 0.3F,
    .unevenness = 0.17F,
    .tongues = 2600.0F,
    .failing = {0.2F, 0.45F, 1.0F},
    .residue = {0.08F, 0.3F, 0.24F},
    .browning = {0.0F, 0.44F, 2.0F},
    .soot = {0.75F, 1.7F, 2.2F},
    .crusting = 0.42F,
    .grain = 0.5F,
    .softening = 0.3F,
    .boiling = 0.42F,
    .packing = 0.735F,
    .baring = 0.84F,
    .front = 0.9F,
    .scorch = 0.42F,
    .opacity = 1.65F,
    .clearing = 0.0F,
    .thinning = 0.6F,
    .blister = 270.0F,
    .blister_spread = 0.48F,
    .fineness = 0.5F,
    .crowding = 0.7F,
    .stretch = 0.62F,
    .scattering = 2.0F,
    .swelling = 500.0F,
    .defocus = 0.3F,
    .buckling = 225.0F,
    .slip = {60.0F, 380.0F},
    .crease = 0.72F,
    .crease_width = 24.0F,
    .shards = 1100.0F,
    .facets = 0.6F,
    .lip = 160.0F,
    .bead = 0.7F,
    .lamp = {1.0F, 0.93F, 0.75F},
    .falloff = 14000.0F
};

PRESET Film_burn film_burn_cleared_emulsion = {
    .seconds = 3.0F,
    .heating = 0.42F,
    .cooling = 0.3F,
    .beam = 1350.0F,
    .spreading = 330.0F,
    .absorption = 0.1F,
    .unevenness = 0.07F,
    .tongues = 900.0F,
    .failing = {0.4F, 0.42F, 0.44F},
    .residue = {0.0F, 0.0F, 0.0F},
    .browning = {0.02F, 0.17F, 0.75F},
    .soot = {1.0F, 1.15F, 1.3F},
    .crusting = 0.6F,
    .grain = 0.6F,
    .softening = 0.5F,
    .boiling = 0.2F,
    .packing = 0.36F,
    .baring = 1.8F,
    .front = 1.1F,
    .scorch = 0.5F,
    .opacity = 1.2F,
    .clearing = 1.0F,
    .thinning = 0.5F,
    .blister = 75.0F,
    .blister_spread = 0.7F,
    .fineness = 0.55F,
    .crowding = 0.75F,
    .stretch = 0.3F,
    .scattering = 0.6F,
    .swelling = 260.0F,
    .defocus = 0.3F,
    .buckling = 40.0F,
    .slip = {0.0F, 60.0F},
    .crease = 0.2F,
    .crease_width = 12.0F,
    .shards = 600.0F,
    .facets = 0.4F,
    .lip = 60.0F,
    .bead = 0.7F,
    .lamp = {1.0F, 0.97F, 0.93F},
    .falloff = 4000.0F
};

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BLISTERING]

[[gnu::always_inline]] static inline auto sample_blisters(const thread Film_heating& heat, const float2 at, const float heat_exposure, const float packed, const float2 pull, const float focus)
    -> Blister_layer {
    constexpr uint scales = 3U;
    constexpr uint widest = 32U;
    constexpr float2 limits(-2.0F, 1.5F);
    const thread Film_burn& burn = heat.burn;
    const float pixel = burn.format.pixel;
    const float elongation = 1.0F / (1.0F - metal::dot(pull, pull));
    const float absorption = safe_div(heat_exposure, heat.radial_exposure(at));
    const float window = pixel + focus;
    const float power = 2.0F * burn.blister_spread;
    const float2 tails = normal_survival(limits);
    const float2 shifted = normal_survival(limits - power);
    const float area = elongation * (metal::dot(metal::exp(power * limits), float2(1.0F - tails.x, tails.y)) + metal::exp(0.5F * power * power) * (shifted.x - shifted.y));
    const auto stretched = [&](const float2 apart) { return apart - pull * metal::dot(apart, pull); };
    return fold(Steps<scales>(), Blister_layer{0.0F, 0.0F, 0.0F, float2(0.0F)}, [&](const uint scale, const Blister_layer held) {
        const float size = burn.blister * metal::powr(burn.fineness, float(scale));
        const float onset = burn.boiling * (1.0F + 0.18F * float(scales - 1U - scale));
        const float pitch = size / burn.crowding;
        const float2 bent(gradient_noise(1.7F * at / size, branch(heat.field, 11U)), gradient_noise(1.7F * at / size, branch(heat.field, 12U)));
        const float2 motion = stretched(bent * (0.22F * packed * size));
        const float margin = 0.5F * window + metal::length(motion);
        const float reach = 0.5F * (window + size * metal::exp(burn.blister_spread * limits.y) * elongation) + 0.26F * size * metal::length(bent);
        const int2 first = int2(metal::floor((at - reach) / pitch));
        const uint2 span = uint2(int2(metal::floor((at + reach) / pitch)) - first + 1);
        const auto growth_fraction = [&](const float local, const float begin) { return shading::removed_share(heat.time_above_threshold(local, begin) * burn.heating / onset); };
        const float resolved_scale = metal::smoothstep(1.0F, 3.0F, size * metal::sqrt(area) / window);
        const float mean_growth = growth_fraction(heat_exposure, onset * (0.5F * (0.84F + 1.35F)));
        const float mean_area = 0.25F * M_PI_F * burn.crowding * burn.crowding * area * mean_growth;
        const float mean_cover = shading::removed_share(mean_area);
        const Blister found =
            fold(Steps<widest * widest>(resolved_scale > 0.0F ? span.x * span.y : 0U), Blister{-INFINITY, -INFINITY, 1.0F, float2(0.0F), 0.0F}, [&](const uint index, const Blister best) {
                const int2 near = first + int2(uint2(index % span.x, index / span.x));
                const float4 draw = unit_draws(int4(near, int(scale), 0), heat.field);
                const float2 site = (float2(near) + draw.xy) * pitch;
                const float2 offset = stretched(at + bent * (0.04F * size) - site);
                const float mature = 0.5F * size * metal::exp(burn.blister_spread * metal::clamp(normal_quantile(draw.z), limits.x, limits.y));
                const auto blister = [&] {
                    const float growth = growth_fraction(absorption * heat.radial_exposure(site), onset * metal::mix(0.84F, 1.35F, draw.w));
                    const float2 apart = offset + growth * motion;
                    const float radius = mature * metal::sqrt(growth);
                    return growth > 0.0F ? best.retain_nearest({radius - metal::length(apart), -INFINITY, radius, apart, metal::mix(metal::fract(17.0F * draw.w), growth, 0.65F)}) : best;
                };
                return metal::length_squared(offset) <= (mature + margin) * (mature + margin) ? blister() : best;
            });
        const float projected = M_PI_F * found.radius * found.radius * elongation / (window * window);
        const float share = metal::mix(mean_cover, metal::min(projected, field_coverage(-found.inside, window)), resolved_scale) * (1.0F - held.covered);
        const float unsharp = 0.7F * focus / found.radius;
        const float steep = 1.0F - metal::smoothstep(0.1F + 0.25F * found.tone - unsharp, 0.42F + 0.45F * found.tone + unsharp, found.depth());
        const float dome = metal::mix(0.2F, 0.66F, metal::saturate(found.radius / (0.5F * burn.blister)) * (1.0F - 0.45F * found.tone));
        const float core = 1.0F - metal::smoothstep(dome - unsharp, dome + 0.2F + 0.1F * found.tone + unsharp, metal::length(safe_div(found.away, float2(found.radius)) + 0.06F));
        const float resolved = resolved_scale * metal::saturate(found.radius / (pixel + 0.8F * focus));
        return Blister_layer{
            held.covered + share,
            held.walls + share * metal::mix(0.3F, metal::max(steep, (0.45F + 0.35F * found.tone) * (1.0F - core)) - 0.06F * core, resolved),
            held.tone + share * metal::mix(0.5F * mean_growth, metal::saturate(found.tone + 0.4F * safe_div(found.away.x + found.away.y, found.radius) - 0.35F * core), resolved_scale),
            held.lift + share * resolved * steep * safe_div(found.away, float2(found.radius)) * (0.35F * size)
        };
    });
}

// --- [IMAGE_FORMATION]

template <typename Picture>
[[gnu::always_inline]] static inline auto burned_film(const Picture picture, const uint2 texel, const thread Film_burn& burn) -> float4 {
    constexpr uint taps = 12U;
    const Film_heating heat = Film_heating::of(burn);
    const float pixel = burn.format.pixel;
    const float2 place = shading::sample_position(texel);
    const float2 at = (place + float2(float(burn.origin.x), float(burn.origin.y))) * pixel - 0.5F * float2(burn.frame) - float2(burn.center);
    const auto sample_defocus = [&](const float2 from, const float radius) {
        return fold(Steps<taps>(), float4(0.0F), [&](const uint tap, const float4 sum) {
            return sum + picture(from + radius * metal::sqrt((float(tap) + 0.5F) / float(taps)) * bearing(math_golden_angle * float(tap)));
        }) / float(taps);
    };
    const float4 source = picture(place);
    const auto absorbed = [&] { return 2.0F * (1.0F - metal::saturate(rec709_luma(unpremultiply_translucent(sample_defocus(place, 0.12F * burn.tongues / pixel)).rgb))); };
    const float absorptance = burn.absorption > 0.0F ? absorbed() : 1.0F;
    const float incident = heat(at, 1.0F);
    const float heat_exposure = incident * metal::mix(1.0F, absorptance, burn.absorption);
    const auto melted = [&](const float start, const float finish) { return finish > start ? metal::smoothstep(start, finish, heat_exposure) : float(heat_exposure >= start); };
    const float packed = metal::smoothstep(burn.packing, 1.09F * burn.packing, heat_exposure);
    const float front = metal::exp(
        -metal::powr(metal::abs(heat_exposure / burn.packing - 1.0F) / (0.007F + 0.027F * metal::saturate(0.4F + gradient_noise(at / (0.3F * burn.shards), branch(heat.field, 28U)))), 2.0F));
    const float pitch = burn.shards;
    const int2 cell = int2(metal::floor(at / pitch));
    const float even = metal::mix(1.0F, absorptance, 0.1F);
    const float2 pieces = fold(Steps<9U>(burn.facets > 0.0F ? 9U : 0U), float2(0.0F, FLT_MIN), [&](const uint index, const float2 held) {
        const int2 near = cell + int2(uint2(index % 3U, index / 3U)) - 1;
        const float2 site = (float2(near) + unit_draws(int4(near, 0, 7), heat.field).xy) * pitch;
        const float weight = metal::exp(-24.0F * metal::length(at - site) / pitch);
        return held + weight * float2(heat(site, even), 1.0F);
    });
    const float nicked = gradient_noise(at / (0.12F * pitch), branch(heat.field, 21U));
    const float torn = metal::mix(incident * metal::mix(1.0F, even, burn.absorption), pieces.x / pieces.y, burn.facets) + 0.004F * nicked;
    const float membrane = metal::smoothstep(burn.baring, 1.1F * burn.baring, torn);
    const float apart = metal::length(at);
    const float soft = metal::smoothstep(0.25F, 1.65F, heat_exposure / burn.softening);
    const auto buckled = [&](const uint stream) {
        return gradient_noise(at / (0.9F * pitch), branch(heat.field, stream)) + 0.45F * gradient_noise(at / (0.38F * pitch), branch(heat.field, stream + 2U));
    };
    const float2 buckle(buckled(16U), buckled(17U));
    const float2 folded = at + 0.22F * pitch * buckle;
    const float reach = metal::max(metal::length(folded), FLT_MIN);
    const float3 around(1.5F * folded / reach, reach / (6.0F * pitch));
    const float across = gradient_noise(around, branch(heat.field, 5U)) * reach / (1.5F * burn.crease_width * (0.7F + 2.5F * metal::max(buckle.y, 0.0F)));
    const float crease = melted(burn.boiling, metal::mix(burn.boiling, burn.packing, 0.65F)) * metal::smoothstep(0.02F, 0.25F, gradient_noise(1.3F * around, branch(heat.field, 6U)))
                         * (0.55F + 1.5F * across) * metal::exp(-across * across);
    const float2 pulled = at + 1.8F * pitch * buckle;
    const float stretch = burn.stretch * melted(burn.packing, metal::mix(burn.packing, 1.0F, 0.75F)) * metal::saturate(0.75F + 1.4F * buckle.y)
                          * metal::smoothstep(0.1F * burn.beam, 0.6F * burn.beam, metal::length(pulled));
    const float2 pull = safe_normalize(pulled) * metal::sqrt(stretch / (1.0F + stretch));
    const float focus = 0.32F * burn.swelling * burn.defocus * soft * metal::abs(gradient_noise(at / (3.0F * pitch), branch(heat.field, 20U)));
    const Blister_layer blisters = heat_exposure > 0.65F * burn.boiling ? sample_blisters(heat, at, heat_exposure, packed, pull, focus) : Blister_layer{};
    const float thermal_progress = metal::saturate(heat_exposure);
    const float2 moved = place - (float2(burn.slip) * thermal_progress * thermal_progress + blisters.lift + burn.buckling * soft * buckle) / pixel;
    const float4 sharp = picture(moved + 0.35F * blisters.lift / pixel);
    const float4 seen = focus > 0.25F * pixel ? metal::mix(sharp, sample_defocus(moved, focus / pixel), metal::saturate(blisters.walls + focus / (8.0F * pixel))) : sharp;
    const float3 dyes = -metal::log10(metal::max(unpremultiply_translucent(seen).rgb, FLT_MIN));
    const float3 failing(burn.failing);
    const auto crusted = [&](const float size, const uint stream) { return gradient_noise(at / size, branch(heat.field, stream)); };
    const float mottled = crusted(0.62F * burn.blister, 8U) + 0.7F * crusted(0.24F * burn.blister, 9U) + 0.6F * crusted(0.09F * burn.blister, 10U);
    const float grain = crusted(0.035F * burn.blister, 25U) + 0.8F * crusted(0.09F * burn.blister, 26U);
    const float broken = metal::mix(mottled, metal::clamp((pieces.x / pieces.y - heat_exposure) / (0.3F * burn.boiling), -1.0F, 1.0F), burn.facets);
    const float3 threshold = failing * metal::max(1.0F - burn.crusting * broken, 0.05F);
    const float3 kept = metal::mix(float3(burn.residue), float3(1.0F), metal::exp2(-heat_exposure / metal::max(threshold, FLT_MIN)));
    const float3 gelatin = float3(burn.browning) * (packed * (0.15F + 2.2F * blisters.tone))
                           + float3(burn.browning) * melted(0.5F * burn.boiling, 1.15F * burn.packing) * (1.0F - 0.55F * blisters.covered * (1.0F - blisters.tone));
    const float walls = burn.scattering * blisters.walls * (1.0F - membrane);
    const float window = metal::smoothstep(0.3F, 0.9F, blisters.covered - blisters.walls);
    const float band = burn.opacity * packed * metal::mix(1.0F - 0.95F * window, 2.25F, membrane);
    const float lip = metal::smoothstep(0.96F - 0.16F * metal::max(buckle.y, 0.0F), 0.995F, torn);
    const float thinned = burn.thinning * metal::smoothstep(0.08F, 0.4F, gradient_noise(at / (0.4F * pitch), branch(heat.field, 27U)));
    const float bead = metal::exp(-metal::powr(metal::abs(torn - 0.993F) / 0.006F, 2.0F));
    const float haze = soft * burn.buckling / burn.shards * (0.6F + buckle.x) + burn.scorch * metal::powr(melted(burn.boiling, burn.packing), 2.0F);
    const float runoff = burn.clearing * shading::removed_share(heat.time_above_threshold(heat_exposure, burn.packing) * burn.heating / burn.packing);
    const float drained = runoff * metal::mix(window, 1.0F, membrane);
    const float packed_density = haze + walls + band * (1.0F - 0.88F * lip) * (1.0F - thinned);
    const float deposits = soft * burn.grain * metal::saturate(0.4F + mottled) * grain + burn.front * front + burn.bead * bead + burn.crease * crease;
    const float3 emulsion = dyes * kept * (1.0F - runoff * membrane) + gelatin * (1.0F - drained);
    const float3 film = metal::exp10(-emulsion - float3(burn.soot) * metal::max(packed_density * (1.0F - drained) + deposits, 0.0F));

    const float slope = metal::max(apart, 0.4F * burn.beam) * 0.5F * (heat.precision.x + heat.precision.y);
    const float open = metal::smoothstep(0.0F, 1.0F, 0.5F + 0.4F * (torn - 1.0F) / (slope * pixel));
    const float3 bare = float3(burn.lamp) * metal::exp(-0.5F * metal::dot(at, at) / (burn.falloff * burn.falloff));
    const float curl = burn.lip * (0.1F + 2.6F * metal::max(gradient_noise(0.7F * at / pitch, branch(heat.field, 15U)), 0.0F));
    const float skin = metal::exp(-metal::max(torn - 1.0F, 0.0F) / (slope * curl));
    const float3 lit = metal::mix(film, bare * metal::exp10(-skin * (float3(burn.browning) * 0.5F + 0.08F)), open);
    const float effect = metal::smoothstep(0.0F, 0.08F * metal::min(burn.boiling, burn.softening), heat_exposure);
    return metal::mix(source, float4(lit * seen.a, seen.a), effect);
}

template <typename Picture>
[[gnu::always_inline]] static inline auto burned(const Picture picture, const uint2 texel, const Film_burn burn) -> float4 {
    return burn.seconds > 0.0F && burn.heating > 0.0F ? burned_film(picture, texel, burn) : picture(shading::sample_position(texel));
}
#endif
