#pragma once

#include "data/parameters/vectors.h"
#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/structure/constituents.h"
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
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Length and height between lines of a grid ruled over the wall, 0 for the grid its units were laid on");
    packed_float2 origin PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Crossing of the first bed and upright lines on the wall, y up") USUAL(-0.03F, 0.03F);
    float second PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Length after the first to the next upright, 0 for one length");
    float stagger PARAMETER(parameter_unit_meter, -2.0F, 2.0F, "Shift of the uprights on every second course");
    float ruled PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "How far it keeps to the grid the wall was set out on: 0 halfway between the pieces as they came to lie, 1 true, whatever they do beneath it");
#ifdef __METAL_VERSION__
    auto across(const Surface_state& unit) const -> Dual<2>;
#endif
} material_joint_line;

typedef struct SUBJECT(joints) material_joint {
    float recess PARAMETER(parameter_unit_meter, -0.02F, 0.2F, "Depth behind the faces it meets, overfilled below 0") USUAL(0.0F, 0.01F);
    float hollow PARAMETER(parameter_unit_meter, -0.05F, 0.05F, "Further depth at the middle, a bead below 0") USUAL(-0.005F, 0.005F);
    float fullness PARAMETER(parameter_unit_one, 0.1F, 64.0F, "Exponent of the hollow: 1 a V, 2 round, more flatter");
    float splay PARAMETER(parameter_unit_meter, -0.05F, 0.05F, "Fall from the side it sheds toward to the other, struck below 0") USUAL(-0.006F, 0.006F);
    float shed PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction it sheds water toward, clockwise from the right, a quarter turn straight down");
    float feather PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Slope at which the filling thins over a unit's face, lower slopes spreading it further and 0 confining it to the joint")
        USUAL(0.2F, 4.0F);
    material_joint_line line MEANING("Line a tool ran along the middle of it, scored in or left standing");
#ifdef __METAL_VERSION__
    auto bedded(const Surface_state& unit) const -> Surface_state;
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
    float cavity PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Greatest depth left where it fell out, reached only across a broad loss") USUAL(0.005F, 0.03F);
    float crumble PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between places it fell out") USUAL(0.02F, 0.1F);
    float parting PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance over which mortar holds to a unit, 0 letting it fall out anywhere") USUAL(0.001F, 0.01F);
    float smear PARAMETER(parameter_unit_one, 0.0F, 0.999F, "Share of the arris mortar was left on") USUAL(0.0F, 0.2F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Farthest mortar laps over a torn arris") USUAL(0.004F, 0.035F);
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Hurst exponent of the outline of a hole and of a smear, 1 for smooth bays and 0.4 for a border that breaks into islands") USUAL(0.4F, 1.0F);
    float tooling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How firmly a jointer compacts the wet paste and drags exposed sand");
    float stray PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Standard deviation of its depth along a joint and from one joint to the next") USUAL(0.0F, 0.003F);
    float run PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance along a joint from one shallow place to the next, and from one gap to the next where it shrank") USUAL(0.1F, 1.5F) PER_PIECE;
    float hairline PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of the gap it left where it shrank from a unit, 0 where it held") USUAL(0.0F, 0.0004F);
    float parted PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the length of its joints with such a gap");
    float settled PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far such gaps keep to the units over a joint, as it sank in it before it set, 0 for every side alike");
    float batch_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of its color from batch to batch") USUAL(0.0F, 0.15F);
    packed_float2 batch PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length and height of wall one batch of it went into, whole units at a time, 0 for one batch all over")
        USUAL(0.4F, 6.0F) PER_PIECE;
    material_guide adhesion PARAMETER(parameter_unit_one,
        0.0F,
        10.0F,
        "Strength of the mortar over that of the units, read once for a whole unit, in the joints it points. A crack goes round a unit the weaker its mortar is, and cuts straight through from 1, as "
        "where it follows nothing") USUAL(0.1F, 1.0F);
    uint32_t named WORD("Joint it points, as the beds or those of an arch, every joint where none is stated");
    uint32_t lot WORD("Lot on either side of the joint, as the bricks of one rebuilt bay. All where none is stated");
    uint32_t ribbon PARAMETER(parameter_unit_one, 0, 1, "1 where its mortar lies on the line alone, over a joint that is filled already, as the white ribbon of tuck pointing");
    uint32_t seed SEED("Draw of the hand that pointed it");
#ifdef __METAL_VERSION__
    auto bonded(const Surface_state& held, const Surface_state& wall) const -> Surface_state;

    MEANING("Bed its mortar was laid in, deeper in one place of a joint than in another") auto laid(const Surface_state& held) const -> Surface_state;

    MEANING("Depth of the gap between its mortar and a unit it shrank from") auto shrunk(const Surface_state& held) const -> Dual<2>;

    MEANING("Color of the batch that filled this joint over the mean of all") auto batched(const Surface_state& held) const -> float;
#endif
    STAGE
} material_pointing;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [JOINT_PROFILE]

MEANING("Distance from the middle of the line over half its width, far off where neither a neighbor nor the grid is near") inline auto material_joint_line::across(const Surface_state& unit) const
    -> Dual<2> {
    constexpr float far = 0x1p20F;
    const Dual<2> between = unit.gap.value > 0.0F ? 0.5F * (unit.gap - max(unit.edge, 0.0F) - unit.edge) : Dual<2>(far);
    const auto drawn = [&] {
        const Surface_location wall = site_in_view(unit) * wall_axes;
        const Dual<2> y = plane_axis(wall, float2(0.0F, 1.0F)) - origin.y;
        const float course = metal::floor(y.value / pitch.y);
        const Dual<2> x = plane_axis(wall, float2(1.0F, 0.0F)) - origin.x - stagger * (course - 2.0F * metal::floor(0.5F * course));
        const float repeat = pitch.x + second;
        const auto nearest_line = [](const Dual<2> at, const float step) { return abs(at - step * metal::rint(at.value / step)); };
        const Dual<2> along = second > 0.0F ? min(nearest_line(x, repeat), nearest_line(x - pitch.x, repeat)) : nearest_line(x, repeat);
        return min(along, nearest_line(y, pitch.y));
    };
    const Dual<2> grid = metal::all(float2(pitch) > 0.0F) ? drawn() : abs(unit.unit.set_out.field());
    return (!metal::isfinite(grid.value) ? between : unit.gap.value > 0.0F ? mix(between, grid, ruled) : grid) * safe_div(2.0F, width);
}

[[gnu::always_inline]] inline auto material_joint::bedded(const Surface_state& unit) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const Dual<2> facing = dot(border_normal(unit.site, unit.edge), bearing(shed));
        const Dual<2> across = unit.gap.value > 0.0F ? min(2.0F * max(unit.edge, 0.0F) / unit.gap, 1.0F) : Dual<2>();
        const float profile = metal::max(fullness, 0.1F);
        const Dual<2> hollowed = -hollow * crowned(profile, true)(1.0F - across);
        const Dual<2> grade = unit.edge.resolved_span();
        const float hidden = metal::max(unit.edge.slope_variance(), 0.0F);
        const Dual<2> seen = hidden > 0.0F ? grade / length(grade, Dual<2>(metal::sqrt(hidden))) : Dual<2>(1.0F);
        const Dual<2> retreat = safe_div(max(unit.bed - unit.coat - recess, 0.0F), feather);
        const Dual<2> margin = min(unit.edge + retreat, 0.0F);
        const Dual<2> section = hollowed - 0.5F * splay * facing * (1.0F - across) + margin * feather;
        const Dual<2> lined = line.width > 0.0F && line.rise != 0.0F ? crowned(metal::max(line.fullness, 0.1F))(line.across(unit)) * line.rise : Dual<2>();
        const Dual<2> level = lined + unit.bed - recess - 0.5F * metal::abs(splay) + mix(Dual<2>(-hollow * profile / (1.0F + profile)), section, seen);
        const auto parted = with<&Surface_unit::broken, &Surface_unit::break_depth>(unit.unit, Differential{}, Differential{});
        return unit.with<&Surface_state::stock,
            &Surface_state::height,
            &Surface_state::coat,
            &Surface_state::pore_light,
            &Surface_state::edge,
            &Surface_state::wear,
            &Surface_state::heat,
            &Surface_state::element,
            &Surface_state::part,
            &Surface_state::unit>(site_in_view(unit), level, level, Dual<2>(), -max(unit.edge, margin), 0.0F, 0.0F, 0U, 0U, parted);
    });
}

