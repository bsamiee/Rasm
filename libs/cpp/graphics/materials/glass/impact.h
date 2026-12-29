#pragma once

#include "data/parameters/parameter.h"
#include "graphics/materials/breakage/fractures.h"
#include "graphics/materials/fibers/strands.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/star_crack.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "data/parameters/vectors.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/sheets.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_impact_plies = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(age) material_glass_blow {
    field_star_crack cracks MEANING("Place of the blow and the cracks that run out from it, as a hammer and a stone break one pane in two ways");
    float hole PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius of what it knocked through every ply that broke") USUAL(0.0F, 0.02F);
    float crater PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius of the shell it flaked off the near face") USUAL(0.0F, 0.02F);
    float spall PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius of the shell it flaked off the far face") USUAL(0.0F, 0.03F);
    float depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of a flaked shell at the blow over the thickness of a ply");
    float cone PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius at its foot of the cone it cracked loose and left in place, seen as a disc in the glass") USUAL(0.0F, 0.0125F);
    float crushed PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance past the hole over which the glass is crushed white") USUAL(0.0F, 0.02F);
    float haired PARAMETER(
        parameter_unit_meter, 0.0F, 10.0F, "Distance from it over which short cracks between the radials thin out by 2.72, most of them crossing a circle of that radius, 0 for none")
        USUAL(0.0F, 0.1F);
    float dropped PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the shards beside it that came away, thinning over the reach of its cracks. A laminate keeps the plies behind them")
        USUAL(0.0F, 0.5F);
    float beneath PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance its cracks run on through pieces the glass is laid over, as the wafers of a solar module under hail, 0 where they stay whole")
        USUAL(0.0F, 0.1F);
} material_glass_blow;

ROWS(material_glass_blow);

