#pragma once

#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "units.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(joints) material_joint_line {
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Width of the line, 0 for none") USUAL(0.002F, 0.03F);
    float rise PARAMETER(parameter_unit_meter, -0.05F, 0.05F, "Height it stands over the face of the joint, a line scored into it below 0") USUAL(-0.003F, 0.006F);
    float fullness PARAMETER(parameter_unit_one, 0.1F, 64.0F, "Exponent of its section: 1 a V, 2 round, more flat with square sides");
    float ruled PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "How far it keeps to the grid the wall was set out on: 0 halfway between the pieces as they came to lie, 1 true, whatever they do beneath it");
#ifdef __METAL_VERSION__
    auto across(const Surface_state unit) const -> Dual<2>;
#endif
} material_joint_line;

typedef struct SUBJECT(joints) material_joint {
    float recess PARAMETER(parameter_unit_meter, -0.02F, 0.2F, "Depth behind the faces it meets, overfilled below 0") USUAL(0.0F, 0.01F);
    float hollow PARAMETER(parameter_unit_meter, -0.05F, 0.05F, "Further depth at the middle, a bead below 0") USUAL(-0.005F, 0.005F);
    float fullness PARAMETER(parameter_unit_one, 0.1F, 64.0F, "Exponent of the hollow: 1 a V, 2 round, more flatter");
    float splay PARAMETER(parameter_unit_meter, -0.05F, 0.05F, "Fall from the side it sheds toward to the other, struck below 0") USUAL(-0.006F, 0.006F);
    float shed PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction it sheds water toward, clockwise from the right, a quarter turn straight down");
    float feather PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Slope at which the filling thins over a unit's face, less smearing it further") USUAL(0.2F, 4.0F);
    material_joint_line line MEANING("Line a tool ran along the middle of it, scored in or left standing");
#ifdef __METAL_VERSION__
    auto bedded(const Surface_state unit) const -> Surface_state;
#endif
} material_joint;

typedef struct ROLE(join, 1.0F) SUBJECT(joints) material_joint_filler {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the joint the second surface fills");
    uint32_t joint WORD("Joint it fills, every joint where none is stated");
    material_joint section MEANING("Shape of its face and how deep that lies");
    JOIN
} material_joint_filler;

