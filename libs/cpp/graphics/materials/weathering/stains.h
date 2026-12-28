#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 0.3F) material_stain {
    packed_float3 color COLOR("Color the liquid leaves on white cloth, linear Rec.709");
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between spills, 0 for none") USUAL(0.05F, 1.0F);
    float size PARAMETER(parameter_unit_meter, 0.001F, 2.0F, "Radius of the largest spill, and depth a drawn front is felt to") USUAL(0.01F, 0.1F);
    float front PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Distance inside one more wetted place, as a corner or an edge a shape or stroke draws, 0 and below where that water never came");
    float strength PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Matter left inside a spill against a full stain") USUAL(0.05F, 1.0F);
    float tide PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Matter drying carried to the edge") USUAL(0.0F, 2.0F);
    float washing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the body's own color, as browning, size or loose dye, that the liquid dissolved and drying carried to the edge")
        USUAL(0.0F, 0.4F);
    float rim PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Width of that edge") USUAL(0.0005F, 0.004F);
    float inset PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance inside the edge at which that matter gave out, near 0 for sugar and more for gum, size and salt") USUAL(0.0F, 0.004F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the edge strays, over the radius") USUAL(0.05F, 0.4F);
    uint32_t rewettings PARAMETER(parameter_unit_one, 0, 7, "Further times each place was wetted and dried");
    float shrinking PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Reach of each such time over the one before. A smaller one leaves its line inside, a larger one takes up the lines it covers")
        USUAL(0.5F, 1.1F);
    float wet PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores inside that still hold the liquid");
    uint32_t seed MEANING("Draw of the spills");
#ifdef __METAL_VERSION__
    auto dried(const struct Dried_matter held, const float inside, const float radius, const float pixel) const -> Dried_matter;
#endif
    STAGE
} material_stain;

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/sheets.h"

struct Dried_matter {
    float kept MEANING("Color of the body here over what it held before") = 1.0F;
    float left MEANING("Matter of the liquid") = 0.0F;
    float reached MEANING("Share of the pixel the liquid came to") = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_stain::dried(const Dried_matter held, const float inside, const float radius, const float pixel) const -> Dried_matter {
    constexpr float sharpness = 0.15F;
    const float breadth = metal::max(rim, pixel);
    const float edge = metal::max(sharpness * rim, pixel);
    const float gathered = washing * radius / (2.0F * rim);
    return fold(Steps<8U>(1U + rewettings), held, [&](const uint index, const Dried_matter before) -> Dried_matter {
        const float deep = inside + radius * (metal::powr(metal::max(shrinking, FLT_EPSILON), float(index)) - 1.0F);
        const float reached = metal::smoothstep(0.0F, 2.0F * edge, deep);
        const float past = deep - edge - inset;
        const float line = reached * rim / breadth * metal::exp(-metal::max(past, -past / sharpness) / breadth);
        const float undissolved = 1.0F - washing * reached;
        return {before.kept * undissolved + gathered * line, before.left * undissolved + strength * reached + tide * line, metal::max(before.reached, reached)};
    });
}

inline auto material_stain::operator()(const Surface_state held) const -> Surface_state {
    constexpr float smallest = 0.3F;
    const Surface_location at = held.stock;
    const float pixel = at.footprint();
    const float stray = raggedness > 0.0F ? raggedness * rough(at, size, brownian, branch(seed, 1U)).value : 0.0F;
    const Dried_matter spilled = boolean_fold<2>(
        Boolean_model{.size = 2.0F * size, .least = smallest, .spacing = spacing, .stray = raggedness},
        at,
        seed,
        Dried_matter{},
        [&](const Dried_matter before, const Boolean_element<2> spill) { return dried(before, spill.radius * (1.0F + stray - metal::length(spill.local.value())), spill.radius, pixel); },
        [&](const Dried_matter before, const Dried_matter after, const Boolean_level level) -> Dried_matter {
            const float share = -expm1(-level.share);
            return {
                before.kept * metal::mix(1.0F, after.kept, level.seen),
                before.left + metal::mix(share * strength, after.left, level.seen),
                metal::max(before.reached, metal::mix(share, after.reached, level.seen))
            };
        });
    const Dried_matter found = front > 0.0F ? dried(spilled, front - size * metal::abs(stray), size, pixel) : spilled;
    const Band_spectrum matter = Pigment::from(float3(color)).absorption * found.left;
    const auto stained = [&] { return shading::repigmented(held.surface, [&](const Pigment own) { return Pigment{own.absorption * found.kept + own.scattering * matter, own.scattering}; }); };
    return found.reached > 0.0F ? held.with<&Surface_state::surface, &Surface_state::moisture>(stained(), Differential(max(held.moisture.field(), wet * found.reached))) : held;
}

#endif
