#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/impact.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_impact_plies = 3 };

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/coverage.h"
constexpr constant float counted_square = 0.05F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_glass_blow {
    material_blow star MEANING("Place of the blow and the cracks that run out from it");
    material_star cracks MEANING("How those cracks run, as a hammer and a stone break one pane in two ways");
    float hole PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius of what it knocked right through") USUAL(0.0F, 0.02F);
    float crater PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius of the shell it flaked off the near face") USUAL(0.0F, 0.02F);
    float spall PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius of the shell it flaked off the far face") USUAL(0.0F, 0.03F);
    float depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of a flaked shell at the blow over the thickness of a ply");
    float cone PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius of the cone it cracked loose and left in place, seen as a disc in the glass") USUAL(0.0F, 0.0125F);
    float crushed PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance past the hole over which the glass is crushed white") USUAL(0.0F, 0.02F);
    float haired PARAMETER(
        parameter_unit_meter, 0.0F, 10.0F, "Distance from it over which short cracks between the radials thin out by 2.72, most of them crossing a circle of that radius, 0 for none")
        USUAL(0.0F, 0.1F);
    float dropped PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the shards beside it that came away, thinning over the reach of its cracks. A laminate keeps the plies behind them")
        USUAL(0.0F, 0.5F);
} material_glass_blow;

ROWS(material_glass_blow);

typedef struct ROLE(wear, 0.3F) material_impact {
    material_glass_blow_rows blows MEANING("Blows in the order they landed, the cracks of a later one ending on those of an earlier one");
    material_guide fallen PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pieces that fell out through every ply, read once for each piece, as a corner that left its putty");
    uint32_t pane MEANING("Element they landed on, 0 for a share of the panes, or for a surface that is one pane");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the panes struck where the surface is laid in panes, each broken in its own way");
    float scatter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Farthest the blows stray from pane to pane over half the size of a pane");
    uint32_t plies PARAMETER(parameter_unit_one, 1, material_impact_plies, "Plies the pane is laminated from, 1 for a single sheet");
    uint32_t broken PARAMETER(parameter_unit_one, 0, material_impact_plies, "Plies that cracked from the near one inward, each with cracks of its own");
    float fragments PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Pieces in a square of 50 mm as EN 12150-1 counts them, 0 for glass that was not toughened") USUAL(30.0F, 160.0F);
    float splinters PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance from the first blow up to which toughened glass breaks in long splinters") USUAL(0.01F, 0.2F);
    float opening PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width a crack shows on the face") USUAL(0.00005F, 0.0005F);
    float glint PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light a crack turns back");
    float lean PARAMETER(parameter_unit_radian, 0.0F, 1.0F, "Standard deviation of a crack's lean through the glass, which shows its face as a ribbon beside the line") USUAL(0.0F, 0.5F);
    float hackle PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the steps on a broken face") USUAL(0.0005F, 0.005F);
    float stretch PARAMETER(parameter_unit_one, 0.0F, 50.0F, "Further length of a step along the crack over its width") USUAL(2.0F, 12.0F);
    material_strands hairs MEANING("Short cracks that start away from a blow and end before its radials do, none at a density of 0");
    float crumb PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Breadth of the largest crumbs where the glass is crushed, 0 for powder alone") USUAL(0.0002F, 0.003F);
    float tilt PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Standard deviation of the slope of a shard beside the blow") USUAL(0.0F, 0.03F);
    uint32_t seed MEANING("Draw of the cracks");
    STAGE
#ifdef __METAL_VERSION__
    auto stepped(const struct Glass_pane pane, const float along, const float below, const uint name) const -> float;
    auto broken_face(const struct Glass_pane pane, const struct Embedded_body over, const float inside, const float angle, const float along, const float top, const uint name) const
        -> struct Embedded_body;
    auto cracked(const struct Glass_pane pane, const material_glass_blow blow, const struct Crack_star star, const uint key, const uint sheet, const struct Broken_glass before) const
        -> struct Broken_glass;
    auto battered(const struct Glass_pane pane, const material_glass_blow blow, const struct Crack_star star, const uint key, const struct Broken_glass before) const -> struct Broken_glass;
    auto settled(const struct Glass_pane pane, const Surface_location site, const struct Broken_glass before) const -> struct Broken_glass;
    auto struck(const Surface_state held, const struct Glass_pane pane) const -> Surface_state;
#endif
} material_impact;

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/embedded.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"

