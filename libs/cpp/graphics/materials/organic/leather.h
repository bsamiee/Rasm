#pragma once

#include "graphics/materials/coatings/dye.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/materials/weathering/stains.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"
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
#endif
    WEAR
} material_leather_wear;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CURRYING]

inline auto material_currying::operator()(const Surface_state held) const -> Surface_state {
    const float dome = 1.0F - held.pores.value;
    const auto filled = load > 0.0F ? shading::imbibed(held.surface, load * (1.0F - pull * held.wear), ior) : held.surface;
    const auto polished = with<&metal_surface_properties::roughness>(filled, held.surface.roughness * (1.0F - burnish * dome));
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
            const Strand_sample bundles = fibers.sampled<4U * material_strand_visits>(straight_guide(at, 0.0F, held.period));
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

inline auto material_leather_wear::lost(const Surface_state held) const -> Dual<2> { return abrasion > 0.0F ? crest(held) * abrasion : Dual<2>(); }

inline auto material_leather_wear::operator()(const Surface_state held, const Dual<2>) const -> Surface_state {
    const Surface_state paled = rubbing > 0.0F ? redyed(held, [&](const Band_spectrum dye) { return dye * (1.0F - rubbing * crest(held).value); }) : held;
    return scuffs(rings.spacing * rings.size > 0.0F ? rings(paled) : paled);
}

#endif
