#pragma once

#include "anatomy.h"
#include "creases.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "scales.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/coatings/dye.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.05F) material_embossing {
    material_anatomy anatomy MEANING("Lie of the scales and the grain on the plate");
    material_scales scales MEANING("Scales or squares engraved in the plate, none at a valley of 0");
    material_grain_pattern grain MEANING("Grain engraved in it, none without nets");
    material_creases creases MEANING("Creases engraved in it, none at a steepness of 0");
    float impression PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Depth the plate presses here, which a drawing, a picture or a stroke can set, a raised figure below 0") USUAL(-0.0005F, 0.0008F);
    float bite PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth at which the plate bears fully, 0 for one that bears all over") USUAL(0.00005F, 0.0003F);
    float flattening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the relief below that the plate irons out where it bears");
    float darkening PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Doublings of the depth of color where a hot plate bears") USUAL(0.0F, 1.0F);
    float glazing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the roughness a hot plate takes there");
    uint32_t seed MEANING("Draw of the plate");
#ifdef __METAL_VERSION__
    auto borne() const -> float { return bite > 0.0F ? metal::smoothstep(0.0F, bite, metal::abs(impression)) : 1.0F; }

    auto burnished(const Surface_state held) const -> Surface_state;

    template <typename Finish>
    auto over(const Surface_state held, const Dual<2> wear, const Finish finish) const -> Surface_state;
#endif
    STAGE
} material_embossing;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_embossing::burnished(const Surface_state held) const -> Surface_state {
    const float heated = borne();
    const float deepened = metal::exp2(darkening * heated);
    const Surface_state scorched = darkening > 0.0F ? redyed(held, [&](const Band_spectrum own) { return own * deepened; }) : held;
    return scorched.with<&Surface_state::surface>(with<&metal_surface_properties::roughness>(scorched.surface, scorched.surface.roughness * (1.0F - glazing * heated)));
}

template <typename Finish>
inline auto material_embossing::over(const Surface_state held, const Dual<2> wear, const Finish finish) const -> Surface_state {
    const float kept = 1.0F - flattening * borne();
    const Surface_state ironed = held.with<&Surface_state::height, &Surface_state::coat, &Surface_state::pores>(held.height * kept, held.coat * kept, held.pores * kept).raised(-impression);
    const auto engraved = [&](const Surface_state plate, const Dual<2> rise, const Dual<2> edge, const Dual<2> openness) {
        return plate.raised(rise).with<&Surface_state::pores, &Surface_state::edge>(max(plate.pores, openness), max(plate.edge, edge));
    };
    const bool scaled = scales.valley * scales.fullness > 0.0F && scales.laid();
    const auto placed = [&] {
        const Skin_place plate = anatomy.mapped(held.stock, branch(seed, 0U));
        const auto scored = [&] {
            const Scale_relief found = scales.grown(plate, branch(seed, 1U));
            return engraved(ironed, found.height, -found.member.edge, found.openness).template with<&Surface_state::element>(found.member.element);
        };
        const Surface_state figured = scaled ? scored() : ironed;
        const Crease_relief cells = grain.formed() ? sample_grain_pattern(grain, plate, plate.at) : Crease_relief{};
        return engraved(figured, -cells.depth, cells.edge, cells.openness);
    };
    const Surface_state stamped = scaled || grain.formed() ? placed() : ironed;
    const Crease_relief found = creases.formed() ? sample_creases(creases, held.stock) : Crease_relief{};
    const Dual<2> strained = max(wear, creases.strain * found.openness);
    return finish(engraved(stamped, -found.depth, found.edge, found.openness).template with<&Surface_state::wear>(strained.value), strained);
}

inline auto material_embossing::operator()(const Surface_state held) const -> Surface_state {
    return over(held, held.wear, [&](const Surface_state pressed, const Dual<2>) { return burnished(pressed); });
}

#endif
