#pragma once

#ifndef __METAL_VERSION__
#include <stdint.h>
#endif

#include "data/parameters/parameter.h"
#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/breakage/detachment.h"
#include "graphics/materials/breakage/fractures.h"
#include "graphics/materials/layouts/fixings.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/tooling/application.h"
#include "graphics/shading/fields/field.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/texel.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(joints) material_joint_coat {
    float reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from a tapered joint to where the coat ends") USUAL(0.075F, 0.2F);
    float build PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height it adds at the joint over the faces of the boards") USUAL(0.0F, 0.0005F);
    float feather PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its reach over which it thins to nothing") USUAL(0.3F, 0.9F);
    float ridge PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Height of the line the knife left at its edge") USUAL(0.0F, 0.0001F);
} material_joint_coat;

ROWS(material_joint_coat);

typedef struct ROLE(substance, 1.0F) SUBJECT(form) material_drywall {
    material_units boards MEANING("Boards as they are hung, with the taper of their long edges and the gaps beneath the tape");
    material_matrix face MEANING("Gypsum of a board, its skin the paper, whose fewer pores make a paint flash against the filler");
    material_matrix compound MEANING("Filler over joints and fixings, its spots the pits air left");
    material_joint_coat_rows coats MEANING("Coats of filler from the tape outward, none for an untaped joint");
    material_application sanding MEANING("Passes of the pad that rubbed the filler down, with the scratches it left and the pores it closed");
    material_shrinkage cracks MEANING("Cracks the filler opened as it dried and the boards moved, farther apart the thicker it lies. Its seams part it along the borders of the boards, and its depth "
                                      "is how far they reach in, 0 for all the way through");
    material_detachment loss MEANING("Where the filler lets go of the boards, as in a damp room, and how its broken edge looks");
    material_blisters blisters MEANING("Places where tape and filler came off the boards and stand proud of them");
    float butt PARAMETER(parameter_unit_one, 1.0F, 5.0F, "Reach of the coats over a butt joint, whose ends have no taper, against a tapered one") USUAL(1.5F, 3.0F);
    float crown PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Further height of the filler over a butt joint, where the tape stands on the paper") USUAL(0.0005F, 0.002F);
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of the filler's border") USUAL(0.0F, 0.01F);
    float tape PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Width of the tape in the filler") USUAL(0.048F, 0.052F);
    float print PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Height at which the edges of the tape still show through") USUAL(0.0F, 0.0002F);
    material_fixings fixings MEANING("Screws or nails through each board, without a spacing for glued boards");
    material_constituent head MEANING("Metal of a head, in view where no filler covers it");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Radius of a head") USUAL(0.003F, 0.0045F);
    float spot PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Radius of the filler over one, 0 for bare heads") USUAL(0.02F, 0.05F);
    float sunk PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Depth a head was driven under the paper") USUAL(0.0003F, 0.001F);
    float dish PARAMETER(parameter_unit_meter, -0.005F, 0.005F, "Height at the middle of the filler over one, sunk below 0") USUAL(-0.0005F, 0.0004F);
    float popped PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the fixings that worked loose and push their filler out") USUAL(0.0F, 0.1F);
    float pop PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height one of them stands out") USUAL(0.0005F, 0.002F);
    uint32_t seed SEED("Draw of the hand that filled it");
    STAGE
} material_drywall;

static_assert(sizeof(material_joint_coat) == 16U && alignof(material_joint_coat) == 4U);

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

