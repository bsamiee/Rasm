#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "skin.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_scales {
    material_rows rows;
    float valley PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the fold between scales at half its depth, 0 for none") USUAL(0.0003F, 0.003F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth of that fold") USUAL(0.0001F, 0.002F);
    float fullness PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Section of a scale, a cushion below 1 and a flat plate with steep sides above it") USUAL(0.8F, 3.0F);
    float corner PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far a scale draws back from its corners, leaving pockets of skin, and how round its shoulders are there");
    float lap PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Halvings of the fold from the side of a scale to its free rear end, and doublings to its hinge in front");
    float overlap PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Share of its length a scale lays over the one behind it, 0 for plates that meet at a hinge") USUAL(0.0F, 0.4F);
    float lift PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of its free rear edge over its hinge, once scales overlap") USUAL(0.00005F, 0.0008F);
    float hang PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance that edge hangs over the scale behind") USUAL(0.0F, 0.0006F);
    float dome PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of the middle of a scale over its rim") USUAL(0.0F, 0.001F);
    float grinding PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Share of its height over the bottom of the fold ground away, down to one plane that a large scale stands through first and a small one last");
    float spread PARAMETER(parameter_unit_one, 0.0F, 0.4F, "Standard deviation of the logarithm of size between scales") USUAL(0.0F, 0.25F);
    float pearl PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Doublings in size of the scales at the crown of the back, as on a ray");
    packed_float2 crown PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Half length and half width of that crown, around the spine where the neck starts") USUAL(0.002F, 0.03F);
    float skin PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Half the width of the bare skin at the bottom of the fold");
    float tilt PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Standard deviation of the slope of a scale's face") USUAL(0.0F, 0.04F);
    float between PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Size of the small bead in a pocket three scales leave, over the one that touches them all, 0 for bare skin") USUAL(0.0F, 0.95F);
#ifdef __METAL_VERSION__
    auto nearest(const Skin_place& skin, const uint seed) const -> struct Nearest_scale;
#endif
} material_scales;