// --- [FILLING]

MEANING("A joint filled by another surface over the share of the area it takes, less where wear went through a filling that lies so far back") [[gnu::always_inline]] static inline auto pointed(
    const Surface_state& unit, const Surface_state& filling, const material_joint& profile, const Dual<2> area = 1.0F) -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const auto filled = [&]() __attribute__((always_inline)) {
            const Surface_state faces = faced(unit);
            const Dual<2> below = faces.coat - filling.coat;
            const Dual<2> over = profile.feather > 0.0F ? shape_coverage(below, metal::sqrt(12.0F * below.variance)) : Dual<2>();
            return covered(faces, filling, max(unit_coverage(-unit.edge), over)).with<&Surface_state::edge, &Surface_state::gap_depth>(unit.edge, 0.0F);
        };
        const Dual<2> worn = unit.surroundings.worn;
        const float thickness = metal::abs(unit.gap_depth) - metal::max(profile.recess, 0.0F);
        const Dual<2> share = thickness > 0.0F && worn.value > 0.0F ? area * (1.0F - smoothstep(0.9F * thickness, thickness, worn)) : area;
        const Surface_state whole = metal::isfinite(unit.bed.value) ? filled() : unit;
        const auto opened = [&]() __attribute__((always_inline)) {
            const Surface_state open = recessed(unit);
            return covered(open, whole, share).with<&Surface_state::edge, &Surface_state::gap_depth>(unit.edge, share.value > 0.5F ? 0.0F : open.gap_depth);
        };
        return share.value < 1.0F ? opened() : whole;
    });
}

