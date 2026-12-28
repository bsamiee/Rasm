#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/impact.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_impact_blows = 3, material_impact_plies = 3 };

#ifdef __METAL_VERSION__
constexpr constant float counted_square = 0.05F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_glass_blow {
    material_blow star MEANING("Place of the blow and the cracks that run out from it");
    float hole PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius of what it knocked right through") USUAL(0.0F, 0.02F);
    float crater PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius of the shell it flaked off the near face") USUAL(0.0F, 0.02F);
    float spall PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius of the shell it flaked off the far face") USUAL(0.0F, 0.03F);
    float depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of a flaked shell at the blow over the thickness of a ply");
    float cone PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius of the cone it cracked loose and left in place, seen as a disc in the glass") USUAL(0.0F, 0.0125F);
    float crushed PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance past the hole over which the glass is crushed white") USUAL(0.0F, 0.02F);
} material_glass_blow;

typedef struct ROLE(wear, 0.3F) material_impact {
    material_glass_blow blows MEANING("Blows in the order they landed, the cracks of a later one ending on those of an earlier one")[material_impact_blows];
    uint32_t struck PARAMETER(parameter_unit_one, 0, material_impact_blows, "Blows that landed");
    uint32_t pane MEANING("Element they landed on, 0 for a share of the panes, or for a surface that is one pane");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the panes struck where the surface is laid in panes, each broken in its own way");
    float scatter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Farthest the blows stray from pane to pane over half the size of a pane");
    uint32_t plies PARAMETER(parameter_unit_one, 1, material_impact_plies, "Plies the pane is laminated from, 1 for a single sheet");
    uint32_t broken PARAMETER(parameter_unit_one, 0, material_impact_plies, "Plies that cracked from the near one inward, each with cracks of its own");
    material_star cracks MEANING("How the cracks of every blow run");
    float fragments PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Pieces in a square of 50 mm as EN 12150-1 counts them, 0 for glass that was not toughened") USUAL(30.0F, 160.0F);
    float splinters PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance from the first blow up to which toughened glass breaks in long splinters") USUAL(0.01F, 0.2F);
    float opening PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width a crack shows on the face") USUAL(0.00005F, 0.0005F);
    float glint PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light a crack turns back");
    float lean PARAMETER(parameter_unit_radian, 0.0F, 1.0F, "Standard deviation of a crack's lean through the glass, which shows its face as a ribbon beside the line") USUAL(0.0F, 0.5F);
    float hackle PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the steps on a broken face") USUAL(0.0005F, 0.005F);
    float crumb PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Breadth of the largest crumbs where the glass is crushed, 0 for powder alone") USUAL(0.0002F, 0.003F);
    float tilt PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Standard deviation of the slope of a shard beside the blow") USUAL(0.0F, 0.03F);
    uint32_t seed MEANING("Draw of the cracks");
    STAGE
#ifdef __METAL_VERSION__
    auto struck_at(const Surface_state held, const Surface_location at) const -> Surface_state;
#endif
} material_impact;

#ifdef __METAL_VERSION__

#include "embedded.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/random/hash.h"

