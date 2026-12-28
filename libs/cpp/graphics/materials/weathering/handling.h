#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 0.1F) material_scratches {
    material_strands strokes;
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the strokes");
    float sweep PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Radius of the arcs a hand wipes, 0 for straight strokes");
    packed_float3 splinters COLOR("Color of crushed matter left in a stroke, linear Rec.709");
    float filling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the stroke that matter fills");
    float reference PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Hardness of the matter their depth is stated for, Mohs over 10, softer matter scored deeper and harder less, 0 for strokes alike in everything")
        USUAL(0.0F, 0.7F);
#ifdef __METAL_VERSION__
    auto cut(const Surface_state held) const -> struct Strand_contact;
#endif
    WEAR
} material_scratches;

typedef struct ROLE(join, 0.2F) material_stripping {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Area polished or stripped. The second input supplies the buried material");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth removed through the stack") USUAL(0.00001F, 0.002F);
    float polish PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the remaining face roughness removed by contact");
    JOIN
} material_stripping;

#ifdef __METAL_VERSION__

#include "graphics/materials/composition.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_scratches::cut(const Surface_state held) const -> Strand_contact {
    constexpr float softest = 0.05F;
    constexpr float sinking = 0.85F;
    const Strand_contact marks = strokes.contact(sweep > 0.0F ? arc_guide(held.site, direction, sweep) : straight_guide(held.site, direction));
    const auto scored = [&] { return with<&Strand_contact::height>(marks, marks.height * powr(reference / max(held.hardness.without_unresolved_variance(), softest), sinking)); };
    return reference > 0.0F ? scored() : marks;
}

inline auto material_scratches::lost(const Surface_state held) const -> Dual<2> { return max(-cut(held).height, 0.0F); }

inline auto material_scratches::operator()(const Surface_state held, const Dual<2> taken) const -> Surface_state {
    const Strand_contact marks = cut(held);
    const Dual<2> rise = (taken + marks.height).without_unresolved_variance();
    return held.with<&Surface_state::height, &Surface_state::coat>(held.height + rise * (1.0F - held.surface.coat.a), held.coat + rise)
        .replaced(beneath(held.surface, float3(splinters)), filling * marks.coverage(), held.constituent, held.pores);
}

inline auto material_stripping::operator()(const Surface_state held, const Surface_state below, const Dual<2> area) const -> Surface_state {
    const Dual<2> cut = held.coat - depth;
    const Dual<2> toward = below.coat - cut;
    const Dual<2> reached = depth + held.surroundings.worn.value > 0.0F ? shape_coverage(-toward) : Dual<2>();
    const auto polished = [&](const Surface_state face) {
        const auto smooth = with<&metal_surface_properties::roughness, &metal_surface_properties::coat_roughness>(
            face.surface, face.surface.roughness * (1.0F - polish), face.surface.coat_roughness * (1.0F - polish));
        return face.with<&Surface_state::surface, &Surface_state::wear>(smooth, metal::max(polish, face.wear));
    };
    const auto upper = polished(held.raised(-depth));
    const auto lower = polished(below.raised(-max(toward, 0.0F)));
    return blended(held, blended(upper, lower, reached), area);
}

#endif
