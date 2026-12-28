#pragma once

#include "graphics/materials/coatings/strokes.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "marks.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_joint_coats = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) material_drywall {
    material_units boards MEANING("Boards as they are hung, with the taper of their long edges and the gaps beneath the tape");
    material_constituent face MEANING("Paper of a board");
    material_constituent compound MEANING("Filler over joints and fixings, its relief the height it stands at a tapered joint");
    material_constituent paint MEANING("Coat over both");
    float hiding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of what lies under it the paint hides, 0 for a wall that is only taped");
    float flashing PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Change of the paint's roughness over filler, which drinks more of it than paper") USUAL(-0.1F, 0.15F);
    material_strokes roller MEANING("Passes of the roller or brush that laid the paint");
    uint32_t coats PARAMETER(parameter_unit_one, 0, material_joint_coats, "Coats of filler over the tape, each wider than the one below, 0 for an untaped joint");
    float band PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from a tapered joint to where the last coat ends") USUAL(0.08F, 0.2F);
    float butt PARAMETER(parameter_unit_one, 1.0F, 5.0F, "Width of the filler over a butt joint, whose ends have no taper, against that distance") USUAL(1.5F, 3.0F);
    float crown PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Further height of the filler over a butt joint, where the tape stands on the paper") USUAL(0.0005F, 0.002F);
    float ridge PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Height of the line a knife left at the edge of each coat") USUAL(0.0F, 0.0001F);
    float feather PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its width over which a coat thins to nothing") USUAL(0.3F, 0.9F);
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of the filler's border") USUAL(0.0F, 0.01F);
    float tape PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Width of the tape in the filler") USUAL(0.048F, 0.052F);
    float print PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Height at which the edges of the tape still show through") USUAL(0.0F, 0.0002F);
    material_board_marks fixings MEANING("Screws or nails through each board, their radius that of the filler over one, without a spacing for glued boards");
    float dish PARAMETER(parameter_unit_meter, -0.005F, 0.005F, "Height at the middle of that filler, sunk below 0") USUAL(-0.0004F, 0.0004F);
    float popped PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the fixings that worked loose and push their filler out") USUAL(0.0F, 0.1F);
    float pop PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height one of them stands out") USUAL(0.0005F, 0.002F);
    material_strands sanding MEANING("Scratches of the paper that sanded the filler");
    uint32_t seed MEANING("Draw of the hand that filled it");
    STAGE
} material_drywall;

#ifdef __METAL_VERSION__

#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/composition.h"
#include "graphics/materials/structure/relief.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_drywall::operator()(const Surface_state substrate) const -> Surface_state {
    struct Joint_filler {
        Dual<2> build;
        Dual<2> ridges;
    };

    const Surface_state hung = boards.laid(substrate);
    const Surface_location at = hung.stock;
    const auto inward = [&](const int axis) { return hung.unit.half_extent[axis] - abs(plane_axis(hung.unit.within, float2(axis == 0, axis == 1))); };
    const bool butted = inward(0).value < inward(1).value;
    const float widest = band * (butted ? metal::max(butt, 1.0F) : 1.0F);
    const Steps<material_joint_coats> layers(coats);
    const bool taped = layers.count > 0U && band > 0.0F;
    const Dual<2> strayed = wander * widest > 0.0F ? ruggedness(at, widest, metal::exp2(-brownian), branch(seed, 1U)) * wander : Dual<2>();
    const Dual<2> away = strayed - hung.edge;
    const Joint_filler joint = fold(taped ? layers : Steps<material_joint_coats>(0U), Joint_filler{}, [&](const uint index, const Joint_filler below) {
        const float width = 0.5F * tape + (widest - 0.5F * tape) * float(index + 1U) / float(layers.count);
        const float fade = feather * width;
        const Dual<2> laid = unit_coverage(away - width + 0.5F * fade, fade);
        return Joint_filler{below.build + laid / float(layers.count), below.ridges + band_coverage(away - width, 0.5F * finest_relief + 0.1F * fade) * ridge};
    });
    const Board_mark fixing = fixings.nearest(hung);
    const float fixed = float(unit_draws(uint2(fixing.key)).x < popped);
    const Dual<2> spotted = fixing.cover;
    const Dual<2> filled = max(joint.build, spotted);
    const Dual<2> sheet = hung.height + face.relief;
    const Dual<2> bedded = hung.bed + compound.relief + (butted ? crown : 0.0F);
    const Dual<2> taping = taped && print > 0.0F ? coverage(away - 0.5F * tape, 0.1F * tape) * print : Dual<2>();
    const Tooled_relief sanded = sanding.active() && filled.value > 0.0F ? sanding.drawn<material_strand_tooled, Tooled_relief>(straight_guide(at, 0.0F)) : Tooled_relief{};
    const Dual<2> rubbed = sanded.height * filled;
    const Dual<2> body = mix(sheet, bedded, joint.build, 1.0F) + joint.ridges + taping + spotted * metal::mix(dish, pop, fixed) + rubbed;
    const Stroke_sample hand = hiding > 0.0F ? roller.laid(substrate.site, 0.0F) : Stroke_sample{};
    const Dual<2> level = body + (paint.relief + hand.rise * hand.cover) * hiding;
    const auto filler = roughened(surfaced(compound, substrate.surface), sanded.spread, at);
    const auto paper_and_filler = phase_mixed(surfaced(face, substrate.surface), filler, filled.value);
    const auto coat = roughened(surfaced(paint, substrate.surface), hand.spread, substrate.site);
    const auto drying = with<&metal_surface_properties::roughness>(coat, metal::saturate(coat.roughness + flashing * filled.value));
    const Surface_state finished = hung.with<&Surface_state::surface, &Surface_state::stock, &Surface_state::height, &Surface_state::coat, &Surface_state::gap_depth, &Surface_state::constituent>(
        phase_mixed(paper_and_filler, drying, hiding), substrate.stock, level, level, taped ? 0.0F : hung.gap_depth, uint(filled.value > 0.5F));
    const Dual<2> open = taped ? Dual<2>() : unit_coverage(-hung.edge);
    return pierced(open.value > 0.0F ? covered(finished, hung, open, 1.0F) : finished);
}

#endif