typedef struct ROLE(wear, 0.3F) SUBJECT(age) material_impact {
    material_glass_blow_rows blows MEANING("Blows in the order they landed, the cracks of a later one ending on those of an earlier one");
    material_guide fallen PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pieces that fell out through every ply, read once for each piece, as a corner that left its putty");
    uint32_t pane MEANING("Element they landed on, 0 for a share of the panes, or for a surface that is one pane");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the panes struck where the surface is laid in panes, each broken in its own way");
    float scatter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Farthest the blows stray from pane to pane over half the size of a pane");
    float ply PARAMETER(
        parameter_unit_meter, 0.0F, 1.0F, "Thickness of one ply, as of a laminate with its share of the interlayer or of the near pane of a double glazed unit, 0 for all the glass there")
        USUAL(0.0F, 0.012F);
    uint32_t broken PARAMETER(parameter_unit_one, 0, material_impact_plies, "Plies that cracked from the near one inward, each with cracks of its own");
    float fragments PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Pieces in a square of 50 mm as EN 12150-1 counts them, 0 for glass that was not toughened") USUAL(30.0F, 160.0F);
    float splinters PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance from a blow up to which toughened glass breaks in long splinters") USUAL(0.01F, 0.2F);
    float opening PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width a crack stands open at the face, and the depth of the groove its lips leave there") USUAL(0.00005F, 0.0005F);
    float lean PARAMETER(parameter_unit_radian, 0.0F, 1.0F, "Standard deviation of a crack's lean from square to the face, which turns what its wall mirrors") USUAL(0.0F, 0.5F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean roughness the steps leave on a broken face, 0 for one that mirrors as a clean break does") USUAL(0.0F, 0.3F);
    float hackle PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of those steps") USUAL(0.0005F, 0.005F);
    float stretch PARAMETER(parameter_unit_one, 0.0F, 50.0F, "Further length of a step along the crack over its width") USUAL(2.0F, 12.0F);
    material_strands hairs MEANING("Short cracks that start away from a blow and end before its radials do, none at a density of 0");
    float crumb PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Breadth of the largest crumbs where the glass is crushed, 0 for powder alone") USUAL(0.0002F, 0.003F);
    material_fracture_motion motion MEANING("How the loose shards of the first ply came to rest");
    uint32_t seed SEED("Draw of the cracks");
    BREAK
#ifdef __METAL_VERSION__

private:
    auto cracked(const struct Glass_pane& glass, const material_glass_blow& blow, const struct Crack_place& star, const uint key, const uint sheet, const struct Broken_glass& before) const
        -> struct Broken_glass;
    auto battered(const struct Glass_pane& glass, const material_glass_blow& blow, const struct Crack_place& star, const uint key, const struct Broken_glass& before) const -> struct Broken_glass;
    auto settled(const struct Glass_pane& glass, const Surface_state& held, const struct Broken_glass& before) const -> struct Broken_glass;
    auto struck(const Surface_state& held, const struct Glass_pane& glass, const uint sheets) const -> struct Broken_glass;
    auto pane_of(const Surface_state& held) const -> struct Glass_pane;
#endif
} material_impact;

#ifdef __METAL_VERSION__

struct Glass_pane {
    Surface_location at;
    float2 half_extent;
    float2 strayed MEANING("Meters the blows landed from their place in this pane");
    float body MEANING("Meters thick before any blow");
    float ply;
    float index;
    float taken MEANING("Meters already gone from its near face");
    bool struck;
    bool laid MEANING("The glass lies over an opaque body, which stays where it is");
    bool over_piece MEANING("That body is set with pieces, one of which lies here");

    auto plied() const -> bool { return ply < body; }

    auto walled(const uint sheet, const Dual<2> away, const float lean, const float roughness) const -> Surface_wall {
        const float from = float(sheet) * ply;
        return Surface_wall{away, lean, roughness, metal::min(ply, body - from)}.raised(from - taken);
    }

    auto line(const float width, const Dual<2> away, const float gap) const -> Dual<2> {
        const float mean = metal::min(safe_div(width, gap), 1.0F);
        return width > 0.0F && metal::isfinite(away.value) ? mix(Dual<2>(mean), outline_coverage(away, width), gap > 0.0F ? frequency_clamp(at.footprint() / gap) : 0.0F) : Dual<2>();
    }
};

struct Broken_glass {
    Surface_pieces pieces MEANING("Walls the cracks left standing in the glass"){};
    Dual<2> open MEANING("Share of the face where a crack stands open") = 0.0F;
    Dual<2> beneath MEANING("Share of the body under it that its cracks run through") = 0.0F;
    Dual<2> crushed MEANING("Share of the face under powder") = 0.0F;
    Dual<2> crumbs = 0.0F;
    Dual<2> free MEANING("How far the shard is loose of the pane, from held fast to free") = 0.0F;
    Dual<2> gone MEANING("Meters flaked off the near face") = 0.0F;
    Dual<2> spalled MEANING("Meters missing above the far face") = 0.0F;
    Dual<2> rim MEANING("Meters to the nearest way right through, negative inside it") = INFINITY;
    Dual<2> wall MEANING("Meters to the crack beside the piece") = INFINITY;
    uint piece = 0U;
    float dropped MEANING("Share of pieces here that came away") = 0.0F;
    float2 middle = float2(0.0F);
    metal::float2x2 sides = metal::float2x2(0.0F);

    auto retained(const Glass_pane& glass) const -> bool { return piece > 0U && rim.value > 0.0F && metal::max(gone.value, glass.taken) < glass.ply; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto either(const Dual<2> a, const Dual<2> b) -> Dual<2> { return a + b - a * b; }

// --- [CRACKS]

[[gnu::always_inline]] inline auto material_impact::cracked(
    const Glass_pane& glass, const material_glass_blow& blow, const Crack_place& star, const uint key, const uint sheet, const Broken_glass& before) const -> Broken_glass {
    struct Fragment {
        uint name;
        Nearest_crack wall;
        float lean;
        float gap;
        float2 middle;
        metal::float2x2 sides;
        Dual<2> free;
        bool whole;
    };

    const Surface_location at = glass.at;
    const bool toughened = fragments > 0.0F;
    const float bound = splinters * (1.0F + 0.5F * blow.cracks.unevenness * (unit_draws(star.sector.key, 2U).x - 0.5F));
    const bool dice = toughened && star.level.value > bound;
    const auto sharded = [&]() __attribute__((always_inline)) -> Fragment {
        const Nearest_crack wall = star.nearest();
        const uint own = branch(wall.key, 3U);
        const float leaning = lean * wall.side * (normal_quantile(unit_draws(own, 0U).x) + blow.cracks.kinked(own, star.octave).value);
        const bool whole = sheet == 0U && star.parts();
        const Shard shard = whole ? blow.cracks.shard(key, star.address, glass.half_extent) : Shard{};
        return {star.shard, wall, leaning, star.spacing(), shard.middle, shard.sides, star.free, whole};
    };
    const auto diced = [&]() __attribute__((always_inline)) -> Fragment {
        constexpr float counted_square = 0.05F;
        const float size = counted_square * metal::rsqrt(fragments);
        const auto axis = [&](const float2 heading) { return plane_axis(at, heading) / size; };
        const auto place = placed(Dual_vector<2, 2>{{{axis(float2(1.0F, 0.0F)), axis(float2(0.0F, 1.0F))}}}, branch(key, 5U));
        const auto die = Cells<>{{}, blow.cracks.unevenness, 0.0F}(place);
        const uint name = die.identity();
        const uint beyond = die.nearest_wall().beyond.words.x;
        const uint shared = name ^ beyond;
        const float leaning = lean * normal_quantile(unit_draws(shared, key, 6U).x) * (name < beyond ? 1.0F : -1.0F);
        return {name, {die.border() * size, shared, 0.0F}, leaning, 0.5F * size, at.point.xy + size * die.first.from, metal::float2x2(size), frequency_clamp(at.footprint() / size), sheet == 0U};
    };
    const auto broke = [&]() __attribute__((always_inline)) {
        const Fragment found = dice ? diced() : sharded();
        const Dual<2> around = toughened && blow.cracks.radials > 0U ? abs(star.level - bound) : Dual<2>(INFINITY);
        const Nearest_crack wall = around.value < found.wall.distance.value ? Nearest_crack{around, star.sector.key, 0.0F} : found.wall;
        const auto walled = [&]() __attribute__((always_inline)) {
            const float2 across = planar_normal(at, wall.distance);
            const Dual<2> along = plane_axis(at, float2(-across.y, across.x)) * (1.0F / (1.0F + stretch));
            const Dual<2> steps = uneven(Surface_location::of(Dual_vector<3, 2>{{{along, Dual<2>(), Dual<2>()}}}), hackle, 1.0F, branch(wall.key, 13U));
            return before.pieces.cracked(glass.walled(sheet, wall.distance, found.lean, metal::saturate(roughness * steps.value)));
        };
        const Broken_glass held = with<&Broken_glass::pieces, &Broken_glass::open>(
            before, metal::isfinite(wall.distance.value) ? walled() : before.pieces, sheet == 0U ? either(before.open, glass.line(opening, wall.distance, found.gap)) : before.open);
        const auto parted = [&]() __attribute__((always_inline)) {
            const float fading = metal::exp(-metal::distance(found.middle, float2(blow.cracks.center)) / blow.cracks.reach);
            return with<&Broken_glass::piece, &Broken_glass::wall, &Broken_glass::free, &Broken_glass::dropped, &Broken_glass::middle, &Broken_glass::sides>(
                held, branch(before.piece, found.name), wall.distance, found.free * (dice ? 1.0F : fading), blow.dropped * fading, found.middle, found.sides);
        };
        return found.whole ? parted() : held;
    };
    return dice || blow.cracks.radials > 0U ? broke() : before;
}

// --- [WHERE_IT_LANDED]

[[gnu::always_inline]] inline auto material_impact::battered(const Glass_pane& glass, const material_glass_blow& blow, const Crack_place& star, const uint key, const Broken_glass& before) const
    -> Broken_glass {
    const Surface_location at = glass.at;
    const float ragged = 1.0F + 0.5F * blow.cracks.unevenness * (2.0F * unit_draws(star.sector.key, 7U).x - 1.0F);
    const Dual<2> rim = star.level - blow.hole * ragged;
    const auto shelled = [&](const float extent) {
        const float width = (extent - blow.hole) * ragged;
        const Dual<2> climb = width > 0.0F ? saturate(1.0F - max(rim, 0.0F) / width) : Dual<2>();
        const Dual<2> ribbed = hackle > at.footprint() ? 1.0F + cospi(star.radius * (2.0F / hackle)) * 0.05F : Dual<2>(1.0F);
        return squared(climb) * ribbed * (blow.depth * glass.ply);
    };
    const float mouth = metal::max(blow.hole, blow.crater);
    const auto coned = [&]() __attribute__((always_inline)) {
        const Dual<2> away = star.radius - mouth;
        return before.pieces.cracked(glass.walled(0U, abs(away), metal::copysign(metal::precise::atan2(blow.cone - mouth, glass.ply), -away.value), 0.0F));
    };
    const float powder = blow.crushed > 0.0F ? metal::exp(-metal::max(rim.value, 0.0F) / blow.crushed) : 0.0F;
    const bool dusted = powder > 0x1p-7F;
    const auto heaped = [&] {
        const auto domed = [&](const Dual<2> over, const Boolean_element<2>& grain) {
            const Dual<2> inside = 1.0F - length_squared(grain.local);
            return inside.value > 0.0F && grain.draw.x < powder ? max(over, sqrt(inside) * grain.radius) : over;
        };
        const auto joined = [](const Dual<2> over, const Dual<2> next, const Boolean_level sieve) { return max(over, next * sieve.seen); };
        return boolean_fold<2>(Boolean_model{.share = 1.0F, .size = crumb, .least = 0.25F, .levels = 2U}, at, branch(key, 8U), Dual<2>(), domed, joined);
    };
    const float thinned = blow.haired > 0.0F ? metal::exp(-star.radius.value / blow.haired) : 0.0F;
    const auto splayed = [&] { return with<&material_strands::seed>(hairs, branch(hairs.seed, key)).sampled(round_guide(at, float2(blow.cracks.center))).area() * thinned; };
    const bool through = glass.over_piece && blow.cracks.radials > 0U && star.radius.value < blow.beneath;
    const float cracked_plies = float(metal::max(broken, 1U));
    const bool passes = cracked_plies * glass.ply >= glass.body;
    const Dual<2> knocked = blow.hole > 0.0F && !passes ? shape_coverage(rim) * (cracked_plies * glass.ply) : Dual<2>();
    return with<&Broken_glass::pieces, &Broken_glass::open, &Broken_glass::beneath, &Broken_glass::crushed, &Broken_glass::crumbs, &Broken_glass::gone, &Broken_glass::spalled, &Broken_glass::rim>(
        before,
        blow.cone > mouth && glass.ply > 0.0F ? coned() : before.pieces,
        hairs.active() && thinned > 0x1p-7F ? either(before.open, splayed()) : before.open,
        through ? either(before.beneath, glass.line(opening, star.nearest().distance, star.spacing())) : before.beneath,
        dusted ? either(before.crushed, metal::saturate(powder * uneven(at, crumb, 1.0F, branch(key, 9U)).value)) : before.crushed,
        dusted && crumb > 0.0F ? max(before.crumbs, heaped()) : before.crumbs,
        max(before.gone, max(shelled(blow.crater), knocked)),
        max(before.spalled, shelled(blow.spall)),
        blow.hole > 0.0F && passes ? min(before.rim, rim) : before.rim);
}

// --- [PIECES_THAT_FELL]

[[gnu::always_inline]] inline auto material_impact::settled(const Glass_pane& glass, const Surface_state& held, const Broken_glass& before) const -> Broken_glass {
    const auto judged = [&]() __attribute__((always_inline)) {
        const auto& site = held.site;
        const float2 draw = unit_draws(before.piece, seed, 12U).xy;
        const auto steps = reciprocal_steps(glass.at);
        const auto on_site = [&](const float2 travel) { return metal::float2x3(site.dx, site.dy) * (float3(travel, 0.0F) * steps); };
        const float3 middle = site.point + on_site(before.middle - glass.at.point.xy);
        const bool fell = draw.x < fallen.mean(middle, metal::float2x3(on_site(before.sides[0]), on_site(before.sides[1])));
        const bool dropped = draw.y < before.dropped;
        return fell || (dropped && !glass.plied()) ? with<&Broken_glass::rim>(before, min(before.rim, 0.5F * glass.at.footprint() - before.wall))
               : dropped                           ? Broken_glass{.pieces = held.pieces, .gone = max(before.gone, glass.ply), .spalled = before.spalled, .rim = before.rim}
                                                   : before;
    };
    return before.piece > 0U ? judged() : before;
}

// --- [PANE]

[[gnu::always_inline]] inline auto material_impact::pane_of(const Surface_state& held) const -> Glass_pane {
    return by_reference([&]() __attribute__((always_inline)) -> Glass_pane {
        const Clear_matter glass = Clear_matter::of(held.surface);
        const uint element = held.unit.own.element;
        const float body = glass.thickness;
        const float2 half_extent = element > 0U ? float3(held.unit.half_extent).xy : float2(INFINITY);
        const float4 draw = unit_draws(element, seed, 11U);
        return {
            .at = element > 0U ? held.unit.within * wall_axes : held.site,
            .half_extent = half_extent,
            .strayed = element > 0U ? scatter * half_extent * (2.0F * draw.yz - 1.0F) : float2(0.0F),
            .body = body,
            .ply = ply > 0.0F ? metal::min(ply, body) : body,
            .index = glass.medium.ior,
            .taken = 0.0F,
            .struck = blows.count > 0U && body > 0.0F && (element == 0U || (pane == 0U ? draw.x < share : pane == element)),
            .laid = glass.laid,
            .over_piece = glass.laid && held.element != element
        };
    });
}

[[gnu::always_inline]] inline auto material_impact::struck(const Surface_state& held, const Glass_pane& glass, const uint sheets) const -> Broken_glass {
    return by_reference([&]() __attribute__((always_inline)) -> Broken_glass {
        const Steps<field_rows_limit> landed(glass.struck ? blows.count : 0U);
        const auto placed = [&](const uint index) {
            const material_glass_blow blow = blows.first[index];
            return with<&material_glass_blow::cracks>(blow, with<&field_star_crack::center>(blow.cracks, packed_float2(float2(blow.cracks.center) + glass.strayed)));
        };
        const auto split = [&](const uint sheet, const Broken_glass& start) __attribute__((always_inline)) {
            const uint field = branch(branch(branch(seed, held.unit.own.element), sheet), 10U);
            return fold(landed, start, [&](const uint index, const Broken_glass& before) __attribute__((always_inline)) {
                const material_glass_blow blow = placed(index);
                const auto shielded = [&] {
                    return fold(
                        Steps<field_rows_limit>(index),
                        false,
                        [&](const uint older, const bool) {
                            const auto earlier = placed(older).cracks;
                            return earlier.active() && (fragments > 0.0F || earlier.separates(branch(field, older), float2(blow.cracks.center), glass.at.point.xy));
                        },
                        [](const bool met) { return !met; });
                };
                const auto hit = [&]() __attribute__((always_inline)) {
                    const uint key = branch(field, index);
                    const Crack_place star = blow.cracks.at(key, glass.at);
                    const bool cracks = sheet < broken && (blow.cracks.radials > 0U || fragments > 0.0F) && !shielded();
                    const Broken_glass parted = cracks ? cracked(glass, blow, star, key, sheet, before) : before;
                    return sheet == 0U ? battered(glass, blow, star, key, parted) : parted;
                };
                return blow.cracks.active() ? hit() : before;
            });
        };
        const float plies = metal::ceil(safe_div(glass.body, glass.ply));
        return fold(Steps<material_impact_plies>(metal::min(plies, float(metal::max(sheets, 1U)))),
            Broken_glass{.pieces = held.pieces},
            [&](const uint sheet, const Broken_glass& before) __attribute__((always_inline)) {
                const Broken_glass parted = split(sheet, before);
                return sheet == 0U ? settled(glass, held, parted) : parted;
            });
    });
}

[[gnu::always_inline]] inline auto material_impact::lost(const Surface_state held) const -> Surface_loss {
    const Glass_pane glass = pane_of(held);
    const Broken_glass all = struck(held, glass, 1U);
    const auto moved = [&]() __attribute__((always_inline)) {
        const auto steps = reciprocal_steps(glass.at);
        const auto site = [&](const float2 travel) { return metal::float2x3(held.site.dx, held.site.dy) * (float3(travel, 0.0F) * steps); };
        const float3 center = held.site.point + site(all.middle - glass.at.point.xy);
        const auto slid = [&] {
            const float2 across = planar_normal(glass.at, all.wall);
            const float3 along = site(float2(across.y, -across.x));
            return held.site.moved(along, -0.5F * (motion.offset + opening * motion.slip) * all.free);
        };
        const Surface_location place = motion.slip > 0.0F || motion.offset != 0.0F ? slid() : held.site;
        const auto spin = motion.spin(all.piece, seed, all.free.value);
        return (spin * place.shifted(-center)).shifted(center);
    };
    const bool loose = !glass.laid && all.retained(glass) && all.free.value > 0.0F && (motion.rotation + motion.slip > 0.0F || motion.offset != 0.0F);
    return {all.gone + all.open * opening, 1.0F, loose ? moved() : held.site};
}

[[gnu::always_inline]] inline auto material_impact::operator()(const Surface_state held, const Surface_state found, const Local_loss taken) const -> Surface_state {
    const Glass_pane struck_pane = with<&Glass_pane::taken>(pane_of(found), taken.depth.value);
    const auto broke = [&]() __attribute__((always_inline)) {
        const Broken_glass all = struck(found, struck_pane, broken);
        const auto& body = held.surface;
        const bool laid = struck_pane.laid;
        const bool flaked = all.gone.value > 0.0F;
        const float left = metal::max(struck_pane.body - taken.depth.value - all.spalled.value, 0.0F);
        const auto resting = [&]() __attribute__((always_inline)) {
            const auto& at = struck_pane.at;
            const Dual<2> rise = motion.rested(at, float3(all.middle, at.point.z), metal::float3x3(1.0F), all.piece, seed);
            const Dual<2> lip = motion.curl_reach > 0.0F ? Fractured{.edge = all.wall}.influence(motion.curl_reach) * motion.curl : Dual<2>();
            return (rise + lip) * all.free * (1.0F - all.crushed);
        };
        const bool retained = all.retained(struck_pane);
        const Dual<2> moved = retained && all.free.value > 0.0F ? resting() : Dual<2>();
        const auto parted = [&]() __attribute__((always_inline)) {
            const Surface_piece shard = Fracture_frame::Piece::shard(struck_pane.at, all.piece, all.middle, all.sides, all.pieces.crack);
            return all.pieces.parted(with<&Surface_piece::depth>(shard, struck_pane.plied() ? struck_pane.ply - struck_pane.taken : 0.0F));
        };
        const Surface_state glass = held.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::age, &Surface_state::pieces>(
            laid ? with<&shading_surface_properties::coat_thickness, &shading_surface_properties::coat_roughness>(body, left, flaked ? roughness : body.coat_roughness)
                 : with<&shading_surface_properties::thickness, &shading_surface_properties::roughness>(body, left, flaked ? roughness : body.roughness),
            laid ? held.height : held.height + moved,
            held.coat + moved,
            flaked ? 0.0F : held.age,
            retained ? parted() : all.pieces);
        const float hollow = all.spalled.value > 0.0F ? Gas_wall{struck_pane.index}.mirrored(metal::rsqrt(1.0F + metal::length_squared(metric_relief(struck_pane.at, all.spalled).slope))) : 0.0F;
        const Surface_state seen = Embedded_body{}.clouded(float3(1.0F), hollow, left).behind(float3(0.0F), all.beneath.value, left).seen_in(glass, held.constituent);
        const Dual<2> white = laid ? either(all.crushed, all.open * Gas_wall{struck_pane.index}.turned()) : all.crushed;
        const auto powder = with<&shading_surface_properties::roughness, &shading_surface_properties::coat>(beneath(seen.surface, float3(1.0F)), 1.0F, float4(1.0F, 1.0F, 1.0F, 0.0F));
        const Surface_state crushed =
            seen.replaced(graphics::shading::lying_on(seen.surface, powder, graphics::shading::grain_light(float3(1.0F), graphics::shading::grains_behind(all.crushed.value))), white, held.constituent)
                .with<&Surface_state::height>(select(seen.height, seen.coat, white.value > 0.5F))
                .raised(all.crumbs);
        const float standing = metal::isfinite(all.rim.value) ? 1.0F - shape_coverage(all.rim).value : 1.0F;
        const auto& remains = crushed.surface;
        const float2 kept = laid ? float2(1.0F, standing) : float2(standing, 1.0F);
        return crushed.with<&Surface_state::surface, &Surface_state::coat, &Surface_state::edge>(
            with<&shading_surface_properties::opacity, &shading_surface_properties::coat>(remains, remains.opacity * kept.x, float4(remains.coat.rgb, remains.coat.a * kept.y)),
            laid ? mix(held.height, crushed.coat, standing) : crushed.coat,
            laid ? held.edge : max(held.edge, -all.rim));
    };
    return struck_pane.struck ? broke() : held;
}

#endif
