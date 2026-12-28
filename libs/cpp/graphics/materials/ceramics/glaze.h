#pragma once

#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/coatings/paint.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/weathering/fronts.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(light) material_glaze {
    material_coating melt MEANING("The glass as a coat: its thickness, oxides and opacifiers, the brush or the dip that laid it, its runs, crazes and blisters, and what has come away since");
    material_roughness pour MEANING("Departure of its thickness from even, as the dip, the jug or a wavering hand left it");
    material_spots spots MEANING("Crystals that gathered where bubbles rose to its face");
    material_spots pinholes MEANING("Bubbles that broke as it set");
    material_fronts crawling MEANING("Bare patches the melt drew back from, over dust or grease, in one unit of dose");
    field_response flow PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Doublings of its flow by the heat it reached over its maturity, 0 where it heals level and smooth")
        FOLLOWS(parameter_unit_kelvin, -600.0F, 600.0F);
    field_response staining PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of their stain its crazes have taken by the years since the piece was laid, all of it where it holds no point")
        FOLLOWS(parameter_unit_year, 0.0F, 1000.0F);
    float maturity PARAMETER(parameter_unit_kelvin, 0.0F, 2000.0F, "Heat it was mixed to heal level at") USUAL(1100.0F, 1600.0F);
    float temperature PARAMETER(parameter_unit_kelvin, 0.0F, 2000.0F, "Peak of its own firing, 0 where it was fired once with its clay, at the heat each piece reached") USUAL(1100.0F, 1600.0F);
    float spread PARAMETER(parameter_unit_kelvin, 0.0F, 200.0F, "Standard deviation of that heat between pieces") USUAL(0.0F, 30.0F);
    float reduction PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that firing starved of air");
    float reoxidized PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Depth air turned back as the kiln cooled, which bleaches a copper red where it lies thin") USUAL(0.0F, 0.0003F);
    float stray PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of the weight of its oxides between pieces") USUAL(0.0F, 0.3F);
#ifdef __METAL_VERSION__
    auto fired(const uint piece, const float heat, const float years) const -> struct Fired_glaze;

    template <typename Overglaze>
    auto over(const Surface_state bare, const struct Fired_glaze fired, const Film_laying laying, const struct Glaze_mixture glass, const Overglaze overglaze) const -> Surface_state;
#endif
} material_glaze;

#ifdef __METAL_VERSION__

struct Glaze_mixture {
    float reduction = 0.0F;
    float reoxidized = 0.0F;
    float strength MEANING("Weight of the oxides of this piece over those stated") = 1.0F;
    Pigment oxidized MEANING("A meter of the glass where air reached it"){};
    Pigment reduced{};
    Pigment under MEANING("What the melt took up from the clay below"){};
    Pigment upper MEANING("What was laid on the raw glaze"){};
    float laid MEANING("Meters of that") = 0.0F;

    [[gnu::always_inline]] auto holding(const material_pigmentation color, const float ior, const float share = 1.0F) const -> Glaze_mixture {
        const Pigment solid = color.dispersed(ior);
        const auto poured = [&](const Pigment held, const float starved) { return mix(held, color.dissolved(starved) * strength + solid, share); };
        return with<&Glaze_mixture::oxidized, &Glaze_mixture::reduced>(*this, poured(oxidized, 0.0F), poured(reduced, 1.0F));
    }

    [[gnu::always_inline]] auto operator()(const Dual<2> thickness) const -> Film_mixture {
        const Dual<2> depth = max(thickness - laid, 0.0F);
        const float starved = reduction * metal::max(1.0F - safe_div(reoxidized, depth.value, 1.0F), 0.0F);
        const Pigment glass = mix(oxidized, reduced, starved);
        return {.pigment = glass * depth.value + under, .scattering = depth * glass.scattering.longer.x, .upper = upper};
    }
};

struct Fired_glaze {
    material_coating coat MEANING("As the heat of this piece let it flow and the years since stained it");
    float fluid MEANING("Its flow over that at its maturity");
    Glaze_mixture mixture;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_glaze::fired(const uint piece, const float heat, const float years) const -> Fired_glaze {
    constexpr float oldest = 1.0e+6F;
    constexpr uint firing = 8U;
    const float2 departure = normal_draws(int4(as_type<int>(piece), 0, 0, 0), branch(melt.seed, firing)).xy;
    const float once = heat > 0.0F ? heat : maturity;
    const float kelvin = temperature > 0.0F ? temperature + spread * departure.x : once;
    const float doublings = flow.knots.count > 0U ? flow(kelvin - maturity).x : 0.0F;
    const float marked = staining.knots.count > 0U ? metal::saturate(staining(metal::min(years, oldest)).x) : 1.0F;
    const material_fracture_filling stain = melt.cracks.pattern.filling;
    const auto taken = with<&material_fracture_filling::opacity, &material_fracture_filling::alteration_strength>(stain, stain.opacity * marked, stain.alteration_strength * marked);
    const auto crazes = with<&material_shrinkage::pattern>(melt.cracks, with<&material_fractures::filling>(melt.cracks.pattern, taken));
    const auto standing = with<&material_detachment::age>(melt.loss, metal::min(melt.loss.age, years));
    const Glaze_mixture raw{.reduction = reduction, .reoxidized = reoxidized, .strength = metal::exp(stray * (departure.y - 0.5F * stray))};
    return {with<&material_coating::cracks, &material_coating::loss>(melt, crazes, standing).flowing(doublings), metal::exp2(doublings), raw.holding(melt.pigments, melt.film.ior)};
}

template <typename Overglaze>
[[gnu::always_inline]] inline auto material_glaze::over(const Surface_state bare, const Fired_glaze fired, const Film_laying laying, const Glaze_mixture glass, const Overglaze overglaze) const
    -> Surface_state {
    const auto topped = [&](const Surface_state set, const Dual<2> kept) {
        const Dual<2> thickness = max(set.coat - bare.coat, 0.0F);
        const auto gathered = [&](const material_spots feature, const Surface_state ground, const float left, const bool bubble) {
            const Dual<2> formed = feature.depth > 0.0F ? smoothstep(0.5F * feature.depth, feature.depth, thickness) : Dual<2>(1.0F);
            const Dual<2> survives = formed * kept * left;
            const auto settled = [&] {
                const Dual<2> sunk = bubble && feature.relief < 0.0F ? min(1.0F, thickness * (-2.0F / (feature.size * feature.relief))) : Dual<2>(1.0F);
                return with<&material_spots::depth>(feature, 0.0F).settled(ground, survives, sunk);
            };
            return feature.share * feature.size * survives.value > 0.0F ? settled() : ground;
        };
        return overglaze(gathered(pinholes, gathered(spots, set, metal::min(1.0F, fired.fluid), false), metal::min(1.0F, 1.0F / fired.fluid), true), kept);
    };
    const bool crawled = metal::min(crawling.sites.spacing, crawling.sites.speed) > 0.0F;
    const Film_laying drawn_back = crawled ? with<&Film_laying::margin>(laying, min(laying.margin, -crawling(bare.with<&Surface_state::site>(bare.stock), 1.0F).depth)) : laying;
    return melt.film.thickness > 0.0F ? fired.coat.applied(bare, drawn_back, glass, topped).shown() : bare;
}

#endif
