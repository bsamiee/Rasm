#pragma once

#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/coatings/films.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/detachment.h"
#include "graphics/materials/weathering/fronts.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/response.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_glaze_recipe {
    metal_dissolved_colorant_rows oxides MEANING("Metals dissolved in the glass, each by its weight");
    metal_colorant_rows grains MEANING("Solids and gas left in the glass, each by its volume: tin oxide, zircon, a stain, bubbles");
#ifdef __METAL_VERSION__
    auto dissolved(const float reduction) const -> Pigment;
    auto suspended(const float ior) const -> Pigment;
#endif
} material_glaze_recipe;

typedef struct material_glaze {
    material_glaze_recipe recipe;
    material_film film;
    material_application strokes MEANING("Brush that laid it, none where it was dipped, poured or sprayed");
    material_guide load MEANING("Share of that thickness laid here, all of it where it follows nothing and states nothing");
    material_runs runs;
    material_fractures cracks MEANING("Crazes, and what stained their walls");
    field_response crazing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between its first crazes, by its thickness. The distance the cracks state where it holds no point")
        FOLLOWS(parameter_unit_meter, 0.0F, 0.02F);
    material_blisters blisters;
    material_fronts crawling MEANING("Bare patches the melt drew back from, over dust or grease, in one unit of dose");
    material_detachment loss MEANING("What has come away since it was fired");
    material_spots crystals MEANING("Crystals that grew in it as it cooled");
    material_spots pinholes MEANING("Bubbles that broke as it set");
    field_response flow PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Doublings of its flow by the heat it reached over its maturity, 0 where it heals level and smooth")
        FOLLOWS(parameter_unit_kelvin, -600.0F, 600.0F);
    float maturity PARAMETER(parameter_unit_kelvin, 0.0F, 2000.0F, "Heat it was mixed to heal level at") USUAL(1100.0F, 1600.0F);
    float cracks_depth PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth its crazes reach, 0 for all the way to the clay");
    float temperature PARAMETER(parameter_unit_kelvin, 0.0F, 2000.0F, "Peak of its own firing, 0 where it was fired once with its clay, at the heat each piece reached") USUAL(1100.0F, 1600.0F);
    float spread PARAMETER(parameter_unit_kelvin, 0.0F, 200.0F, "Standard deviation of that heat between pieces") USUAL(0.0F, 30.0F);
    float reduction PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that firing starved of air");
    float reoxidized PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Depth air turned back as the kiln cooled, which bleaches a copper red where it lies thin") USUAL(0.0F, 0.0003F);
    float stray PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of the weight of its oxides between pieces") USUAL(0.0F, 0.3F);
    uint32_t seed SEED("Draw of the glaze");
#ifdef __METAL_VERSION__
    auto reached(const Surface_state clay) const -> float;
    auto doublings(const float kelvin) const -> float;
    auto melted(const float kelvin) const -> material_coating;
    auto melt(const uint element) const -> struct Glaze_melt;
    auto over(const Surface_state bare, const float kelvin, const Film_laying laying, const struct Glaze_melt melt) const -> Surface_state;
#endif
} material_glaze;

#ifdef __METAL_VERSION__

struct Glaze_melt {
    float strength = 1.0F;
    float reduction = 0.0F;
    float reoxidized = 0.0F;
    Pigment oxidized{};
    Pigment reduced{};
    Pigment stained{};
    Pigment upper{};

    auto holding(const material_glaze_recipe recipe, const float ior, const float share = 1.0F) const -> Glaze_melt {
        const Pigment suspended = recipe.suspended(ior);
        const auto poured = [&](const Pigment held, const float starved) { return mix(held, recipe.dissolved(starved) * strength + suspended, share); };
        return with<&Glaze_melt::oxidized, &Glaze_melt::reduced>(*this, poured(oxidized, 0.0F), poured(reduced, 1.0F));
    }