[[gnu::always_inline]] inline auto material_joint_filler::operator()(const Surface_state held, const Surface_state second, const Dual<2> area) const -> Surface_state {
    const auto filled = [&]() __attribute__((always_inline)) {
        const Surface_state bed = section.bedded(held);
        const Surface_state filling =
            second.raised(bed.height)
                .with<&Surface_state::edge, &Surface_state::bed, &Surface_state::gap, &Surface_state::corner, &Surface_state::unit>(bed.edge, held.bed, held.gap, held.corner, bed.unit);
        return pointed(held, filling, section, area);
    };
    const bool stated = joint == 0U || joint == held.unit.joint;
    return stated && area.value > 0.0F && metal::isfinite(held.bed.value) && !runs_through(held) ? filled() : held;
}

[[gnu::always_inline]] inline auto material_pointing::bonded(const Surface_state& held, const Surface_state& wall) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const auto told = [&]() __attribute__((always_inline)) {
            const float own = over_unit(adhesion, held.unit.center, held.unit.half_extent, held.unit.along);
            const float other = held.unit.neighbor.element != 0U ? over_unit(adhesion, held.unit.neighbor_center, held.unit.neighbor_half_extent, held.unit.neighbor_along) : own;
            const bool4 filled = uint4(held.unit.joints) == named || bool4(named == 0U);
            const float4 strengths = metal::select(float4(held.unit.adhesion), float4(float2(own), float2(other)), filled);
            const Surface_unit bound = with<&Surface_unit::adhesion>(wall.unit, metal::packed_float4(strengths));
            return wall.with<&Surface_state::unit, &Surface_state::pieces>(bound, bound.parts() && !held.unit.parts() ? held.pieces.parted(held.unit.piece(held.edge)) : wall.pieces);
        };
        return adhesion.stated() && held.unit.own.element != 0U ? told() : wall;
    });
}

