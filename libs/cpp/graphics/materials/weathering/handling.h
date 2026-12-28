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

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/location.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_scratches::cut(const Surface_state held) const -> Strand_contact {
    constexpr float softest = 0.05F;
    constexpr float sinking = 0.85F;
    const Strand_contact marks = strokes.contact(sweep > 0.0F ? arc_guide(held.site, direction, sweep) : straight_guide(held.site, direction, held.period));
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

#endif
