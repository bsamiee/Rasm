#pragma once

#include "films.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/metals/alloys.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/application.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/materials/weathering/fronts.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.3F) material_metal_leaf {
    metal_conductor metal MEANING("Measured index and extinction of the metal by wavelength");
    material_tarnish tarnish MEANING("Film the metal grows in air");
    material_units leaves MEANING("Part of each leaf the next ones leave bare, its breaks tearing the leaf along its laps");
    material_strands wrinkles MEANING("Creases left where the leaf settled");
    material_application burnishing MEANING("Strokes of the stone or cloth that pressed the leaf");
    material_fracture_network tears MEANING("Cracks that opened as the leaf stretched over its ground, more of them where losses run fast");
    material_fronts losses MEANING("How misses and rubbed places start and spread");
    float dose PARAMETER(parameter_unit_one, 0.0F, 1000000.0F, "Handling and age the leaf went through, in the unit of the losses, 0 for a whole one");
    packed_float2 lap PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Narrowest and widest strip a leaf lays over the ones before it") USUAL(0.002F, 0.012F);
    float thickness PARAMETER(parameter_unit_micrometer, 0.0F, 10.0F, "Mean thickness of a leaf, 0 for none") USUAL(0.05F, 0.6F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of that thickness between leaves") USUAL(0.0F, 0.5F);
    float pinholes PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ground that shows through pores of one leaf of that thickness, 2 leaves leaving its square") USUAL(0.0F, 0.1F);
    float burnished PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way from the roughness of the ground to that of the stone the leaf was pressed");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness the stone leaves") USUAL(0.03F, 0.2F);
    STAGE
} material_metal_leaf;

typedef struct ROLE(finish, 0.3F) material_gilding {
    material_coating bole MEANING("Clay or oil size that holds the leaf and shows where it is lost");
    material_metal_leaf leaf;
    STAGE
} material_gilding;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/guides.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_metal_leaf::operator()(const Surface_state held) const -> Surface_state {
    constexpr float micrometer = 1.0e-6F;
    constexpr float round_trip = 4.0F * math_tau;
    const auto laid = [&] {
        const Laid_unit leaf = leaves.laid(held.with<&Surface_state::height, &Surface_state::coat>(Dual<2>(), Dual<2>()));
        const Surface_location stock = leaf.state.stock;
        const float4 draws = unit_draws(int4(as_type<int>(leaf.state.element), 0, 0, 0), leaves.seed);
        const auto overlapped = [&](const int axis) {
            const Dual<2> inside(leaf.within.point[axis] + leaf.half_extent[axis], float2(leaf.within.dx[axis], leaf.within.dy[axis]));
            const float half_lap = 0.5F * metal::mix(lap[0], lap[1], draws[axis]);
            return 1.0F + band_coverage(inside - half_lap, half_lap);
        };
        const Dual<2> layers = overlapped(0) * overlapped(1) * lognormal(spread, normal_quantile(draws.z));

        const Surface_state stretched = held.with<&Surface_state::edge>(leaf.state.edge);
        const auto cracked = [&] {
            const auto openings = with<&material_fracture_network::share>(tears, tears.share * growth_rate(losses.preference, stretched, branch(losses.seed, 1U)).value);
            const Fractured crack = fractures(material_fractures{.network = openings}, stock);
            return crack.presence.value > 0.0F ? crack.within(crack.opening) : Dual<2>();
        };
        const auto worn = [&] { return losses(stretched, dose).covered; };
        const Dual<2> kept = coverage(-leaf.opening) * (1.0F - (tears.active() ? cracked() : Dual<2>())) * (1.0F - (dose > 0.0F ? worn() : Dual<2>())) * (1.0F - leaf.state.wear);

        const Tooled_relief creases = wrinkles.drawn<material_strand_candidates, Tooled_relief>(straight_guide(stock, 0.0F));
        const Application_sample hand = burnishing.laid(held.site, 0.0F, 0.0F, held.period);
        const float pressed = metal::saturate(burnished * hand.load.value) * hand.cover.value;
        const float ground = metal::mix(held.surface.roughness, held.surface.coat_roughness, held.surface.coat.a);
        const auto smooth = roughened(dielectric_surface(float3(1.0F), metal::mix(ground, roughness, pressed)), creases.spread + hand.spread, held.site);
        const Surface_state bright = held.with<&Surface_state::surface, &Surface_state::stock>(smooth, stock) >> material_alloy{.metal = metal, .tarnish = tarnish};

        const auto absorbed = [&](const Wavelengths at) { return metal::exp(-round_trip * thickness * layers.value * metal.extinction(at) / at.length); };
        const float3 passed = metal::mix(observed(visible_light, illuminant_d65, absorbed).reflectance(), float3(1.0F), metal::powr(pinholes, layers.value));
        const float clear = metal::max3(passed.r, passed.g, passed.b);
        const float4 tint(safe_div(passed, float3(clear)), 1.0F);
        const auto shown = with<&metal_surface_properties::base, &metal_surface_properties::conductor, &metal_surface_properties::specular>(
            held.surface, held.surface.base * tint, held.surface.conductor * tint, held.surface.specular * tint);

        const Dual<2> rise = (leaf.state.height + creases.height + hand.rise + layers * (micrometer * thickness)) * kept;
        const Dual<2> bed = mix(held.height, held.coat, kept);
        const auto surface = phase_mixed(shown, bright.surface, 1.0F - clear);
        const bool covered = held.dominated_by(surface, kept.value);
        return held
            .with<&Surface_state::height, &Surface_state::coat, &Surface_state::oxide, &Surface_state::element, &Surface_state::part>(
                bed + rise, held.coat + rise, metal::mix(held.oxide, bright.oxide, kept.value), covered ? leaf.state.element : held.element, covered ? leaf.state.part : held.part)
            .replaced(surface, kept, held.constituent + 1U);
    };
    return thickness > 0.0F ? laid() : held;
}

inline auto material_gilding::operator()(const Surface_state held) const -> Surface_state { return held >> bole >> leaf; }

#endif
