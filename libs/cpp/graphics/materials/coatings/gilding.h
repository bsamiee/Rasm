#pragma once

#include "data/parameters/vectors.h"
#include "graphics/materials/breakage/detachment.h"
#include "graphics/materials/breakage/fractures.h"
#include "graphics/materials/fibers/strands.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/metals/alloys.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/tooling/application.h"
#include "graphics/materials/weathering/fronts.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.3F) SUBJECT(light) material_metal_leaf {
    shading_conductor metal MEANING("Measured index and extinction of the metal by wavelength");
    material_tarnish tarnish MEANING("Film the metal grows in air");
    float thickness PARAMETER(parameter_unit_micrometer, 0.0F, 10.0F, "Mean thickness of a leaf, 0 for none") USUAL(0.05F, 0.6F);
    material_units leaves MEANING("Part of each leaf the next ones leave bare, its breaks tearing the leaf along its laps");
    material_strands wrinkles MEANING("Creases left where the leaf settled");
    material_application burnishing MEANING("Strokes of the stone or cloth that pressed the leaf, its burnish bringing it from the roughness of the ground to that of the stone");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness the stone leaves") USUAL(0.03F, 0.2F);
    material_fracture_network tears MEANING("Cracks that opened as the leaf stretched over its ground, more of them where it lets go fast");
    material_detachment loss MEANING("Misses the gilder left and places rubbed through to the ground");
    packed_float2 lap PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Narrowest and widest strip a leaf lays over the ones before it") USUAL(0.002F, 0.012F);
    float stray PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of their thickness between leaves") USUAL(0.0F, 0.5F);
    float pinholes PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ground that shows through pores of one leaf of mean thickness, 2 leaves leaving its square") USUAL(0.0F, 0.1F);
    STAGE
} material_metal_leaf;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_metal_leaf::operator()(const Surface_state held) const -> Surface_state {
    constexpr float micrometer = 1.0e-6F;
    constexpr float round_trip = 4.0F * math_tau;
    const auto laid = [&]() __attribute__((always_inline)) {
        const Surface_state leaf = recessed(leaves.laid(held.with<&Surface_state::height, &Surface_state::coat>(Dual<2>(), Dual<2>())));
        const Surface_location stock = leaf.stock;
        const float4 draws = unit_draws(int4(as_type<int>(leaf.element), 0, 0, 0), leaves.seed);
        const auto overlapped = [&](const int axis) {
            const Dual<2> inside(leaf.unit.within.point[axis] + leaf.unit.half_extent[axis], float2(leaf.unit.within.dx[axis], leaf.unit.within.dy[axis]));
            const float half_lap = 0.5F * metal::mix(lap[0], lap[1], draws[axis]);
            return 1.0F + outline_coverage(inside - half_lap, 2.0F * half_lap);
        };
        const Dual<2> layers = overlapped(0) * overlapped(1) * lognormal(stray, normal_quantile(draws.z));
        const Dual<2> gauge = layers * (micrometer * thickness);

        const Surface_state stretched = held.with<&Surface_state::edge>(leaf.edge);
        const auto cracked = [&] {
            const auto openings =
                with<&material_fracture_network::share>(tears, tears.share * loss.fronts.preference(stretched).value * loss.fronts.sites.sizes.rate(stretched, loss.fronts.seed).value);
            const Fractured crack = fractures(material_fractures{.network = openings}, stock);
            return crack.presence.value > 0.0F ? crack.within(crack.opening) : Dual<2>();
        };
        const Layer_loss gone = loss.lost(stretched);
        const Dual<2> whole = (1.0F - (tears.active() ? cracked() : Dual<2>())) * (1.0F - gone.share) * (1.0F - leaf.wear);
        const Dual<2> kept = shape_coverage(-leaf.unit.opening) * (1.0F - held.surroundings.pierced(gauge)) * whole;

        const Application_sample hand = burnishing.laid(held.site, 0.0F, 0.0F, held.period, Application_ground::under(held));
        const float ground = metal::mix(held.surface.roughness, held.surface.coat_roughness, held.surface.coat.a);
        const auto smooth = dielectric_surface(float3(1.0F), metal::mix(ground, roughness, hand.closed.value));
        const Surface_state bright = held.with<&Surface_state::surface, &Surface_state::stock>(smooth, stock) >> material_alloy{.metal = metal} >> tarnish;

        const auto absorbed = [&](const Wavelengths at) { return metal::exp(-round_trip * thickness * layers.value * metal.extinction(at) / at.length); };
        const float3 passed = metal::mix(observed(shading_spectrum_samples_visible, shading_spectrum_daylight_d65, absorbed).reflectance(), float3(1.0F), metal::powr(pinholes, layers.value));
        const float clear = metal::max3(passed.r, passed.g, passed.b);
        const float4 tint(safe_div(passed, float3(clear)), 1.0F);
        const auto shown = with<&shading_surface_properties::base, &shading_surface_properties::conductor, &shading_surface_properties::specular>(
            held.surface, held.surface.base * tint, held.surface.conductor * tint, held.surface.specular * tint);

        const Dual<2> rise = (leaf.height + wrinkles.relief(straight_guide(stock, 0.0F, leaf.period)) + hand.rise + gauge) * kept;
        const Dual<2> bed = mix(held.height, held.coat, kept);
        const auto surface = phase_mixed(shown, bright.surface, 1.0F - clear);
        const bool covered = held.dominated_by(surface, kept.value);
        return held
            .with<&Surface_state::height, &Surface_state::coat, &Surface_state::oxide, &Surface_state::element, &Surface_state::part>(
                bed + rise, held.coat + rise, metal::mix(held.oxide, bright.oxide, kept.value), covered ? leaf.element : held.element, covered ? leaf.part : held.part)
            .replaced(surface, kept, held.constituent + 1U);
    };
    return thickness > 0.0F ? laid() : held;
}

#endif