typedef struct ROLE(substance, 0.3F) SUBJECT(pattern) material_scaled_skin {
    material_constituent plate MEANING("Horn or enamel of a scale");
    material_corium corium MEANING("Skin or dentine under it, which wear and grinding bare");
    material_constituent hinge MEANING("Bare skin between scales");
    material_anatomy anatomy;
    material_scales scales MEANING("Sizes of a scale as wide as its row is at the spine. A larger or a smaller one has the same shape");
    material_creases wrinkles MEANING("Creases on the face of a scale");
    material_marking marking;
    float keel PARAMETER(
        parameter_unit_meter, 0.0F, 0.02F, "Height of the ridge along the middle of a scale at its rear, rising from its front and lost with the area of scales that shrink on the flank");
    float keel_width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of that ridge at its crest, its sides spreading over the scale");
    float slit PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width and depth of the slit along its crest, 0 for none");
    float stain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the slit loses");
    float organ PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Radius of the sense organ near the rear of a scale, 0 for none");
    packed_float2 organ_place PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Place of that organ behind the middle of a scale and the farthest beside it, over half its size") USUAL(0.0F, 0.9F);
    float organ_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the scales that carry one");
    float shading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light a scale loses toward its rim");
    float rim PARAMETER(parameter_unit_one, 0.01F, 2.0F, "Width of that shade, over half the narrow side of a scale") USUAL(0.1F, 0.5F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of the pigment between scales");
    float flexing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far bending opened the hinges, which a finish pales, cracks and wears at");
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the reflection a wider lobe takes, as layers of horn scatter it") USUAL(0.0F, 0.6F);
    float haze_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of that lobe between the roughness and 1");
    uint32_t seed SEED("Draw of the animal");
    STAGE
} material_scaled_skin;

#ifdef __METAL_VERSION__

struct Nearest_scale {
    Row_member member;
    Dual<2> edge MEANING("Meters to its border, below 0 on the bare skin beside it");
    Dual<2> rise MEANING("Share of the way from its hinge to its free edge, once scales overlap") = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_scales::nearest(const Skin_place& skin, const uint seed) const -> Nearest_scale {
    constexpr uint stacked = 4U;
    constexpr float shortest = 1.0F / 3.0F;
    constexpr float farthest = 1.0e3F;

    struct Pile {
        uint top;
        Dual<2> clear = 1.0F;
        Dual<2> rise = 0.0F;
        float shown = 0.0F;
    };

    struct Seat {
        float2 at MEANING("Middle of the bead from here, in meters");
        float room;
        float missed;
    };

    const float open = 1.0F - rows.squareness * metal::min(skin.width.value * skin.width.value, 1.0F);
    const float rim = metal::exp2(0.5F * open * (1.0F - 2.0F * rows.nesting - corner * open));
    const float2 lapped(1.0F / metal::max((1.0F - rows.nesting) * (1.0F - overlap), shortest), 1.0F);
    const float2 behind(skin.along.value - skin.body.nape, skin.counted.value);
    const auto laid = rows.around(skin, seed);
    const auto members = collected<row_neighbors>([&](const uint index) {
        const Row_member own = laid[index];
        const float2 away = safe_div(behind - own.offset, float2(crown), float2(INFINITY));
        const float size = metal::exp2(M_LOG2E_F * spread * triangular_draw(unit_draws(own.words).z) + pearl * metal::exp(-metal::length_squared(away)));
        return with<&Row_member::half_extent>(own, own.half_extent * lapped * size);
    });
    const auto radius = [&](const Row_member own, const Dual_vector<2, 2> place) __attribute__((always_inline)) {
        const auto over = place * (1.0F / own.half_extent);
        return composed<2>(Minkowski_norm{2.0F / open}.level(over.value(), 0.0F), over);
    };
    const auto radii = collected<row_neighbors>([&](const uint index) { return radius(members[index], members[index].apart(skin)); });
    const metal::float2x3 steps = reciprocal_steps(skin.at);
    const auto meters = [&](const Dual<2> level) {
        return safe_div(level, composed<2>(Dual<2>::rooted(level.slope, metal::transpose(steps) * steps), gradient(level)), Dual<2>(metal::copysign(farthest, level.value)));
    };
    const uint home = unrolled<1, int(row_neighbors)>(0U, [&](const int index, const uint held) { return radii[uint(index)].value < radii[held].value ? uint(index) : held; });
    const auto pocketed = [&](const Nearest_scale beside) -> Nearest_scale {
        constexpr float settled = 0x1p-4F;
        const Ranking<stacked> order =
            unrolled<0, int(row_neighbors)>(Ranking<stacked>{}, [&](const int index, const Ranking<stacked> held) { return held.met(radii[uint(index)].value, uint(index)); });
        const auto own = collected<3U>([&](const uint rank) { return members[order.visit(rank)]; });
        const auto way = [&](const uint rank) { return own[rank].apart(skin).value(); };
        const auto clear = [&](const uint rank, const float2 at) __attribute__((always_inline)) {
            const auto place = Dual_vector<2, 2>::variables(way(rank) + at);
            return length(place) * (1.0F - rim / radius(own[rank], place));
        };
        const Seat seat = fold(Steps<4U>(), Seat{(way(0U) + way(1U) + way(2U)) / -3.0F, 0.0F, INFINITY}, [&](const uint, const Seat held) {
            const Dual<2> first = clear(0U, held.at);
            const Dual<2> second = clear(1U, held.at) - first;
            const Dual<2> third = clear(2U, held.at) - first;
            const float2 step = inverted(metal::transpose(metal::float2x2(second.slope, third.slope))) * float2(second.value, third.value);
            return Seat{held.at - step, first.value - metal::dot(first.slope, step), metal::length(step)};
        });
        const float reach = between * seat.room;
        const float width = skin.width.value;
        const Row_member bead{-seat.at / float2(1.0F, width), float2(reach), width, own[0].site, own[0].words + own[1].words + own[2].words};
        const auto place = bead.apart(skin);
        const Dual<2> edge = min(reach - length(place[0], place[1]), meters(radii[order.visit(3U)] - radii[order.visit(2U)]));
        return seat.missed < settled * reach && edge.value > beside.edge.value ? Nearest_scale{bead, edge} : beside;
    };
    const auto abutting = [&]() -> Nearest_scale {
        const Dual<2> border = unrolled<0, int(row_neighbors)>(Row_borders::of(corner), [&](const int index, const Row_borders held) {
            return uint(index) == home ? held : held.met(max(meters(radii[uint(index)] - radii[home]), FLT_EPSILON));
        }).away();
        const Nearest_scale whole{members[home], corner > 0.0F ? min(border, meters(rim - radii[home])) : border};
        return between > 0.0F && whole.edge.value < 0.0F ? pocketed(whole) : whole;
    };
    const auto shingled = [&]() -> Nearest_scale {
        const auto outside = collected<row_neighbors>([&](const uint index) { return meters(radii[index] - 1.0F); });
        const Ranking<stacked> order = unrolled<0, int(row_neighbors)>(Ranking<stacked>{},
            [&](const int index, const Ranking<stacked> held) { return outside[uint(index)].value < 0.5F * skin.pixel.value ? held.met(-members[uint(index)].offset.x, uint(index)) : held; });
        const Pile pile = unrolled<0, int(stacked)>(Pile{home}, [&](const int rank, const Pile held) {
            const auto covered = [&] {
                const uint index = order.visit(uint(rank));
                const Dual<2> area = shape_coverage(outside[index]);
                const Dual<2> shown = held.clear * area;
                const Dual<2> lifted = saturate(0.5F + members[index].apart(skin)[0] * (0.5F / members[index].half_extent.x));
                return Pile{shown.value > held.shown ? index : held.top, held.clear * (1.0F - area), held.rise + shown * lifted, metal::max(shown.value, held.shown)};
            };
            return metal::isfinite(order.order(uint(rank))) && held.clear.value > 0.0F ? covered() : held;
        });
        const Row_member top = members[pile.top];
        const Dual<2> edge = unrolled<0, int(row_neighbors)>(-outside[pile.top], [&](const int index, const Dual<2> held) {
            const Dual<2> front = outside[uint(index)];
            return members[uint(index)].offset.x > top.offset.x && front.value > 0.0F && front.value < held.value ? front : held;
        });
        return {top, edge, pile.rise};
    };
    return overlap > 0.0F ? shingled() : abutting();
}

inline auto material_scaled_skin::operator()(const Surface_state held) const -> Surface_state {
    const auto scaled = [&] {
        constexpr float mounded = 4.0F / 9.0F;
        constexpr float mounding = 64.0F / 225.0F - mounded * mounded;
        const Skin_place skin = anatomy.mapped(held.stock, branch(seed, 0U));
        const Nearest_scale found = scales.nearest(skin, branch(seed, 1U));
        const auto place = found.member.apart(skin);
        const float4 draw = unit_draws(pcg(found.member.words));
        const Dual<2> pixel = skin.pixel;
        const float2 half_extent = found.member.half_extent;
        const float narrow = metal::min(half_extent.x, half_extent.y);
        const Dual<2> seen = frequency_clamp(pixel / narrow);

        const float2 common = 0.5F * float2(scales.rows.pitch);
        const float width = skin.width.value;
        const float size = metal::mix(width, half_extent.y / common.y, frequency_clamp(pixel.value / (width * metal::min(common.x, common.y))));
        const float kept = metal::min(size * size, 1.0F);
        const float depth = size * scales.depth;
        const float dome = size * scales.dome;
        const float half_width = 0.5F * size * scales.valley;
        const float gap = size * scales.skin;

        const Dual<2> distance = max(found.edge, 0.0F);
        const Dual<2> inside = smoothstep(0.0F, 0.5F, safe_div(distance, pixel, float(distance.value > 0.0F)));
        const auto hinged = [&] {
            const auto way = [&](const Dual<2> run) { return safe_normalize(metric_relief(held.stock, run).slope); };
            return exp(inside * (M_LN2_F * scales.lap * metal::dot(way(found.edge), way(place[0]))));
        };
        const Dual<2> valley = crease_profile(distance, scales.lap > 0.0F ? half_width * hinged() : Dual<2>(half_width), scales.fullness, pixel);
        const Dual<2> face = (1.0F - valley) * inside;
        const float2 plated = metal::saturate(1.0F - gap / half_extent);
        const Dual<2> bare = scales.skin > 0.0F ? mix(1.0F - plated.x * plated.y, shape_coverage(found.edge - gap), seen) : Dual<2>();
        const Dual<2> openness = max(valley, bare);

        const Dual<2> along = place[0] / half_extent.x;
        const Dual<2> across = place[1] / half_extent.y;
        const float2 leaned = scales.tilt * normal_quantile(draw.xy);
        const auto sensed = [&] {
            const float2 center = half_extent * float2(organ_place) * float2(1.0F, 2.0F * draw.y - 1.0F);
            return mound<2>(length(place[0] - center.x, place[1] - center.y), organ, pixel) * organ;
        };
        const auto keeled = [&] { return squared(max(1.0F - length(across, Dual<2>(0.5F * keel_width / half_extent.y)), 0.0F)) * saturate(0.5F + 0.5F * along) * (keel * kept); };
        const Dual<2> cleft = slit > 0.0F ? mound(place[1], slit, pixel) * (face * seen * kept) : Dual<2>();
        const Crease_relief lined = wrinkles.formed() ? sample_creases(wrinkles, with<&Skin_place::at>(skin, skin_location(place[0] + draw.x, place[1] + draw.y, {}))) : Crease_relief{};
        const Dual<2> top = dome * (max(1.0F - squared(along), 0.0F) * max(1.0F - squared(across), 0.0F)) + place[0] * leaned.x + place[1] * leaned.y + (keel > 0.0F ? keeled() : Dual<2>())
                            - (draw.z < organ_share && organ > 0.0F && organ < 0.5F * narrow ? sensed() : Dual<2>()) - lined.depth;
        const Dual<2> averaged(depth + mounded * dome, 0.0F, metal::float2x2(0.0F), mounding * dome * dome);
        const Dual<2> stood = mix(averaged, depth * (1.0F - valley) + face * top - cleft * slit, seen);
        const float plane = (scales.depth + scales.dome) * (1.0F - scales.grinding);
        const Dual<2> ground = scales.grinding > 0.0F ? stood - skin.width * plane : Dual<2>(-INFINITY);
        const Dual<2> laid = scales.overlap > 0.0F ? scales.lift * mix(Dual<2>(0.5F), found.rise, seen) : Dual<2>();
        const float steep = safe_div(size * metal::max(plane - scales.depth, 0.0F), narrow);
        const Dual<2> hidden_slope = held.stock.hidden(safe_div(depth * depth, half_width * narrow) * (1.0F - frequency_clamp(safe_div(pixel.value, 2.0F * half_width, 1.0F))))
                                     + held.stock.hidden(2.0F * steep * steep, seen.value);

        const Surface_location middle = skin.at.shifted(-float3(place[0].value, place[1].value, 0.0F));
        const float3 marked = marking.over(float3(plate.solved().color), middle, metal::max3(pixel.value, 2.0F * half_extent.x, 2.0F * half_extent.y), draw.x);
        const float edged = shading * metal::exp(-distance.value / (metal::max(rim, FLT_EPSILON) * narrow));
        const float3 tone = tinted(marked, float3(metal::exp(variety * seen.value * normal_quantile(draw.w)))) * ((1.0F - edged) * (1.0F - stain * cleft.value));
        const auto substance = plate.surface(held.surface);
        const auto horn = hazed(with<&metal_surface_properties::base, &metal_surface_properties::subsurface>(substance, float4(tone, 1.0F), float4(tone, substance.subsurface.a)), haze, haze_spread);
        const float hung = scales.overlap > 0.0F ? scales.hang * seen.value * metal::smoothstep(0.5F, 1.0F, found.rise.value) : 0.0F;
        const Surface_state grown =
            held.raised(stood - (scales.grinding > 0.0F ? positive_part(ground) : Dual<2>()) - skin.width * scales.depth + laid + hidden_slope)
                .with<&Surface_state::surface, &Surface_state::pores, &Surface_state::wear, &Surface_state::edge, &Surface_state::element, &Surface_state::constituent, &Surface_state::displacement>(
                    phase_mixed(horn, hinge.surface(held.surface), bare.value),
                    max(openness, lined.openness),
                    metal::max3(held.wear, flexing * openness.value, wrinkles.strain * lined.openness.value * face.value),
                    -found.edge,
                    found.member.words.x,
                    held.constituent + uint(bare.value > 0.5F),
                    held.displacement + hung * safe_normalize(metric_relief(held.site, skin.along).slope));
        return corium.beneath(grown, branch(seed, 2U), ground);
    };
    return scales.rows.laid() ? scaled() : held.with<&Surface_state::surface>(plate.surface(held.surface));
}

#endif