    auto operator()(const Surface_state, const Dual<2> thickness) const -> Film_mixture {
        const float starved = reduction * metal::max(1.0F - safe_div(reoxidized, thickness.value, 1.0F), 0.0F);
        const Pigment glass = mix(oxidized, reduced, starved);
        return {.pigment = glass * thickness.value + stained, .scattering = thickness * glass.scattering.longer.x, .upper = upper};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RECIPE]

inline auto material_glaze_recipe::dissolved(const float reduction) const -> Pigment {
    return fold(Steps<field_rows_limit>(oxides.count), Pigment{}, [&](const uint index, const Pigment held) { return held + Pigment::dissolved(oxides.first[index], reduction); });
}

inline auto material_glaze_recipe::suspended(const float ior) const -> Pigment {
    const Steps<field_rows_limit> kinds(grains.count);
    const float solids = fold(kinds, 0.0F, [&](const uint index, const float held) { return held + grains.first[index].share; });
    return fold(kinds, Pigment{}, [&](const uint index, const Pigment held) { return held + Pigment::from(grains.first[index], ior, solids); });
}

// --- [FIRING]

inline auto material_glaze::reached(const Surface_state clay) const -> float {
    return temperature > 0.0F ? temperature + spread * normal_draws(int4(as_type<int>(clay.element), 0, 0, 0), seed).x : clay.heat;
}

inline auto material_glaze::doublings(const float kelvin) const -> float { return flow.knots.count > 0U ? flow(kelvin - maturity).x : 0.0F; }

[[gnu::always_inline]] inline auto material_glaze::melted(const float kelvin) const -> material_coating {
    const float apart = crazing.knots.count > 0U ? safe_div(crazing(film.thickness).x, cracks.network.spacing, 1.0F) : 1.0F;
    const material_fracture_network scaled = cracks.network.spaced(apart);
    const float parted = cracks_depth > 0.0F ? cracks_depth : film.thickness;
    const material_coating laid{
        .film = film,
        .strokes = strokes,
        .load = load,
        .runs = runs,
        .cracks = with<&material_fractures::network>(cracks, with<&material_fracture_network::depth>(scaled, scaled.closing > 0.0F ? parted : scaled.depth)),
        .cracks_depth = cracks_depth,
        .blisters = blisters,
        .loss = loss,
        .seed = seed
    };
    return laid.flowing(doublings(kelvin));
}

[[gnu::always_inline]] inline auto material_glaze::melt(const uint element) const -> Glaze_melt {
    const float draw = normal_draws(int4(as_type<int>(element), 0, 0, 0), seed).y;
    return Glaze_melt{.strength = metal::exp(stray * (draw - 0.5F * stray)), .reduction = reduction, .reoxidized = reoxidized}.holding(recipe, film.ior);
}

[[gnu::always_inline]] inline auto material_glaze::over(const Surface_state bare, const float kelvin, const Film_laying laying, const Glaze_melt melt) const -> Surface_state {
    const float fluidity = metal::exp2(doublings(kelvin));
    const bool crawled = metal::min(crawling.sites.spacing, crawling.sites.speed) > 0.0F;
    const Film_laying kept = crawled ? with<&Film_laying::margin>(laying, min(laying.margin, -crawling(bare, 1.0F).depth)) : laying;
    const Surface_state fired = melted(kelvin).over(bare, kept, melt);
    const Dual<2> thickness = max(fired.coat - bare.coat, 0.0F);
    const auto settled = [&](const material_spots feature, const Surface_state ground, const float left, const bool bubble) {
        const Dual<2> survives = feature.depth > 0.0F ? smoothstep(0.5F * feature.depth, feature.depth, thickness) : Dual<2>(1.0F);
        const auto formed = [&] {
            const Dual<2> sunk = bubble && feature.relief < 0.0F ? min(1.0F, thickness * (-2.0F / (feature.size * feature.relief))) : Dual<2>(1.0F);
            return with<&material_spots::depth>(feature, 0.0F).settled(ground, survives * left, sunk);
        };
        return feature.share > 0.0F && feature.size > 0.0F && thickness.value > 0.0F && survives.value > 0.0F ? formed() : ground;
    };
    return settled(pinholes, settled(crystals, fired, metal::min(1.0F, fluidity), false), metal::min(1.0F, 1.0F / fluidity), true);
}

#endif
