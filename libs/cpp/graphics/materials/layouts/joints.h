#pragma once

#include "../../shading/primitives.h"
#include "../aggregates/matrix.h"
#include "../stage.h"
#ifdef __METAL_VERSION__
#include "../composition.h"
#include "../structure/relief.h"
#include "units.h"
#endif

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
    float parting PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance over which mortar holds to a unit, 0 letting it fall out anywhere") USUAL(0.001F, 0.01F);
    float smear PARAMETER(parameter_unit_one, 0.0F, 0.999F, "Share of the arris mortar was left on") USUAL(0.0F, 0.2F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance a smear spreads from the joint") USUAL(0.004F, 0.03F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Departure of a hole and of a smear each halving keeps") USUAL(0.4F, 0.7F);
    float tooling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How firmly a jointer compacts the wet paste and drags exposed sand");
    uint32_t seed MEANING("Draw of the hand that pointed it");
    STAGE
} material_pointing;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [JOINT_PROFILE]

inline auto material_joint::bedded(const Surface_state unit) const -> Surface_state {
    const float2 normal = planar_normal(unit.site, unit.edge);
    const float facing = metal::dot(normal, bearing(shed));
    const Dual<2> across = unit.gap.value > 0.0F ? min(2.0F * max(unit.edge, 0.0F) / unit.gap, 1.0F) : Dual<2>();
    const float profile = metal::max(fullness, 0.1F);
    const Dual<2> hollowed = swept([&](const float share) { return -hollow * (1.0F - metal::powr(1.0F - metal::saturate(share), profile)); }, across);
    const float gradient = metal::length_squared(unit.edge.slope);
    const float seen = metal::sqrt(safe_div(gradient, gradient + metal::max(unit.edge.slope_variance(), 0.0F), 1.0F));
    const Dual<2> section = hollowed - 0.5F * splay * facing * (1.0F - across) + min(unit.edge, 0.0F) * feather;
    const Dual<2> level = unit.bed - recess - 0.5F * metal::abs(splay) + mix(Dual<2>(-hollow * profile / (1.0F + profile)), section, seen);
    return unit.with<&Surface_state::stock, &Surface_state::height, &Surface_state::coat, &Surface_state::edge, &Surface_state::wear, &Surface_state::element, &Surface_state::part>(
        unit.site, level, level, -unit.edge, 0.0F, 0U, 0U);
}

// --- [MORTAR_PLACEMENT]

static inline auto rimmed(const Surface_state unit) -> Surface_state {
    return unit.raised(unit_coverage(-unit.edge).without_unresolved_variance() * unit.gap_depth).with<&Surface_state::gap_depth>(0.0F);
}

static inline auto pointed(const Surface_state unit, const Surface_state filling) -> Surface_state {
    const Surface_state rim = rimmed(unit);
    const Dual<2> open = unit_coverage(-rim.edge);
    const Dual<2> below = rim.coat - filling.coat;
    const Dual<2> over = below.value < 0.5F * metal::length(below.slope) ? coverage(below) : Dual<2>();
    return covered(rim, filling, max(open, over)).with<&Surface_state::edge, &Surface_state::gap_depth>(unit.edge, 0.0F);
}

inline auto material_pointing::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state bed = joint.bedded(held);
    const bool filled = unit_coverage(-held.edge).value > 0.0F || bed.coat.value + farthest_deviation * mortar.relief + mortar.sand.size + mortar.grit.size > held.coat.value;
    const float behind = safe_div(metal::max(-held.edge.value, 0.0F), reach, INFINITY);
    const float bare = normal_quantile(1.0F - metal::clamp(smear, FLT_EPSILON, 1.0F - FLT_EPSILON));
    const bool beside = smear > 0.0F && reach > 0.0F && behind < farthest_deviation - bare;
    const auto worked = [&] {
        const auto fallen = [&] {
            const Dual<2> detached = parting > 0.0F ? smootherstep(saturate(held.edge * (1.0F / parting))) : Dual<2>(1.0F);
            const Dual<2> failed = exceeding(ruggedness(held.site, crumble, raggedness, branch(seed, 1U)), normal_quantile(1.0F - missing), 1.0F / farthest_deviation);
            return failed * detached * cavity;
        };
        const Dual<2> hole = missing * crumble > 0.0F ? fallen() : Dual<2>();
        const Surface_state recessed = bed.with<&Surface_state::constituent>(held.constituent + 1U).raised(-hole);
        const Dual<2> pressure = (1.0F - saturate(hole * safe_div(1.0F, cavity))) * tooling;
        const material_matrix paste = with<&material_matrix::porosity, &material_matrix::relief>(mortar, mortar.porosity * (1.0F - pressure.value), mortar.relief * (1.0F - pressure.value));
        const auto tooled = [&] {
            const Surface_location path{float3(held.site.point.xy, held.edge.value), float3(held.site.dx.xy, held.edge.slope.x), float3(held.site.dy.xy, held.edge.slope.y)};
            const float grain = mortar.sand.size;
            const float run = metal::max(grain, held.gap.value);
            return undulation(path, float3(run, run, grain), branch(seed, 3U)) * pressure * (grain * mortar.sand.share * mortar.sand.relief);
        };
        const Dual<2> drag = pressure.value * mortar.sand.size * mortar.sand.share > 0.0F ? tooled() : Dual<2>();
        const Surface_state filling = (recessed >> paste).raised(drag);
        const auto smeared = [&] {
            const Dual<2> thickness = max(ruggedness(held.site, 2.0F * reach, raggedness, seed) - bare + min(held.edge, 0.0F) * (1.0F / reach), 0.0F);
            const Dual<2> share = 1.0F - exp(thickness * -farthest_deviation);
            const Surface_state residue =
                filling.with<&Surface_state::height, &Surface_state::coat, &Surface_state::edge, &Surface_state::gap_depth>(held.height, held.coat, held.edge, held.gap_depth).raised(mortar.sand.size);
            return share.value > 0.0F ? blended(held, residue, share) : held;
        };
        const Surface_state face = beside ? smeared() : held;
        return filled ? pointed(face, filling) : face;
    };
    return metal::isfinite(held.bed.value) && (filled || beside) ? worked() : held;
}

#endif