struct Glass_pane {
    Surface_location at;
    float2 half_extent;
    float2 strayed MEANING("Meters the blows landed from their place in this pane");
    float body;
    float ply;
    float pixel;
    float index;
    bool laid MEANING("The glass lies over an opaque body, which stays where it is");

    auto line(const float width, const Dual<2> away, const float gap) const -> Dual<2> {
        const float mean = metal::min(safe_div(width, gap), 1.0F);
        return width > 0.0F && metal::isfinite(away.value) ? mix(Dual<2>(mean), outline_coverage(away, width), gap > 0.0F ? frequency_clamp(pixel / gap) : 0.0F) : Dual<2>();
    }
};

struct Broken_glass {
    Embedded_body within;
    Dual<2> lines;
    Dual<2> rise;
    Dual<2> gone MEANING("Meters missing below the near face");
    Dual<2> crumbs;
    Dual<2> rim MEANING("Meters to the nearest way right through, negative inside it") = INFINITY;
    Dual<2> wall MEANING("Meters to the crack beside the piece") = INFINITY;
    float spalled MEANING("Meters missing above the far face") = 0.0F;
    float dropped MEANING("Share of pieces here that came away") = 0.0F;
    uint piece = 0U;
    float2 middle = float2(0.0F);
    metal::float2x2 sides = metal::float2x2(0.0F);
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto either(const Dual<2> a, const Dual<2> b) -> Dual<2> { return a + b - a * b; }

// --- [CRACKS]

[[gnu::always_inline]] inline auto material_impact::stepped(const Glass_pane pane, const float along, const float below, const uint name) const -> float {
    return uneven(float3(along / (1.0F + stretch), below, float(name & 0xFFFU) * hackle), hackle, brownian, 1.0F, pane.pixel, branch(seed, 1U));
}

[[gnu::always_inline]] inline auto material_impact::broken_face(
    const Glass_pane pane, const Embedded_body over, const float inside, const float angle, const float along, const float top, const uint name) const -> Embedded_body {
    constexpr float flattest = 1.2F;
    const float rate = metal::tan(metal::min(metal::abs(angle), flattest));
    const auto seen = [&] {
        const float below = inside / rate;
        const float ended = metal::saturate(safe_div(rate * pane.ply - inside, pane.pixel, 1.0F) + 0.5F);
        return over.behind(float3(1.0F), metal::saturate(glint * stepped(pane, along, below, name)) * ended, top + below);
    };
    return pane.ply > 0.0F && rate > 0.0F && inside >= 0.0F && inside < rate * pane.ply + 0.5F * pane.pixel ? seen() : over;
}

[[gnu::always_inline]] inline auto material_impact::cracked(
    const Glass_pane pane, const material_glass_blow blow, const Crack_star star, const uint key, const uint sheet, const Broken_glass before) const -> Broken_glass {
    const Surface_location at = pane.at;
    const float top = float(sheet) * pane.ply;
    const bool toughened = fragments > 0.0F;
    const float bound = splinters * (1.0F + 0.5F * blow.cracks.unevenness * (unit_draws(star.sector.key, 2U).x - 0.5F));
    const Dual<2> bounded = toughened && blow.star.radials > 0U ? pane.line(opening, star.level - bound, splinters) : Dual<2>();
    const auto lined = [&](const Dual<2> lines, const auto faces) {
        const Dual<2> bright = either(lines, bounded) * glint;
        return sheet > 0U ? with<&Broken_glass::within>(before, faces(before.within.behind(float3(1.0F), bright.value, top)))
                          : with<&Broken_glass::within, &Broken_glass::lines>(before, faces(before.within), either(before.lines, bright));
    };
    const auto parted = [&](const Broken_glass held, const uint name, const Dual<2> wall, const Dual<2> rise, const float dropped, const float2 middle, const metal::float2x2 sides) {
        return with<&Broken_glass::piece, &Broken_glass::wall, &Broken_glass::rise, &Broken_glass::dropped, &Broken_glass::middle, &Broken_glass::sides>(
            held, branch(before.piece, name), wall, before.rise + rise, dropped, middle, sides);
    };
    const auto splintered = [&] {
        const float around = star.radius.value;
        const auto run_out = [&](const Radial_crack crack, const Dual<2> beside) {
            const Dual<2> line = pane.line(opening, beside, 2.0F * star.breadth.x) * metal::sqrt(crack.left(star.radius).value);
            return line.value > 0.0F ? min(line * stepped(pane, around, 0.0F, crack.key), 1.0F) : Dual<2>();
        };
        const auto leaning = [&](const Radial_crack crack) {
            const uint own = branch(crack.key, 3U);
            return crack.open(around) ? lean * (normal_quantile(unit_draws(own, 0U).x) + blow.cracks.kinked(own, star.octave).value) : 0.0F;
        };
        const float low = leaning(star.sector.low);
        const float high = leaning(star.sector.high);
        const Dual<2> radial = either(run_out(star.sector.low, star.low), run_out(star.sector.high, star.high));
        const Dual<2> concentric = either(pane.line(opening, star.inner, 2.0F * star.breadth.y), pane.line(opening, star.outer, 2.0F * star.breadth.y));
        const Broken_glass held = lined(either(radial, concentric), [&](const Embedded_body over) {
            const Embedded_body first = low > 0.0F ? broken_face(pane, over, star.low.value, low, around, top, star.sector.low.key) : over;
            return high < 0.0F ? broken_face(pane, first, star.high.value, high, around, top, star.sector.high.key) : first;
        });
        const auto loosened = [&] {
            const Shard own = blow.cracks.shard(blow.star, key, star.address, pane.half_extent);
            const float fading = metal::exp(-metal::distance(own.middle, float2(blow.star.center)) / blow.cracks.reach);
            const float2 slope = tilt * fading * normal_quantile(unit_draws(star.shard, 4U).xy);
            return parted(held, star.shard, star.wall(), (plane_axis(at, slope) - metal::dot(own.middle, slope)) * star.free, blow.dropped * fading, own.middle, own.sides);
        };
        return sheet == 0U && star.parts() ? loosened() : held;
    };
    const auto diced = [&] {
        const float size = counted_square * metal::rsqrt(fragments);
        const auto axis = [&](const float2 heading) { return plane_axis(at, heading) / size; };
        const Place<2, 2, true> place{{{{axis(float2(1.0F, 0.0F)), axis(float2(0.0F, 1.0F))}}}, metal::float2x2(1.0F), int2(0), branch(key, 5U), 0U};
        const auto die = Cells<>{{}, blow.cracks.unevenness, 0.0F}(place);
        const uint name = die.identity();
        const Dual<2> wall = die.border() * size;
        const float4 draw = unit_draws(name, key, 6U);
        const float2 slope = tilt * normal_quantile(draw.xy);
        const Broken_glass held = lined(pane.line(opening, wall, 0.5F * size),
            [&](const Embedded_body over) { return broken_face(pane, over, wall.value, lean * normal_quantile(draw.z), wedge(planar_normal(at, wall), at.point.xy), top, name); });
        const Dual<2> rise(-size * metal::dot(die.first.from, slope), at.differential(float3(slope, 0.0F)));
        const float2 middle = at.point.xy + size * die.first.from;
        const float fading = metal::exp(-metal::distance(middle, float2(blow.star.center)) / blow.cracks.reach);
        return sheet == 0U ? parted(held, name, wall, rise * frequency_clamp(pane.pixel / size), blow.dropped * fading, middle, metal::float2x2(size)) : held;
    };
    return toughened && star.level.value > bound ? diced() : blow.star.radials > 0U ? splintered() : before;
}

// --- [WHERE_IT_LANDED]

[[gnu::always_inline]] inline auto material_impact::battered(const Glass_pane pane, const material_glass_blow blow, const Crack_star star, const uint key, const Broken_glass before) const
    -> Broken_glass {
    const Surface_location at = pane.at;
    const float ragged = 1.0F + 0.5F * blow.cracks.unevenness * (2.0F * unit_draws(star.sector.key, 7U).x - 1.0F);
    const Dual<2> rim = star.level - blow.hole * ragged;
    const auto shelled = [&](const float extent) {
        const float width = extent * ragged - blow.hole;
        const Dual<2> climb = width > 0.0F ? saturate(1.0F - max(rim, 0.0F) / width) : Dual<2>();
        const Dual<2> ribbed = hackle > pane.pixel ? 1.0F + cospi(star.radius * (2.0F / hackle)) * 0.05F : Dual<2>(1.0F);
        return squared(climb) * ribbed * (blow.depth * pane.ply);
    };
    const Dual<2> spalled = shelled(blow.spall);
    const auto coned = [&] {
        const Dual<2> border = star.radius - blow.cone;
        const float disc = shape_coverage(border).value * air_gap_reflectance(pane.ply / blow.cone, pane.index);
        return before.within.behind(float3(1.0F), metal::max(disc, glint * pane.line(opening, border, blow.cone).value), pane.ply * metal::min(star.radius.value / blow.cone, 1.0F));
    };
    const Embedded_body loose = blow.cone > 0.0F && pane.ply > 0.0F ? coned() : before.within;
    const auto hollowed = [&] {
        const float steepness = metal::length(metric_relief(at, spalled).slope);
        return loose.behind(float3(1.0F), glint * air_gap_reflectance(steepness, pane.index), metal::max(pane.body - spalled.value, 0.0F));
    };
    const float powder = blow.crushed > 0.0F ? metal::exp(-metal::max(rim.value, 0.0F) / blow.crushed) : 0.0F;
    const bool dusted = powder > 0x1p-7F;
    const auto heaped = [&] {
        const auto domed = [&](const Dual<2> over, const Boolean_element<2> grain) {
            const Dual<2> inside = 1.0F - length_squared(grain.local);
            return inside.value > 0.0F && grain.draw.x < powder ? max(over, sqrt(inside) * grain.radius) : over;
        };
        const auto joined = [](const Dual<2> over, const Dual<2> next, const Boolean_level sieve) { return max(over, next * sieve.seen); };
        return boolean_fold<2>(Boolean_model{.share = 1.0F, .size = crumb, .least = 0.25F, .levels = 2U}, at, branch(key, 8U), Dual<2>(), domed, joined);
    };
    const float thinned = blow.haired > 0.0F ? metal::exp(-star.radius.value / blow.haired) : 0.0F;
    const auto splayed = [&] {
        const auto own = with<&material_strands::seed>(hairs, branch(hairs.seed, key));
        return glint * thinned * own.contact(round_guide(at, float2(blow.star.center))).coverage();
    };
    const Dual<2> marked = either(before.lines, hairs.active() && thinned > 0x1p-7F ? splayed() : 0.0F);
    return with<&Broken_glass::within, &Broken_glass::lines, &Broken_glass::gone, &Broken_glass::crumbs, &Broken_glass::rim, &Broken_glass::spalled>(before,
        spalled.value > 0.0F ? hollowed() : loose,
        either(marked, dusted ? metal::saturate(powder * uneven(at.point, crumb, brownian, 1.0F, pane.pixel, branch(key, 9U))) : 0.0F),
        max(before.gone, shelled(blow.crater)),
        dusted && crumb > 0.0F ? max(before.crumbs, heaped()) : before.crumbs,
        blow.hole > 0.0F ? min(before.rim, rim) : before.rim,
        metal::max(before.spalled, spalled.value));
}

// --- [PIECES_THAT_FELL]

[[gnu::always_inline]] inline auto material_impact::settled(const Glass_pane pane, const Surface_location site, const Broken_glass before) const -> Broken_glass {
    const auto judged = [&] {
        const float2 draw = unit_draws(before.piece, seed, 12U).xy;
        const float area = wedge(pane.at.dx.xy, pane.at.dy.xy);
        const auto on_site = [&](const float2 travel) { return site.dx.xy * safe_div(wedge(travel, pane.at.dy.xy), area) + site.dy.xy * safe_div(wedge(pane.at.dx.xy, travel), area); };
        const float2 middle = site.point.xy + on_site(before.middle - pane.at.point.xy);
        const bool fell = draw.x < fallen.mean(middle, metal::float2x2(on_site(before.sides[0]), on_site(before.sides[1])));
        const bool dropped = draw.y < before.dropped;
        return fell || (dropped && plies <= 1U) ? with<&Broken_glass::rim>(before, min(before.rim, 0.5F * pane.pixel - before.wall))
               : dropped                        ? Broken_glass{.gone = pane.ply, .rim = before.rim, .spalled = before.spalled, .piece = before.piece}
                                                : before;
    };
    return before.piece > 0U ? judged() : before;
}

// --- [PANE]

[[gnu::always_inline]] inline auto material_impact::struck(const Surface_state held, const Glass_pane pane) const -> Surface_state {
    const Steps<field_rows_limit> landed(blows.count);
    const auto placed = [&](const uint index) {
        const material_glass_blow blow = blows.first[index];
        return with<&material_glass_blow::star>(blow, with<&material_blow::center>(blow.star, packed_float2(float2(blow.star.center) + pane.strayed)));
    };
    const auto split = [&](const uint sheet, const Broken_glass start) {
        const uint field = branch(branch(seed, sheet), 10U);
        return fold(landed, start, [&](const uint index, const Broken_glass before) {
            const material_glass_blow blow = placed(index);
            const auto shielded = [&] {
                return fold(
                    Steps<field_rows_limit>(index),
                    fragments > 0.0F && index > 0U,
                    [&](const uint older, const bool) {
                        const material_glass_blow first = placed(older);
                        return first.cracks.separates(first.star, branch(field, older), float2(blow.star.center), pane.at.point.xy);
                    },
                    [](const bool met) { return !met; });
            };
            const auto hit = [&] {
                const uint key = branch(field, index);
                const Crack_star star = blow.cracks.at(blow.star, key, pane.at);
                const bool cracks = sheet < broken && (blow.star.radials > 0U || fragments > 0.0F) && !shielded();
                const Broken_glass parted = cracks ? cracked(pane, blow, star, key, sheet, before) : before;
                return sheet == 0U ? battered(pane, blow, star, key, parted) : parted;
            };
            return blow.cracks.active() ? hit() : before;
        });
    };
    const Steps<material_impact_plies> sheets(metal::clamp(broken, 1U, metal::max(plies, 1U)));
    const Broken_glass all =
        fold(sheets, Broken_glass{}, [&](const uint sheet, const Broken_glass before) { return sheet == 0U ? settled(pane, held.site, split(sheet, before)) : split(sheet, before); });

    const float left = metal::max(pane.body - all.gone.value - all.spalled, 0.0F);
    const Dual<2> moved = all.rise * (1.0F - all.lines) - all.gone;
    const auto& body = held.surface;
    const Surface_state glass = held.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::age>(
        with<&metal_surface_properties::thickness, &metal_surface_properties::coat_thickness>(body, pane.laid ? body.thickness : left, pane.laid ? left : body.coat_thickness),
        pane.laid ? held.height : held.height + moved,
        held.coat + moved,
        all.gone.value > 0.0F ? 0.0F : held.age);
    const auto within = with<&Embedded_body::depth>(all.within, metal::max(all.within.depth - all.gone.value * all.within.light.a, 0.0F));
    const Surface_state seen = within.seen_in(glass, held.constituent);
    const auto powdered = with<&metal_surface_properties::roughness, &metal_surface_properties::coat>(beneath(seen.surface, float3(1.0F)), 1.0F, float4(1.0F, 1.0F, 1.0F, 0.0F));
    const Surface_state crushed = seen.replaced(powdered, all.lines, held.constituent).with<&Surface_state::height>(select(seen.height, seen.coat, all.lines.value > 0.5F)).raised(all.crumbs);
    const float standing = metal::isfinite(all.rim.value) ? 1.0F - shape_coverage(all.rim).value : 1.0F;
    const auto& broken_glass = crushed.surface;
    const float2 kept = pane.laid ? float2(1.0F, standing) : float2(standing, 1.0F);
    return crushed.with<&Surface_state::surface, &Surface_state::coat, &Surface_state::edge, &Surface_state::pieces>(
        with<&metal_surface_properties::opacity, &metal_surface_properties::coat>(broken_glass, broken_glass.opacity * kept.x, float4(broken_glass.coat.rgb, broken_glass.coat.a * kept.y)),
        pane.laid ? mix(held.height, crushed.coat, standing) : crushed.coat,
        pane.laid ? held.edge : max(held.edge, -all.rim),
        all.piece > 0U ? held.pieces.parted(all.piece, 0.0F) : held.pieces);
}

[[gnu::always_inline]] inline auto material_impact::operator()(const Surface_state held) const -> Surface_state {
    const uint element = held.unit.own.element;
    const Clear_matter glass = Clear_matter::of(held.surface);
    const auto pane_at = [&](const Surface_location at, const float2 half_extent, const float2 strayed) {
        return Glass_pane{at, half_extent, strayed, glass.thickness, glass.thickness / float(metal::max(plies, 1U)), at.footprint(), glass.medium.ior, glass.laid};
    };
    const auto shot = [&] {
        const float2 half_extent = float3(held.unit.half_extent).xy;
        const float4 draw = unit_draws(element, seed, 11U);
        const auto own = with<&material_impact::seed>(*this, branch(seed, element));
        return (pane == 0U ? draw.x < share : pane == element) ? own.struck(held, pane_at(held.unit.within * float3(1.0F, -1.0F, 1.0F), half_extent, scatter * half_extent * (2.0F * draw.yz - 1.0F)))
                                                               : held;
    };
    return blows.count > 0U && glass.thickness > 0.0F ? (element > 0U ? shot() : struck(held, pane_at(held.site, float2(INFINITY), float2(0.0F)))) : held;
}

#endif
