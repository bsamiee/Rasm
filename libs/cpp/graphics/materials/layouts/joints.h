#pragma once

#include "../aggregates/matrix.h"
#include "../composition.h"
#include "../../shading/primitives.h"
#include "../stage.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_joint {
    float recess PARAMETER(parameter_unit_meter, -0.02F, 0.2F, "Depth behind the faces it meets, overfilled below 0") USUAL(0.0F, 0.01F);
    float hollow PARAMETER(parameter_unit_meter, -0.05F, 0.05F, "Further depth at the middle, a bead below 0") USUAL(-0.005F, 0.005F);
    float fullness PARAMETER(parameter_unit_one, 0.1F, 64.0F, "Exponent of the hollow: 1 a V, 2 round, more flatter");
    float splay PARAMETER(parameter_unit_meter, -0.05F, 0.05F, "Fall from the side it sheds toward to the other, struck below 0") USUAL(-0.006F, 0.006F);
    float shed PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction it sheds water toward");
    float feather PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Slope at which the filling thins over a unit's face, less smearing it further") USUAL(0.2F, 4.0F);
#ifdef __METAL_VERSION__
    auto bedded(const Surface_state unit) const -> Surface_state;
#endif
} material_joint;

typedef struct ROLE(finish, 0.5F) material_pointing {
    material_matrix mortar;
    material_joint joint;
    float missing PARAMETER(parameter_unit_one, 0.0F, 0.999F, "Share of the joint its mortar fell out of") USUAL(0.0F, 0.1F);
    float cavity PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Depth left where it fell out") USUAL(0.005F, 0.03F);
    float crumble PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between places it fell out") USUAL(0.02F, 0.1F);
    float parting PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance from a unit over which mortar starts to hold, 0 letting it fall out anywhere") USUAL(0.001F, 0.01F);
    float smear PARAMETER(parameter_unit_one, 0.0F, 0.999F, "Share of the arris mortar was left on") USUAL(0.0F, 0.2F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance a smear spreads from the joint") USUAL(0.004F, 0.03F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Departure of a hole and of a smear each halving keeps") USUAL(0.4F, 0.7F);
    uint32_t seed MEANING("Draw of the hand that pointed it");
    STAGE
} material_pointing;

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_joint material_joint_flush = {.fullness = 2.0F, .feather = 1.0F};
PRESET material_joint material_joint_concave = {.recess = 0.001F, .hollow = 0.003F, .fullness = 2.0F, .feather = 2.0F};
PRESET material_joint material_joint_vee = {.recess = 0.001F, .hollow = 0.004F, .fullness = 1.0F, .feather = 2.0F};
PRESET material_joint material_joint_raked = {.recess = 0.01F, .fullness = 2.0F, .feather = 4.0F};
PRESET material_joint material_joint_weathered = {.fullness = 2.0F, .splay = 0.005F, .shed = 1.5708F, .feather = 2.0F};
PRESET material_joint material_joint_struck = {.fullness = 2.0F, .splay = -0.005F, .shed = 1.5708F, .feather = 2.0F};
PRESET material_joint material_joint_beaded = {.recess = 0.005F, .hollow = -0.004F, .fullness = 2.0F, .feather = 4.0F};

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_joint::bedded(const Surface_state unit) const -> Surface_state {
    const float2 normal = safe_normalize(unit.site.dx.xy * unit.edge.slope.x + unit.site.dy.xy * unit.edge.slope.y);
    const float facing = metal::dot(normal, bearing(shed));
    const Dual<2> across = unit.gap > 0.0F ? min(max(unit.edge, 0.0F) * (2.0F / unit.gap), 1.0F) : Dual<2>();
    const Dual<2> hollowed = swept([this](const float share) { return -hollow * (1.0F - metal::powr(1.0F - metal::saturate(share), fullness)); }, across);
    const Dual<2> level = unit.bed + hollowed - recess - 0.5F * (metal::abs(splay) + splay * facing * (1.0F - across)) + min(unit.edge, 0.0F) * feather;
    return unit.with<&Surface_state::stock, &Surface_state::height, &Surface_state::coat, &Surface_state::edge, &Surface_state::wear>(unit.site, level, level, -unit.edge, 0.0F);
}

static inline auto pointed(const Surface_state unit, const Surface_state filling) -> Surface_state { return blended(unit, filling, max(coverage(unit.coat - filling.coat), coverage(-unit.edge))); }

inline auto material_pointing::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state bed = joint.bedded(held);
    const bool filled = held.edge.value > 0.0F || bed.coat.value + farthest_deviation * mortar.relief + mortar.sand.size > held.coat.value;
    const float behind = safe_div(metal::max(-held.edge.value, 0.0F), reach, INFINITY);
    const float bare = normal_quantile(1.0F - metal::clamp(smear, FLT_EPSILON, 1.0F - FLT_EPSILON));
    const bool beside = smear > 0.0F && behind < farthest_deviation - bare;
    const auto worked = [&] {
        const auto fallen = [&] { return exceeding(ruggedness(held.site, crumble, raggedness, branch(seed, 1U)) - max(held.edge, 0.0F) * safe_div(1.0F, parting), normal_quantile(1.0F - missing), 1.0F / farthest_deviation) * cavity; };
        const Dual<2> hole = missing * crumble > 0.0F ? fallen() : Dual<2>();
        const Surface_state filling = bed.with<&Surface_state::constituent>(held.constituent + 1U).raised(-hole) >> mortar;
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