template <>
inline constexpr constant bool separate_formation<material_drywall> = false;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_drywall::operator()(const Surface_state substrate) const -> Surface_state {
    enum Stream : uint { straying = 1U, loosening = 2U, lifting = 3U };

    constexpr float thinnest = 0x1p-4F;

    struct Joint_filler {
        Dual<2> cover MEANING("Share of the board under filler");
        Dual<2> rise MEANING("Meters the filler stands over the faces");
        float thickness;
    };

    const Surface_state hung = recessed(boards.laid(substrate));
    const Surface_location at = hung.stock;
    const bool taped = coats.count > 0U;

    const auto inward = [&](const int axis) { return hung.unit.half_extent[axis] - metal::abs(hung.unit.within.point[axis]); };
    const bool butted = inward(0) < inward(1);
    const Dual<2> strayed = taped && wander > 0.0F ? rough(at, float3(coats.first[0].reach), brownian, branch(seed, straying)) * wander : Dual<2>();
    const Dual<2> away = strayed - hung.edge;
    const Joint_filler joint = fold(Steps<field_rows_limit>(coats.count), Joint_filler{.thickness = boards.edge.depth}, [&](const uint index, const Joint_filler below) {
        const material_joint_coat coat = coats.first[index];
        const float reach = coat.reach * (butted ? metal::max(butt, 1.0F) : 1.0F);
        const float fade = coat.feather * reach;
        const Dual<2> laid = unit_coverage(away - reach + 0.5F * fade, fade);
        const Dual<2> edged = outline_coverage(away - reach, finest_relief + 0.2F * fade) * coat.ridge;
        return Joint_filler{max(below.cover, laid), below.rise + laid * (coat.build + (butted && index == 0U ? crown : 0.0F)) + edged, below.thickness + coat.build};
    });
    const Dual<2> taping = taped && print > 0.0F ? shape_coverage(away - 0.5F * tape, 0.1F * tape) * print : Dual<2>();

    const Fixing fixing = fixings.nearest(hung);
    const Dual<2> spotted = fixing.covered(spot);
    const Dual<2> driven = fixing.covered(radius);
    const bool loose = unit_draws(fixing.key.x, seed, loosening).x < popped;

    const Dual<2> level = (metal::isfinite(hung.bed.value) ? hung.bed : hung.height) + joint.rise;
    const Dual<2> heaped = spotted.value > 0.0F ? spotted * (dish + sunk) * saturate(1.0F - fixing.distance() * (1.0F / spot)) : Dual<2>();
    const Dual<2> laid = max(joint.cover, spotted);
    const Dual<2> depth = laid * max(max(level - hung.height, heaped), 0.0F);
    const Dual<2> worn = max(hung.surroundings.worn, 0.0F);
    const auto beneath = with<&Surface_surroundings::worn>(hung.surroundings, max(worn - depth, 0.0F));
    const Surface_state papered = face(hung.with<&Surface_state::surroundings>(beneath)).with<&Surface_state::surroundings, &Surface_state::constituent>(hung.surroundings, 0U);

    const Dual<2> thicker = depth * safe_div(1.0F, joint.thickness);
    const Dried_layer dry = Dried_layer::of(cracks, papered, at, joint.thickness, worn, max(thicker, thinnest));
    const Layer_remains remains = dry.left(loss, blisters, papered, depth, {.thickness = thicker}, {}, INFINITY, branch(seed, lifting));
    const bool taken = remains.height.value < depth.value;
    const Dual<2> cover = laid * (taken ? Layer_section::remaining(remains.height).area : Dual<2>(1.0F)) * (1.0F - loss.bared(remains.gone, depth));
    const auto filled = [&]() __attribute__((always_inline)) {
        const Dual<2> top = (taken ? level + (remains.height - depth) : level) + dry.lifted(remains);
        const Surface_state filler = compound(hung.with<&Surface_state::height, &Surface_state::coat>(top, top));
        const Application_sample pad = sanding.laid(dry.crack.stock, 0.0F, 0.0F, hung.period);
        const auto rubbed = recolored(filler.surface, filler.surface.base.rgb * pad.tone, pad.closed.value);
        const auto sanded = filler.with<&Surface_state::surface, &Surface_state::pores, &Surface_state::constituent, &Surface_state::pieces>(rubbed, filler.pores * (1.0F - pad.closed), 1U, dry.plates)
                                .raised(pad.rise);
        return dry.cracked ? mineralized(sanded, dry.shown(remains.crazed), uint2(1U)) : sanded;
    };
    const Surface_state finished = (cover.value > 0.0F ? covered(papered, filled(), cover, 1.0F) : papered)
                                       .raised(taping + (loose ? max(spotted, driven) * pop : spotted * dish - driven * (1.0F - spotted) * sunk))
                                       .with<&Surface_state::stock, &Surface_state::edge, &Surface_state::gap_depth>(
                                           substrate.stock, taped ? Dual<2>(material_texel_unformed().edge_distance) : hung.edge, taped ? 0.0F : hung.gap_depth);
    const Dual<2> bare = driven * (1.0F - cover);
    const Surface_state screwed = bare.value > 0.0F ? finished.replaced(head.surface(), bare, 2U) : finished;
    const Dual<2> open = taped ? Dual<2>() : unit_coverage(-hung.edge);
    return pierced(open.value > 0.0F ? covered(screwed, hung, open, 1.0F) : screwed);
}

#endif
