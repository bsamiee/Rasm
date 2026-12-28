#pragma once

#include "anatomy.h"
#include "embossing.h"
#include "graphics/materials/coatings/dye.h"
#include "graphics/materials/coatings/films.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/materials/textiles/stitching.h"
#include "graphics/materials/weathering/stains.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "hide.h"
#include "rows.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/textiles/cloth.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.1F) material_currying {
    float load PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores between fibers that wax or oil fills, which deepens the color");
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.0F, "Index of refraction of the wax or oil");
    float pull PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of it bending drives out of strained creases, which pales them");
    float burnish PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness polishing took from the domes");
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the reflection a wider lobe takes, as fibers stand in the wax") USUAL(0.0F, 0.6F);
    float haze_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of that lobe between the roughness and 1");
    STAGE
} material_currying;

typedef struct ROLE(wear, 0.1F) material_scuffing {
    float share PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Share of the face worn through the grain, 0 for sound leather") USUAL(0.0F, 0.3F);
    float patch PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Size of a worn place") USUAL(0.005F, 0.1F);
    float fraying PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Border over which the grain thins out, over the deviation between places") USUAL(0.05F, 0.6F);
    float bending PARAMETER(parameter_unit_one, 0.0F, 8.0F, "How much sooner a strained crease wears through, in deviations between places") USUAL(0.0F, 3.0F);
    float crests PARAMETER(parameter_unit_one, 0.0F, 8.0F, "How much sooner a dome does") USUAL(0.0F, 2.0F);
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Thickness of the grain lost") USUAL(0.00005F, 0.0004F);
    packed_float3 corium COLOR("Color of the fiber below, linear Rec.709");
    float fuzz PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the bared fiber that stands in a fine fuzz") USUAL(0.0F, 0.6F);
    material_strands fibers MEANING("Bundles of fiber thick enough to see one by one where the grain is gone");
    uint32_t seed MEANING("Draw of the worn places");
    STAGE
} material_scuffing;

typedef struct ROLE(wear, 0.1F) material_leather_wear {
    float rubbing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the dye worn from strained creases and high domes");
    float abrasion PARAMETER(parameter_unit_meter, 0.0F, 0.0005F, "Thickness of the finish worn from the same places") USUAL(0.0F, 0.00005F);
    material_stain rings MEANING("Water that dried into leather no film seals");
    material_scuffing scuffs;
#ifdef __METAL_VERSION__
    auto crest(const Surface_state held) const -> Dual<2> { return min(held.wear + squared(1.0F - held.pores.without_unresolved_variance()), 1.0F); }

    auto rubbed(const Surface_state held) const -> Surface_state;

    auto soaked(const Surface_state held) const -> Surface_state;
#endif
    STAGE
} material_leather_wear;

typedef struct ROLE(finish, 0.05F) material_perforation {
    material_rows rows MEANING("Rows the punch follows");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction from one row to the next");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Radius of a hole, 0 for whole leather") USUAL(0.0003F, 0.002F);
    float lip PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width over which the punch drew the edge down");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Thickness of the leather") USUAL(0.0006F, 0.003F);
    float backing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Opacity of the lining seen through a hole");
    packed_float3 lining COLOR("Color of that lining, linear Rec.709");
    float lining_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of that lining");
    STAGE
} material_perforation;

typedef struct ROLE(substance, 0.1F) material_leather {
    material_hide hide;
    material_embossing embossing;
    material_dye dye;
    material_currying currying;
    material_coating finish MEANING("Pigment, resin or lacquer over the curried grain");
    material_leather_wear wear;
    material_perforation perforation;
    material_quilting quilting;
    STAGE
} material_leather;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CURRYING]

inline auto material_currying::operator()(const Surface_state held) const -> Surface_state {
    const float dome = 1.0F - held.pores.value;
    const auto filled = load > 0.0F ? wetted(held.surface, load, 1.0F - pull * held.wear, ior) : held.surface;
    const auto polished = with<&metal_surface_properties::coat, &metal_surface_properties::coat_roughness, &metal_surface_properties::coat_ior, &metal_surface_properties::roughness>(
        filled, held.surface.coat, held.surface.coat_roughness, held.surface.coat_ior, held.surface.roughness * (1.0F - burnish * dome));
    return held.with<&Surface_state::surface>(hazed(polished, haze, haze_spread));
}

// --- [WEAR]

