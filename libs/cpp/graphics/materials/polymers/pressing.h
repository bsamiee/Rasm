#pragma once

#include "compounds.h"
#include "graphics/materials/organic/creases.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_granule_colors = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_granule {
    packed_float3 color COLOR("Color of a granule, linear Rec.709");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the granules that have it, the body keeping the rest");
} material_granule;

typedef struct ROLE(finish, 0.1F) material_granules {
    material_creases bed MEANING("Seams between the pressed granules, none at a steepness of 0");
    material_granule kinds MEANING("Granules mixed into those of the body")[material_granule_colors];
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of tone between granules") USUAL(0.0F, 0.3F);
    float standing PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Standard deviation of the height granules stand at, 0 for a face pressed or cut level") USUAL(0.0F, 0.0005F);
    float shoulder PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Distance from its seam over which a granule reaches that height") USUAL(0.0002F, 0.002F);
    float mottling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of tone between patches of the floor") USUAL(0.0F, 0.2F);
    float patch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of a patch, 0 for an even mix") USUAL(0.05F, 0.5F);
    uint32_t seed MEANING("Draw of the mix");
    STAGE
} material_granules;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_granules::operator()(const Surface_state held) const -> Surface_state {
    struct Picked {
        float3 own;
        float3 sum;
        float taken;
        float left;
    };

    const auto pressed = [&] {
        const Crease_relief found = sample_creases(bed, held.stock);
        const float4 draw = unit_draws(found.element, seed);
        const float3 bare = held.surface.base.rgb;
        const Picked picked = fold(Steps<material_granule_colors>(), Picked{bare, float3(0.0F), 0.0F, draw.x}, [&](const uint index, const Picked before) {
            const material_granule kind = kinds[index];
            const float3 tone(kind.color);
            const float share = metal::min(kind.share, 1.0F - before.taken);
            const float left = before.left - share;
            return Picked{before.left >= 0.0F && left < 0.0F ? tone : before.own, before.sum + share * tone, before.taken + share, left};
        });
        const float3 mean = picked.sum + (1.0F - picked.taken) * bare;
        const float3 tone = metal::mix(mean, picked.own * lognormal(shade, normal_quantile(draw.y)), found.seen) * uneven(held.stock, patch, mottling, branch(seed, 1U)).value;
        const Dual<2> stood = standing > 0.0F ? smoothstep(0.0F, shoulder, -found.edge) * (standing * found.seen * normal_quantile(draw.z)) : Dual<2>();
        return held.raised(stood - found.depth)
            .with<&Surface_state::surface, &Surface_state::pores, &Surface_state::pore_depth, &Surface_state::wear, &Surface_state::edge, &Surface_state::element>(
                recolored(held.surface, metal::min(tone, 1.0F)),
                max(held.pores, found.openness),
                max(held.pore_depth, safe_div(found.depth, found.openness)),
                metal::max(held.wear, bed.strain * found.openness.value),
                max(held.edge, found.edge),
                found.element);
    };
    return bed.formed() ? pressed() : held;
}

#endif