struct Shattered {
    Embedded_body within;
    Dual<2> face;
    Dual<2> rise;
    Dual<2> flaked;
    Dual<2> crumbs;
    Dual<2> rim = INFINITY;
    float thinned = 0.0F;
    uint piece = 0U;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_impact::struck_at(const Surface_state held, const Surface_location at) const -> Surface_state {
    const material_medium host = material_medium::of(held.surface);
    const float body = held.surface.thickness;
    const float ply = body / float(metal::max(plies, 1U));
    const float pixel = at.footprint();
    const float3 white(1.0F);
    const auto line = [&](const Dual<2> away, const float gap) {
        const Dual<2> mean = metal::min(safe_div(opening, gap), 1.0F);
        return opening > 0.0F && metal::isfinite(away.value) ? mix(mean, band_coverage(away, 0.5F * opening), gap > 0.0F ? noise_visibility(pixel / gap) : 0.0F) : Dual<2>();
    };
    const auto united = [](const Dual<2> a, const Dual<2> b) { return a + b - a * b; };
    const auto broken_face = [&](const Embedded_body over, const float inside, const float angle, const float along, const float top, const uint name) {
        const float rate = metal::tan(metal::min(metal::abs(angle), 1.2F));
        const auto seen = [&] {
            const float depth = inside / rate;
            const float stepped = uneven(float3(along, depth, float(name & 0xFFFU) * hackle), hackle, brownian, 1.0F, pixel, branch(seed, 1U));
            const float ended = metal::saturate(safe_div(rate * ply - inside, pixel, 1.0F) + 0.5F);
            return over.behind(white, metal::saturate(glint * stepped) * ended, top + depth);
        };
        return ply > 0.0F && rate > 0.0F && inside >= 0.0F && inside < rate * ply + 0.5F * pixel ? seen() : over;
    };

    const auto cracked = [&](const material_blow blow, const Crack_star star, const uint key, const uint sheet, const Shattered before) {
        const float top = float(sheet) * ply;
        const float bound = splinters * (1.0F + 0.5F * cracks.unevenness * (unit_draws(uint2(branch(star.sector.key, 2U))).x - 0.5F));
        const Dual<2> bounded = fragments > 0.0F && blow.radials > 0U ? line(star.level - bound, splinters) : Dual<2>();
        const auto laid = [&](const Dual<2> lines, const Dual<2> rise, const uint piece, const auto faces) {
            const Dual<2> bright = lines * glint;
            return sheet == 0U ? with<&Shattered::within, &Shattered::face, &Shattered::rise, &Shattered::piece>(
                                     before, faces(before.within), united(before.face, bright), before.rise + rise * (1.0F - lines), piece > 0U ? branch(before.piece, piece) : before.piece)
                               : with<&Shattered::within>(before, faces(before.within.behind(white, bright.value, top)));
        };
        const auto shards = [&] {
            const float around = star.radius.value;
            const auto run_out = [&](const Radial_crack crack, const Dual<2> beside) {
                return crack.open(around) ? line(beside, star.breadth.x) * metal::sqrt(crack.left(star.radius).value) : Dual<2>();
            };
            const Dual<2> radial = united(run_out(star.sector.low, star.low), run_out(star.sector.high, star.high));
            const Dual<2> concentric = united(line(star.inner, star.breadth.y), line(star.outer, star.breadth.y));
            const auto leaning = [&](const Radial_crack crack) {
                const uint own = branch(crack.key, 3U);
                return crack.open(around) ? lean * (normal_quantile(unit_draws(uint2(own)).x) + cracks.kinked(own, star.octave).value) : 0.0F;
            };
            const float low = leaning(star.sector.low);
            const float high = leaning(star.sector.high);
            const auto faces = [&](const Embedded_body over) {
                const Embedded_body first = low > 0.0F ? broken_face(over, star.low.value, low, around, top, star.sector.low.key) : over;
                return high < 0.0F ? broken_face(first, star.high.value, high, around, top, star.sector.high.key) : first;
            };
            const float2 slope = tilt * star.fading * normal_quantile(unit_draws(pcg(uint3(star.shard, 4U, 0U))).xy);
            return laid(united(united(radial, concentric), bounded), (plane_axis(at, slope) - metal::dot(star.hub, slope)) * star.free, star.parts() ? star.shard : 0U, faces);
        };
        const auto dice = [&] {
            const float size = counted_square * metal::rsqrt(fragments);
            const auto axis = [&](const float2 heading) { return plane_axis(at, heading) / size; };
            const Place<2, 2, true> place{{{{axis(float2(1.0F, 0.0F)), axis(float2(0.0F, 1.0F))}}}, metal::float2x2(1.0F), int2(0), branch(key, 5U), 0U};
            const auto die = Cells<>{{}, cracks.unevenness, 0.0F}(place);
            const Dual<2> wall = die.border() * size;
            const float4 draw = unit_draws(pcg(uint4(die.identity(), key, 6U, 0U)));
            const float2 slope = tilt * normal_quantile(draw.xy);
            const auto faces = [&](const Embedded_body over) { return broken_face(over, wall.value, lean * normal_quantile(draw.z), at.point.x + at.point.y, top, die.identity()); };
            const Dual<2> rise(-size * metal::dot(die.first.from, slope), at.differential(float3(slope, 0.0F)));
            return laid(united(bounded, line(wall, 0.5F * size)), rise * noise_visibility(pixel / size), die.identity(), faces);
        };
        return fragments > 0.0F && star.level.value > bound ? dice() : blow.radials > 0U ? shards() : before;
    };

    const auto battered = [&](const material_glass_blow blow, const Crack_star star, const uint key, const Shattered before) {
        const float ragged = 1.0F + 0.5F * cracks.unevenness * (2.0F * unit_draws(uint2(branch(star.sector.key, 7U))).x - 1.0F);
        const Dual<2> rim = star.level - blow.hole * ragged;
        const auto shelled = [&](const float extent) {
            const float width = extent * ragged - blow.hole;
            const Dual<2> climb = width > 0.0F ? saturate(1.0F - max(rim, 0.0F) / width) : Dual<2>();
            const Dual<2> ribbed = hackle > pixel ? 1.0F + cospi(star.radius * (2.0F / hackle)) * 0.05F : Dual<2>(1.0F);
            return squared(climb) * ribbed * (blow.depth * ply);
        };
        const Dual<2> flaked = shelled(blow.crater);
        const Dual<2> spalled = shelled(blow.spall);
        const auto coned = [&] {
            const Dual<2> border = star.radius - blow.cone;
            const float disc = coverage(border).value * air_gap_reflectance(ply / blow.cone, host.ior);
            return before.within.behind(white, metal::max(disc, glint * line(border, blow.cone).value), ply * metal::min(star.radius.value / blow.cone, 1.0F));
        };
        const Embedded_body loose = blow.cone > 0.0F && ply > 0.0F ? coned() : before.within;
        const auto hollowed = [&] {
            const float steepness = metal::length(metric_slope(at, spalled.without_unresolved_variance()).xy);
            return loose.behind(white, glint * air_gap_reflectance(steepness, host.ior), metal::max(body - spalled.value, 0.0F));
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
        return with<&Shattered::within, &Shattered::face, &Shattered::flaked, &Shattered::crumbs, &Shattered::rim, &Shattered::thinned>(before,
            spalled.value > 0.0F ? hollowed() : loose,
            united(before.face, dusted ? metal::saturate(powder * uneven(at.point, crumb, brownian, 1.0F, pixel, branch(key, 9U))) : 0.0F),
            max(before.flaked, flaked),
            dusted && crumb > 0.0F ? max(before.crumbs, heaped()) : before.crumbs,
            blow.hole > 0.0F ? min(before.rim, rim) : before.rim,
            metal::max(before.thinned, spalled.value));
    };

    const auto landed = [&](const uint sheet, const Shattered start) {
        const uint field = branch(branch(seed, sheet), 10U);
        return fold(Steps<material_impact_blows>(struck), start, [&](const uint index, const Shattered before) {
            const material_glass_blow blow = blows[index];
            const auto shielded = [&] {
                return fold(
                    Steps<material_impact_blows>(index),
                    fragments > 0.0F && index > 0U,
                    [&](const uint older, const bool) { return cracks.parted(blows[older].star, branch(field, older), at, float2(blow.star.center)); },
                    [](const bool met) { return !met; });
            };
            const uint key = branch(field, index);
            const Crack_star star = cracks.at(blow.star, key, at);
            const Shattered split = sheet < broken && (blow.star.radials > 0U || fragments > 0.0F) && !shielded() ? cracked(blow.star, star, key, sheet, before) : before;
            return sheet == 0U ? battered(blow, star, key, split) : split;
        });
    };
    const Shattered all = fold(Steps<material_impact_plies>(metal::clamp(broken, 1U, metal::max(plies, 1U))), Shattered{}, landed);

    const float left = metal::max(body - all.flaked.value - all.thinned, 0.0F);
    const Surface_state glass = held.with<&Surface_state::surface>(with<&metal_surface_properties::thickness>(held.surface, left)).raised(all.rise - all.flaked);
    const Surface_state seen = all.within.seen_in(glass, held.constituent);
    const auto powdered = with<&metal_surface_properties::roughness>(beneath(seen.surface, white), 1.0F);
    const Surface_state crushed = seen.replaced(powdered, all.face, held.constituent).with<&Surface_state::height>(select(seen.height, seen.coat, all.face.value > 0.5F)).raised(all.crumbs);
    const float standing = metal::isfinite(all.rim.value) ? 1.0F - coverage(all.rim).value : 1.0F;
    return crushed.with<&Surface_state::surface, &Surface_state::edge, &Surface_state::pieces>(
        with<&metal_surface_properties::opacity>(crushed.surface, crushed.surface.opacity * standing), max(held.edge, -all.rim), all.piece > 0U ? held.pieces.parted(all.piece, 0.0F) : held.pieces);
}

inline auto material_impact::operator()(const Surface_state held) const -> Surface_state {
    const uint element = held.unit.own.element;
    const auto shot = [&] {
        const float4 draw = unit_draws(pcg(uint4(element, seed, 11U, 0U)));
        const float2 strayed = scatter * float3(held.unit.half_extent).xy * (2.0F * draw.yz - 1.0F);
        const Surface_location within{held.unit.within.point - float3(strayed, 0.0F), held.unit.within.dx, held.unit.within.dy};
        const auto own = with<&material_impact::seed>(*this, branch(seed, element));
        return (pane == 0U ? draw.x < share : pane == element) ? own.struck_at(held, within) : held;
    };
    return struck > 0U && cracks.active() ? (element > 0U ? shot() : struck_at(held, held.site)) : held;
}

#endif