[[gnu::always_inline]] inline auto material_pointing::laid(const Surface_state& held) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const Surface_state bed = joint.bedded(held);
        return stray * run > 0.0F ? bed.raised(-stray * rough<2U>(held.site, float3(run / patch_distance), brownian, branch(seed, 4U))) : bed;
    });
}

inline auto material_pointing::shrunk(const Surface_state& held) const -> Dual<2> {
    constexpr float deep = 8.0F;
    const auto opened = [&] {
        const float rim = safe_div(metal::min(joint.recess, 0.0F), joint.feather);
        const Dual<2> gap = outline_coverage(held.edge - (rim + 0.5F * hairline), hairline);
        const Dual<2> beneath = saturate(border_normal(held.site, held.edge)[1]);
        const Dual<2> along = patches(rough<3U>(held.site, float3(run / patch_distance), brownian, branch(seed, 6U)), parted);
        return gap * along * mix(Dual<2>(1.0F), beneath, settled) * (deep * hairline);
    };
    return hairline * parted * run > 0.0F ? opened() : Dual<2>();
}

inline auto material_pointing::batched(const Surface_state& held) const -> float {
    const auto drawn = [&] {
        const float2 own = float3(held.unit.center).xy;
        const float2 other = float3(held.unit.neighbor_center).xy;
        const float2 way = other - own;
        const auto rise = [](const float3 half_extent, const float3 along) { return metal::dot(metal::abs(along.yx), half_extent.xy); };
        const float level = 0.5F * (rise(held.unit.half_extent, held.unit.along) + rise(held.unit.neighbor_half_extent, held.unit.neighbor_along));
        const bool later = held.unit.neighbor.element != 0U && (way.y > level || (metal::abs(way.y) <= level && way.x > 0.0F));
        const float draw = correlated_draw(0.5F, later ? other : own, float2(batch), 1.0F, held.period.length, branch(seed, 7U), 1.0F);
        return lognormal(batch_spread, normal_quantile(draw));
    };
    return batch_spread > 0.0F && metal::all(float2(batch) > 0.0F) ? drawn() : 1.0F;
}

