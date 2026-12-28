#pragma once

#include "graphics/materials/layouts/units.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) material_drywall {
    material_units boards MEANING("Boards as they are hung, with the edges and open joints beneath the tape");
    material_constituent face MEANING("Paper of a board");
    material_constituent compound MEANING("Filler over joints and fixings, its relief the height it stands at a joint");
    material_constituent paint MEANING("Coat over both");
    float hiding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of what lies under it the paint hides, 0 for a wall that is only taped");
    float flashing PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Change of the paint's roughness over filler, which drinks more of it than paper") USUAL(-0.1F, 0.15F);
    float band PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from a joint to where its filler ends, 0 for untaped joints") USUAL(0.08F, 0.2F);
    float feather PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that distance over which the filler thins to nothing") USUAL(0.3F, 0.9F);
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of the filler's border") USUAL(0.0F, 0.01F);
    simd_float2 fixings PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between fixings along a board and across it, 0 for glued boards") USUAL(0.2F, 0.6F);
    float spot PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Radius of the filler over a fixing") USUAL(0.02F, 0.05F);
    float dish PARAMETER(parameter_unit_meter, -0.005F, 0.005F, "Height at the middle of that filler, sunk below 0") USUAL(-0.0004F, 0.0004F);
    float stipple PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Standard deviation of the paint's height as a roller leaves it") USUAL(0.0F, 0.0001F);
    float nap PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Distance between the points a roller pulls up") USUAL(0.001F, 0.005F);
    float persistence PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Height each halving of that distance keeps") USUAL(0.3F, 0.6F);
    uint32_t seed MEANING("Draw of the hand that filled and rolled it");
    STAGE
} material_drywall;

#ifdef __METAL_VERSION__

#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/composition.h"
#include "graphics/materials/structure/relief.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_drywall::operator()(const Surface_state substrate) const -> Surface_state {
    const Laid_unit board = boards.laid(substrate);
    const Surface_state hung = board.state;
    const Surface_location at = hung.stock;
    const Dual<2> strayed = wander * band > 0.0F ? ruggedness(at, band, metal::exp2(-brownian), branch(seed, 1U)) * wander : Dual<2>();
    const float fade = feather * band;
    const Dual<2> taped = band > 0.0F ? unit_coverage(-hung.edge - band + strayed + 0.5F * fade, fade) : Dual<2>();
    const auto fastener_fill = [&] {
        const Dual<2> x = plane_axis(board.within, float2(1.0F, 0.0F));
        const Dual<2> y = plane_axis(board.within, float2(0.0F, 1.0F));
        const Dual<2> away = length(x - fixings.x * metal::rint(x.value / fixings.x), y - fixings.y * metal::rint(y.value / fixings.y));
        return coverage(away - 0.5F * spot + strayed, spot);
    };
    const Dual<2> spotted = metal::all(fixings > 0.0F) && spot > 0.0F ? fastener_fill() : Dual<2>();
    const Dual<2> filled = max(taped, spotted);
    const Dual<2> rolled = hiding * stipple * nap > 0.0F ? ruggedness(substrate.site, nap, persistence, branch(seed, 2U)) * stipple : Dual<2>();
    const Dual<2> paper = mix(hung.bed + compound.relief, hung.height + face.relief, 1.0F - taped, 1.0F);
    const Dual<2> level = paper + spotted * dish + (paint.relief + rolled) * hiding;
    const auto paper_and_compound = phase_mixed(surfaced(face, substrate.surface), surfaced(compound, substrate.surface), filled.value);
    const auto coat = surfaced(paint, substrate.surface);
    const auto absorbent_coat = with<&metal_surface_properties::roughness>(coat, metal::saturate(coat.roughness + flashing * filled.value));
    const Surface_state finished = hung.with<&Surface_state::surface, &Surface_state::stock, &Surface_state::height, &Surface_state::coat, &Surface_state::gap_depth, &Surface_state::constituent>(
        phase_mixed(paper_and_compound, absorbent_coat, hiding), substrate.stock, level, level, band > 0.0F ? 0.0F : hung.gap_depth, uint(filled.value > 0.5F));
    const Dual<2> open = band > 0.0F ? Dual<2>() : unit_coverage(-hung.edge);
    return board.clipped(open.value > 0.0F ? covered(finished, hung, open, 1.0F) : finished);
}

#endif
