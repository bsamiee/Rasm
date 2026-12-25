#pragma once

#include "../aggregates/matrix.h"
#include "units.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_pointing {
    material_matrix mortar;
    float smear PARAMETER(parameter_unit_one, 0.0F, 0.999F, "Share of the arris mortar was left on") USUAL(0.0F, 0.2F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance a smear spreads from the joint") USUAL(0.004F, 0.03F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Departure of its border each halving keeps") USUAL(0.4F, 0.7F);
    uint32_t seed MEANING("Draw of the hand that pointed it");
    STAGE
} material_pointing;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_pointing::operator()(const Surface_state held) const -> Surface_state {
    const float crest = farthest_deviation * mortar.relief + mortar.sand.size;
    const bool filled = held.edge.value > 0.0F || held.bed.value + crest > held.coat.value;
    const float behind = safe_div(metal::max(-held.edge.value, 0.0F), reach, INFINITY);
    const float bare = normal_quantile(1.0F - metal::clamp(smear, FLT_EPSILON, 1.0F - FLT_EPSILON));
    const bool beside = smear > 0.0F && behind < farthest_deviation - bare;
    const auto worked = [&] {
        const Surface_state filling = bedded(held).with<&Surface_state::constituent>(held.constituent + 1U) >> mortar;
        const auto smeared = [&] {
            const float thickness = metal::max(ruggedness(held.stock, 2.0F * reach, raggedness, seed).value - bare - behind, 0.0F);
            const float share = 1.0F - metal::exp(-farthest_deviation * thickness);
            return share > 0.0F ? blended(held, filling.raised(held.height - filling.height + share * mortar.sand.size), share) : held;
        };
        const Surface_state face = beside ? smeared() : held;
        return filled ? pointed(face, filling) : face;
    };
    return metal::isfinite(held.bed.value) && (filled || beside) ? worked() : held;
}

#endif