[[gnu::always_inline]] inline auto material_pointing::operator()(const Surface_state held) const -> Surface_state {
    const auto laid_over = [&](const Dual<2> cover) __attribute__((always_inline)) {
        const Surface_state bed = laid(held).with<&Surface_state::constituent>(held.constituent + 1U);
        const auto& packing = mortar.aggregate.packing;
        const float grain = packing.volume > 0.0F ? packing.grading.coarsest() : 0.0F;
        const bool filled = ribbon != 0U || unit_coverage(-held.edge).value > 0.0F || (joint.feather > 0.0F && bed.coat.value + mortar.crest() + grain > held.coat.value);
        const Dual<2> margin = min(-bed.edge, 0.0F);
        const bool spreads = ribbon == 0U && smear > 0.0F && reach > 0.0F;
        const float bare = spreads ? normal_quantile(1.0F - metal::clamp(smear, FLT_EPSILON, 1.0F - FLT_EPSILON)) : 0.0F;
        const bool beside = spreads && safe_div(-margin.value, reach, INFINITY) < metal::min(1.0F, farthest_deviation - bare);
        const float tone = beside || filled ? batched(held) : 1.0F;
        const auto mixed = [&](const Surface_state& ground, const Matrix_face face) __attribute__((always_inline)) -> Surface_state {
            const float depth = safe_div(bed.coat.value - held.bed.value, metal::max(held.gap.value, grain));
            const Surface_state plain = mortar.formed(ground.with<&Surface_state::edge>(Dual<2>(-FLT_MAX)), with<&Matrix_face::profile>(face, depth));
            return tone != 1.0F ? plain.with<&Surface_state::surface>(recolored(plain.surface, plain.surface.base.rgb * tone)) : plain;
        };
        const auto strip = [&]() __attribute__((always_inline)) {
            return covered(held, mixed(bed, {.pressed = tooling, .openness = 1.0F, .standing = 0.0F}), cover).with<&Surface_state::edge, &Surface_state::gap_depth>(held.edge, held.gap_depth);
        };
        const auto smeared = [&]() __attribute__((always_inline)) {
            const Dual<2> thickness = positive_part(rough(held.site, 2.0F * reach, hurst, seed) - bare + margin / reach);
            const Dual<2> share = -expm1(thickness * -farthest_deviation) * smootherstep(saturate(1.0F + margin / reach));
            const Dual<2> film = saturate(thickness) * metal::max(mortar.matrix.skin.thickness, mortar.exposure.recess);
            const auto paste = mortar.matrix.body.surface();
            const auto fines = recolored(paste, paste.base.rgb * tone);
            return held.with<&Surface_state::surface>(phase_mixed(held.surface, fines, share.value)).raised(film * share);
        };
        const auto worked = [&](const Surface_state& face) __attribute__((always_inline)) {
            const auto fallen = [&] {
                const Dual<2> detached = parting > 0.0F ? smootherstep(saturate(held.edge * (1.0F / parting))) : Dual<2>(1.0F);
                const float span = crumble / patch_distance;
                const float radius = 0.5F * (grain > 0.0F ? metal::min(grain, cavity) : cavity);
                const float relief = safe_div(radius, change_across(radius, span, hurst));
                const Dual<2> loose = rough(held.site, span, hurst, branch(seed, 1U), metal::max(grain, finest_relief)) + normal_quantile(missing);
                return detached * min(positive_part(loose) * relief, cavity);
            };
            const Dual<2> hole = missing * crumble * cavity > 0.0F ? fallen() : Dual<2>();
            const Surface_state recessed = bed.raised(-(hole + shrunk(held)));
            const Dual<2> pressure = (1.0F - saturate(hole * safe_div(1.0F, cavity))) * tooling;
            const auto tooled = [&] {
                const float width = metal::max(grain, finest_relief);
                const float breadth = width / packing.volume;
                const auto plane = in_plane(held.site);
                const auto path = placed(Dual_vector<3, 2>{{{plane[0] / breadth, plane[1] / breadth, held.edge / width}}});
                return positive_part(gradient_noise(branch(seed, 3U))(path)) * pressure * (1.0F - pressure) * (mortar.exposure.recess * packing.volume);
            };
            const Dual<2> drag = pressure.value * mortar.exposure.recess * packing.volume * grain > 0.0F ? tooled() : Dual<2>();
            const Surface_state filling = mixed(recessed, {.pressed = pressure, .openness = 1.0F - pressure, .standing = 1.0F - pressure}).raised(-drag);
            const float room = metal::abs(held.gap_depth) - joint.recess;
            const Dual<2> left = room > 0.0F && cavity >= room && grain > 0.0F ? 1.0F - smoothstep(metal::max(room - grain, 0.0F), room, hole) : Dual<2>(1.0F);
            return pointed(face, filling, joint, left);
        };
        const Surface_state face = beside ? smeared() : held;
        return ribbon != 0U ? strip() : filled ? worked(face) : face.with<&Surface_state::gap_depth>(0.0F);
    };
    const bool touches = lot == 0U || lot == held.unit.own.lot || lot == held.unit.neighbor.lot;
    const bool jointed = touches && metal::isfinite(held.bed.value) && !runs_through(held);
    const bool points = jointed && (named == 0U || named == held.unit.joint) && (ribbon == 0U || joint.line.width > 0.0F);
    const auto strip = [&] { return shape_coverage((abs(joint.line.across(held)) - 1.0F) * (0.5F * joint.line.width)) * (1.0F - held.surroundings.pierced(joint.line.rise)); };
    const Dual<2> cover = points && ribbon != 0U ? strip() : Dual<2>(1.0F);
    const Surface_state wall = points && cover.value > 0.0F ? laid_over(cover) : held;
    return jointed && ribbon == 0U ? bonded(held, wall) : wall;
}

#endif