inline auto material_scuffing::operator()(const Surface_state held) const -> Surface_state {
    const auto torn = [&] {
        const Surface_location at = held.stock;
        const auto places = wander(at.point, patch, brownian, 1.0F, at.footprint(), branch(seed, 0U)).uneven(0, at);
        const Dual<2> standing = with<&Dual<2>::variance>(places.standard.without_unresolved_variance(), metal::saturate(1.0F - places.seen));
        const Dual<2> loaded = standing + bending * held.wear + crests * (1.0F - held.pores.without_unresolved_variance());
        const Dual<2> gone = patches(loaded, share, fraying);
        const auto frayed = [&] {
            const Strand_sample bundles = fibers.sampled<4U * material_strand_visits>(straight_guide(at, 0.0F));
            const float3 color(corium);
            const auto fiber = with<&metal_surface_properties::diffuse_roughness, &metal_surface_properties::fuzz>(dielectric_surface(color, 1.0F), 1.0F, float4(metal::sqrt(color), fuzz));
            const float lit = metal::mix(1.0F, 0.5F + 0.5F * bundles.coverage(), gone.value);
            return held.replaced(fiber, gone, held.constituent)
                .raised((bundles.height - thickness) * gone)
                .with<&Surface_state::pores, &Surface_state::local_visibility>(mix(held.pores, 1.0F, gone), held.local_visibility * lit);
        };
        return gone.value > 0.0F ? frayed() : held;
    };
    return share > 0.0F ? torn() : held;
}

inline auto material_leather_wear::rubbed(const Surface_state held) const -> Surface_state {
    const Dual<2> loaded = crest(held);
    const Surface_state paled = rubbing > 0.0F ? redyed(held, [&](const Band_spectrum dye) { return dye * (1.0F - rubbing * loaded.value); }) : held;
    return abrasion > 0.0F ? paled.with<&Surface_state::surroundings>(with<&Surface_surroundings::worn>(paled.surroundings, paled.surroundings.worn + loaded * abrasion)) : paled;
}

inline auto material_leather_wear::soaked(const Surface_state held) const -> Surface_state { return rings.spacing * rings.size > 0.0F ? rings(held) : held; }

inline auto material_leather_wear::operator()(const Surface_state held) const -> Surface_state { return scuffs(soaked(rubbed(held))); }

// --- [PERFORATION]

inline auto material_perforation::operator()(const Surface_state held) const -> Surface_state {
    const auto punched = [&] {
        const material_anatomy sheet{.heading = turn};
        const Row_element hole = rows.nearest(sheet.mapped(held.site, 0U), 0U);
        const Dual<2> outside = length(hole.along, hole.across) - radius;
        const float seen = frequency_clamp(0.5F * held.site.footprint() / radius);
        const float crowd = rows.parts(1.0F) * M_PI_F * radius / (rows.pitch.x * rows.pitch.y);
        const Dual<2> open = mix(Dual<2>(metal::min(crowd * radius, 1.0F)), coverage(outside), seen);
        const Dual<2> bent = lip > 0.0F ? exp(max(outside, 0.0F) * (-1.0F / lip)) * (-lip * seen) + held.site.hidden(crowd * lip, seen) : Dual<2>();
        const auto cloth = with<&metal_surface_properties::opacity>(dielectric_surface(float3(lining), lining_roughness), backing);
        const Dual<2> height = held.height + mix(bent, Dual<2>(-thickness), open);
        const Dual<2> coat = height + (held.coat - held.height) * (1.0F - open);
        const float visible = held.local_visibility * (1.0F - backing * open.value * fiber_horizon(thickness, radius));
        return held
            .with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::height, &Surface_state::coat, &Surface_state::edge, &Surface_state::pores, &Surface_state::local_visibility>(
                phase_mixed(held.surface, cloth, open.value), held.constituent + uint(open.value > 0.5F), height, coat, max(held.edge, -outside), mix(held.pores, 1.0F - backing, open), visible);
    };
    return radius > 0.0F && rows.laid() ? punched() : held;
}

// --- [LEATHER]

inline auto material_leather::operator()(const Surface_state held) const -> Surface_state {
    const bool filmed = finish.film.thickness > 0.0F;
    const auto finished = [&](const Surface_state pressed, const Dual<2> strain) {
        const Leveled_substrate under = leveled(held, filmed ? finish.film.leveling : 0.0F, pressed, [&](const Surface_state raw) {
            return hide.over(raw, [&](const Surface_state tanned, const Dual<2> bent) { return embossing.over(tanned, bent, [](const Surface_state plated, const Dual<2>) { return plated; }); });
        });
        return quilting.over(under.substrate, [&](const Surface_state strained) {
            const Surface_state curried = wear.rubbed(embossing.burnished(strained >> dye >> currying));
            const Surface_state coated = filmed ? finish.over(curried, under.smoothed_height, max(strain, curried.wear)) : wear.soaked(curried);
            return coated >> wear.scuffs >> perforation;
        });
    };
    return hide.over(held, [&](const Surface_state tanned, const Dual<2> bent) { return embossing.over(tanned, bent, finished); });
}

#endif