typedef struct ROLE(finish, 0.5F) SUBJECT(joints) material_pointing {
    material_mix mortar;
    material_joint joint;
    float missing PARAMETER(parameter_unit_one, 0.0F, 0.999F, "Share of the joint its mortar fell out of") USUAL(0.0F, 0.1F);
    float cavity PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Depth left where it fell out") USUAL(0.005F, 0.03F);
    float crumble PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between places it fell out") USUAL(0.02F, 0.1F);
    float parting PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance over which mortar holds to a unit, 0 letting it fall out anywhere") USUAL(0.001F, 0.01F);
    float smear PARAMETER(parameter_unit_one, 0.0F, 0.999F, "Share of the arris mortar was left on") USUAL(0.0F, 0.2F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance a smear spreads from the joint") USUAL(0.004F, 0.03F);
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Hurst exponent of the outline of a hole and of a smear, 1 for smooth bays and 0.4 for a border that breaks into islands") USUAL(0.4F, 1.0F);
    float tooling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How firmly a jointer compacts the wet paste and drags exposed sand");
    material_guide adhesion PARAMETER(parameter_unit_one,
        0.0F,
        10.0F,
        "Strength of the mortar over that of the units, read once for a whole unit. A crack goes round a unit the weaker its mortar is, and cuts straight through from 1, as where it follows nothing")
        USUAL(0.1F, 1.0F);
    uint32_t named WORD("Joint it points, as the beds or those of an arch, every joint where none is stated");
    uint32_t ribbon PARAMETER(parameter_unit_one, 0, 1, "1 where its mortar lies on the line alone, over a joint that is filled already, as the white ribbon of tuck pointing");
    uint32_t seed SEED("Draw of the hand that pointed it");
#ifdef __METAL_VERSION__
    auto bonded(const Surface_state held, const Surface_state wall) const -> Surface_state;
#endif
    STAGE
} material_pointing;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [JOINT_PROFILE]

MEANING("Distance from the middle of the line over half its width, far off where neither a neighbor nor the grid is near") [[gnu::always_inline]] inline auto material_joint_line::across(
    const Surface_state unit) const -> Dual<2> {
    constexpr float far = 0x1p20F;
    const Dual<2> between = unit.gap.value > 0.0F ? 0.5F * (unit.gap - max(unit.edge, 0.0F) - unit.edge) : Dual<2>(far);
    const Dual<2> grid = abs(unit.unit.set_out.field());
    return (!metal::isfinite(grid.value) ? between : unit.gap.value > 0.0F ? mix(between, grid, ruled) : grid) * safe_div(2.0F, width);
}

[[gnu::always_inline]] inline auto material_joint::bedded(const Surface_state unit) const -> Surface_state {
    const Dual<2> facing = dot(border_normal(unit.site, unit.edge), bearing(shed));
    const Dual<2> across = unit.gap.value > 0.0F ? min(2.0F * max(unit.edge, 0.0F) / unit.gap, 1.0F) : Dual<2>();
    const float profile = metal::max(fullness, 0.1F);
    const Dual<2> hollowed = -hollow * crowned(profile, true)(1.0F - across);
    const Dual<2> grade = length(gradient(unit.edge.without_unresolved_variance()));
    const float hidden = metal::max(unit.edge.slope_variance(), 0.0F);
    const Dual<2> seen = hidden > 0.0F ? grade / length(grade, Dual<2>(metal::sqrt(hidden))) : Dual<2>(1.0F);
    const Dual<2> section = hollowed - 0.5F * splay * facing * (1.0F - across) + min(unit.edge, 0.0F) * feather;
    const Dual<2> lined = line.width > 0.0F && line.rise != 0.0F ? crowned(metal::max(line.fullness, 0.1F))(line.across(unit)) * line.rise : Dual<2>();
    const Dual<2> level = lined + unit.bed - recess - 0.5F * metal::abs(splay) + mix(Dual<2>(-hollow * profile / (1.0F + profile)), section, seen);
    const auto parted = with<&Surface_unit::broken, &Surface_unit::break_depth>(unit.unit, Differential{}, Differential{});
    return unit.with<&Surface_state::stock,
        &Surface_state::height,
        &Surface_state::coat,
        &Surface_state::edge,
        &Surface_state::wear,
        &Surface_state::heat,
        &Surface_state::element,
        &Surface_state::part,
        &Surface_state::unit>(site_in_view(unit), level, level, -unit.edge, 0.0F, 0.0F, 0U, 0U, parted);
}

// --- [FILLING]

MEANING("A joint filled by another surface over the share of the area it takes, less where wear went through a filling that lies so far back") [[gnu::always_inline]] static inline auto pointed(
    const Surface_state unit, const Surface_state filling, const float recess = INFINITY, const Dual<2> area = 1.0F) -> Surface_state {
    const auto filled = [&] {
        const Surface_state faces = faced(unit);
        const Dual<2> below = faces.coat - filling.coat;
        const Dual<2> over = shape_coverage(below, metal::sqrt(12.0F * below.variance));
        return covered(faces, filling, max(unit_coverage(-unit.edge), over)).with<&Surface_state::edge, &Surface_state::gap_depth>(unit.edge, 0.0F);
    };
    const Dual<2> worn = unit.surroundings.worn;
    const float thickness = unit.gap_depth - metal::max(recess, 0.0F);
    const Dual<2> share = thickness > 0.0F && worn.value > 0.0F ? area * (1.0F - smoothstep(0.9F * thickness, thickness, worn)) : area;
    const Surface_state whole = metal::isfinite(unit.bed.value) ? filled() : unit;
    const auto opened = [&] {
        const Surface_state open = recessed(unit);
        return covered(open, whole, share).with<&Surface_state::edge, &Surface_state::gap_depth>(unit.edge, share.value > 0.5F ? 0.0F : open.gap_depth);
    };
    return share.value < 1.0F ? opened() : whole;
}

[[gnu::always_inline]] inline auto material_joint_filler::operator()(const Surface_state held, const Surface_state second, const Dual<2> area) const -> Surface_state {
    const auto filled = [&] {
        const Surface_state bed = section.bedded(held);
        const Surface_state filling =
            second.raised(bed.height)
                .with<&Surface_state::edge, &Surface_state::bed, &Surface_state::gap, &Surface_state::corner, &Surface_state::unit>(bed.edge, held.bed, held.gap, held.corner, bed.unit);
        return pointed(held, filling, section.recess, area);
    };
    const bool stated = joint == 0U || joint == held.unit.joint;
    return stated && area.value > 0.0F && metal::isfinite(held.bed.value) && !runs_through(held) ? filled() : held;
}

[[gnu::always_inline]] inline auto material_pointing::bonded(const Surface_state held, const Surface_state wall) const -> Surface_state {
    const auto strength = [&](const float3 middle, const float3 half_extent, const float3 along) {
        const float2 lengthwise = 2.0F * half_extent.x * float2(along.x, -along.y);
        const float2 upright = 2.0F * half_extent.y * float2(along.y, along.x);
        return adhesion.mean(float2(middle.x, -middle.y), metal::float2x2(lengthwise, upright));
    };
    const auto told = [&] {
        const float own = strength(held.unit.center, held.unit.half_extent, held.unit.along);
        const float other = held.unit.neighbor.element != 0U ? strength(held.unit.neighbor_center, held.unit.neighbor_half_extent, held.unit.neighbor_along) : own;
        return wall.with<&Surface_state::unit, &Surface_state::pieces>(
            with<&Surface_unit::adhesion>(wall.unit, metal::packed_float2(own, other)), own < 1.0F ? held.pieces.parted(held.unit.piece(held.edge)) : wall.pieces);
    };
    return adhesion.stated() && held.unit.own.element != 0U ? told() : wall;
}

[[gnu::always_inline]] inline auto material_pointing::operator()(const Surface_state held) const -> Surface_state {
    const Surface_state bed = joint.bedded(held);
    const float grain = mortar.aggregate.packing.volume > 0.0F ? mortar.aggregate.packing.grading.coarsest() : 0.0F;
    const bool filled = unit_coverage(-held.edge).value > 0.0F || bed.coat.value + mortar.crest() + grain > held.coat.value;
    const float behind = safe_div(metal::max(-held.edge.value, 0.0F), reach, INFINITY);
    const float bare = normal_quantile(1.0F - metal::clamp(smear, FLT_EPSILON, 1.0F - FLT_EPSILON));
    const bool beside = smear > 0.0F && reach > 0.0F && behind < farthest_deviation - bare;
    const auto worked = [&] {
        const auto fallen = [&] {
            const Dual<2> detached = parting > 0.0F ? smootherstep(saturate(held.edge * (1.0F / parting))) : Dual<2>(1.0F);
            const Dual<2> failed = patches(rough(held.site, crumble, hurst, branch(seed, 1U)), missing, 1.0F / farthest_deviation);
            return failed * detached * cavity;
        };
        const Dual<2> hole = missing * crumble > 0.0F ? fallen() : Dual<2>();
        const Surface_state recessed = bed.with<&Surface_state::constituent>(held.constituent + 1U).raised(-hole);
        const Dual<2> pressure = (1.0F - saturate(hole * safe_div(1.0F, cavity))) * tooling;
        const auto tooled = [&] {
            const float width = metal::max(grain, finest_relief);
            const Dual<2> run = max(width, held.gap);
            const Dual<2> x = plane_axis(held.site, float2(1.0F, 0.0F)) / run;
            const Dual<2> y = plane_axis(held.site, float2(0.0F, 1.0F)) / run;
            const Place<3, 2, true> path{.at = {{{x, y, held.edge / width}}}, .pixel = metal::float2x2(1.0F)};
            return gradient_noise(branch(seed, 3U))(path) * pressure * (mortar.exposure.recess * mortar.aggregate.packing.volume);
        };
        const Dual<2> drag = pressure.value * mortar.exposure.recess * mortar.aggregate.packing.volume * grain > 0.0F ? tooled() : Dual<2>();
        const Surface_state filling = mortar.formed(recessed, {.pressed = pressure, .openness = 1.0F - pressure, .standing = 1.0F - pressure}).raised(drag);
        const auto smeared = [&] {
            const Dual<2> thickness = positive_part(rough(held.site, 2.0F * reach, hurst, seed) - bare + min(held.edge, 0.0F) * (1.0F / reach));
            const Dual<2> share = -expm1(thickness * -farthest_deviation);
            const Surface_state residue =
                filling.with<&Surface_state::height, &Surface_state::coat, &Surface_state::edge, &Surface_state::gap_depth>(held.height, held.coat, held.edge, held.gap_depth).raised(grain);
            return share.value > 0.0F ? blended(held, residue, share) : held;
        };
        const Surface_state face = beside ? smeared() : held;
        return filled ? pointed(face, filling, joint.recess) : face.with<&Surface_state::gap_depth>(0.0F);
    };
    const auto ribboned = [&] {
        const Dual<2> cover = shape_coverage((abs(joint.line.across(held)) - 1.0F) * (0.5F * joint.line.width)) * (1.0F - held.surroundings.pierced(joint.line.rise));
        const Surface_state strip = mortar.formed(bed.with<&Surface_state::constituent>(held.constituent + 1U), {.pressed = tooling, .openness = 1.0F, .standing = 0.0F});
        return cover.value > 0.0F ? covered(held, strip, cover).with<&Surface_state::edge, &Surface_state::gap_depth>(held.edge, held.gap_depth) : held;
    };
    const bool points = metal::isfinite(held.bed.value) && (named == 0U || named == held.unit.joint) && !runs_through(held);
    return !points ? held : ribbon != 0U ? ribboned() : bonded(held, filled || beside ? worked() : held.with<&Surface_state::gap_depth>(0.0F));
}

#endif
