#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 0.05F) material_pilling {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Area of the pills over that of the cloth") USUAL(0.0F, 0.1F);
    float size PARAMETER(parameter_unit_meter, 0.0001F, 0.02F, "Diameter of the largest pill") USUAL(0.0005F, 0.004F);
    float least PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Diameter of the smallest over that of the largest");
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of a pill from a round lump over its radius") USUAL(0.1F, 0.5F);
    float height PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of a pill over its diameter") USUAL(0.2F, 0.6F);
    float fiber PARAMETER(parameter_unit_meter, 0.000001F, 0.001F, "Diameter of the fibers wound into it");
    float pale PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the dye a pill lost");
    uint32_t seed MEANING("Draw of the pills");
    STAGE
} material_pilling;

typedef struct ROLE(finish, 0.5F) material_folds {
    material_strands lines MEANING("Folds pressed into the cloth");
    float wear PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the dye lost along a fold") USUAL(0.0F, 0.4F);
    STAGE
} material_folds;

#ifdef __METAL_VERSION__

#include "graphics/materials/coatings/dye.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/location.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_pilling::operator()(const Surface_state held) const -> Surface_state {
    struct Pills {
        Dual<2> rise = 0.0F;
        float cover = 0.0F;
        float tone = 0.0F;
    };

    const Surface_location at = held.stock;
    const float strand = 3.0F * fiber;
    const Dual<2> noise = gradient_noise(branch(seed, 5U))(at.point.xy / strand, at.footprint() / strand);
    const Dual<2> wound = noise.pulled_back(metal::float2x2(at.dx.xy / strand, at.dy.xy / strand));
    const auto rolled = [&](const Pills over, const Boolean_element<2> pill) -> Pills {
        const Dual<2> peer = gradient_noise(branch(seed, 3U))(pill.local.value() + 9.0F * pill.draw.xy);
        const Dual<2> lump = 1.0F + raggedness * (composed<2>(peer, pill.local) - 0.5F);
        const Dual<2> inside = 1.0F - length_squared(pill.local) / squared(lump);
        const auto ball = [&] { return max(over.rise, sqrt(inside) * (1.0F + wound * height) * (2.0F * height * pill.radius)); };
        const float cover = coverage(-inside).value;
        return {inside.value > 0.0F ? ball() : over.rise, metal::max(over.cover, cover), cover > over.cover ? noise.value : over.tone};
    };
    const Pills pills = boolean_fold<2>(Boolean_model{.share = -metal::log(metal::max(1.0F - share, FLT_EPSILON)), .size = size, .least = least, .stray = 0.5F * raggedness},
        at,
        seed,
        Pills{},
        rolled,
        [&](const Pills over, const Pills drawn, const Boolean_level sieve) -> Pills {
            return {over.rise + drawn.rise * sieve.seen + sieve.bowls(2.0F * height), metal::mix(share, drawn.cover, sieve.seen), drawn.tone * sieve.seen};
        });
    return redyed(held, [&](const float3 own) { return own * metal::mix(1.0F, (1.0F - pale) * metal::exp(pills.tone), pills.cover); }).raised(pills.rise);
}

inline auto material_folds::operator()(const Surface_state held) const -> Surface_state {
    const Tooled_relief sample = lines.drawn<material_strand_candidates, Tooled_relief>(straight_guide(held.stock, 0.0F));
    const Surface_state worn = redyed(held, [&](const float3 own) { return own * (1.0F - wear * metal::saturate(sample.height.value / metal::max(metal::abs(lines.depth), FLT_MIN))); });
    return worn.raised(sample.height).with<&Surface_state::surface>(roughened(worn.surface, sample.spread, held.stock));
}

#endif
