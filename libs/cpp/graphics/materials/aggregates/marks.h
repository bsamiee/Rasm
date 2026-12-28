#pragma once

#include "clustering.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/impressions.h"
#include "graphics/shading/parameter.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_mark_halvings = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.2F) SUBJECT(pattern) material_marks {
    material_clustering clustering;
    float share PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Area under all of them over the area struck, past 1 where they land on each other and 0 for none") USUAL(0.01F, 4.0F);
    float size PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Length of the largest") USUAL(0.0001F, 0.1F);
    float least PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shortest of one grade over its longest");
    float abundance PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Area under the next grade, half as long, over that of this one");
    float depth PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Depth over the width, below 0 for a lump, a blister or a raised grain. Deeper than its body is thick, a mark goes through it")
        USUAL(-0.15F, 0.15F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that depth that differs from one to the next");
    float easing PARAMETER(parameter_unit_one, 0.55F, 4.0F, "Section of one: near 0.55 a ball's with an upright rim, 1 a bowl's, 2 a dish that eases into the face") USUAL(0.6F, 2.0F);
    float stretch PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Halvings of the width against the length, 0 for a round one, as angular grit and a cross peen strike") USUAL(0.0F, 1.5F);
    float turn PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Farthest a long one turns from the lay, every direction being equal at a quarter turn");
    float ridge PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height over which the ridge between two that overlap rounds off") USUAL(0.000001F, 0.00005F);
    float nesting PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Share of the depth of longer ones that shorter ones inside them add to, 0 where the deepest alone shows and 1 for shot that strikes the floor of each");
    float evenness PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "0 where they fall at random, as hail does. Above it one lands in each place of a staggered grid, anywhere in it near 0 as by hand, in its middle at 1")
        USUAL(0.0F, 0.2F);
    uint32_t halvings PARAMETER(parameter_unit_one, 0, material_mark_halvings, "Halvings from the longest grade to the shortest");
    uint32_t seed SEED("Draw of the marks");
    STAGE
#ifdef __METAL_VERSION__
    auto active() const -> bool { return share * size > 0.0F; }

    auto landed(const Surface_location at, const float lay = 0.0F, const float through = 0.0F, const float beyond = 0.0F) const -> Impression;

    template <typename Rich>
    auto landed(const Surface_location at, const float lay, const Rich rich, const float richest, const float through = 0.0F, const float beyond = 0.0F) const -> Impression;
#endif
} material_marks;

ROWS(material_marks);

static_assert(sizeof(material_marks) == 152U && alignof(material_marks) == 8U);

#ifdef __METAL_VERSION__

struct Mark_section {
    float easing;

    auto feature() const -> float { return 1.0F; }

    auto integral(const float x) const -> float4 {
        const float level = metal::max(x, 0.0F);
        const float height = metal::powr(level, easing);
        return float4(level * height / (easing + 1.0F), level * height * height / (2.0F * easing + 1.0F), height, safe_div(easing * height, level));
    }

    auto steepness(const float x) const -> float {
        const float level = metal::max(x, 0.0F);
        const float rise = easing * metal::powr(level, easing);
        return safe_div(rise * rise, level * (2.0F * easing - 1.0F));
    }

    auto bend(const float x) const -> float { return x > 0.0F ? easing * (easing - 1.0F) * metal::powr(x, easing) / (x * x) : 0.0F; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Rich>
[[gnu::always_inline]] inline auto material_marks::landed(const Surface_location at, const float lay, const Rich rich, const float richest, const float through, const float beyond) const
    -> Impression {
    constexpr float4 levels(0.00482078F, 0.10890626F, 0.44888730F, 0.86555609F);
    constexpr float4 weights(0.02415214F, 0.21521376F, 0.43693869F, 0.32369541F);
    constexpr float faintest = 1.0e-6F;
    constexpr float window = 0.75F;
    constexpr float narrowest = 0.05F;
    constexpr uint visits = (uint(material_mark_halvings) + 1U) * boolean_layer_visits;

    enum Stream : uint { crowd = 64U, lean = 65U };

    const auto pressed = [&] {
        const uint crowds = branch(seed, crowd);
        const uint leans = branch(seed, lean);
        const float narrowing = metal::exp2(stretch);
        const float ceiling = clustering.ceiling() * richest;
        const Crowd around = clustering.crowd(at, crowds).enriched(rich(at));
        const Boolean_model law{
            .share = share * narrowing * ceiling,
            .size = size,
            .least = least,
            .falloff = abundance,
            .levels = metal::min(halvings, uint(material_mark_halvings)) + 1U,
            .stray = safe_div(2.0F * beyond, size * least * metal::exp2(-float(halvings))),
            .staggered = evenness > 0.0F,
            .scatter = 1.0F - evenness,
            .overlaid = true
        };
        const auto [area, volume] = law.moments();
        const float steep = metal::max(2.0F * metal::abs(depth) / narrowing, faintest);
        const float varied = 1.0F - spread + spread * spread / 3.0F;
        const float mean = volume / area * (1.0F - 0.5F * spread);
        const float square = (4.0F * volume + least * least * least * least) / (5.0F * area) * varied;
        const float2 depths = 0.5F * steep * (mean + metal::sqrt(metal::fdim(square, mean * mean)) * float2(-1.0F, 1.0F));
        const float shallow = 2.0F * (2.0F * easing - 1.0F) * (easing + 1.0F) / (3.0F * (3.0F * easing - 1.0F));

        const float flatness = 1.0F / (narrowing * narrowing);
        const float order = (1.0F - flatness) * safe_div(metal::sin(2.0F * turn), 2.0F * turn, 1.0F);
        const float2 heading = bearing(lay);
        const float power = 2.0F * depth * depth * easing;
        const Dual<2> slanted = hidden(plane_axis(at, heading), power * (1.0F + flatness - order)) + hidden(plane_axis(at, float2(-heading.y, heading.x)), power * (1.0F + flatness + order));

        const auto one = [&](const thread Impression& before, const Boolean_element<2> mark) -> Impression {
            const Surface_location middle = at.shifted(float3(mark.local.value() * -mark.radius, 0.0F)).widened(0.0F);
            const auto lying = [&] {
                const float drawn = clustering.alike(mark.draw.w, middle, leans);
                const auto local = rotation(-lay - turn * (2.0F * drawn - 1.0F)) * mark.local;
                return squared(local[0]) + squared(local[1]) * (narrowing * narrowing);
            };
            const Dual<2> apart = narrowing > 1.0F ? lying() : length_squared(mark.local);
            const float fine = (apart.curvature[0][0] + apart.curvature[1][1]) / 24.0F;
            const float blunted = fine / (fine + narrowest);
            const float kept = 1.0F / (1.0F + blunted * (easing + 2.0F) * fine);
            const Dual<2> inside = 1.0F - apart * kept;
            const float own = 1.0F - spread * mark.draw.y;
            const float open = 1.0F - metal::powr(metal::saturate(through / metal::max(steep * mark.radius * own, FLT_MIN)), 1.0F / easing);
            const auto sunk = [&] {
                const float sharp = 1.0F - blunted;
                const Place<2, 2, true> pixel{.pixel = metal::float2x2(metal::sqrt(sharp))};
                const Dual<2> sunken = pixel.averaged(Profile<Mark_section>{{easing}}, inside - sharp * fine * kept) * (steep * mark.radius * own * kept);
                const Dual<2> covered = shape_coverage(-inside) * kept;
                return before.joined({sunken + slanted * (own * metal::sqrt((1.0F - kept * kept) * covered.value / (2.0F * easing - 1.0F))), covered}, ridge);
            };
            const auto accepted = [&] { return clustering.accepted(middle, 2.0F * mark.radius, crowds) * rich(middle).value / richest; };
            const bool touched = inside.value > -window * metal::length(inside.slope);
            const bool lands = (touched || open > 0.0F) && mark.draw.z < accepted();
            const Impression met = lands && touched ? sunk() : before;
            return lands && open > 0.0F ? with<&Impression::wall>(met, min(before.wall, (sqrt(max(apart, faintest)) - metal::sqrt(open)) * (mark.radius / narrowing))) : met;
        };
        const auto settled = [&](const thread Impression& before, const thread Impression& drawn, const Boolean_level level) -> Impression {
            const Dual<2> under = before.rise * nesting;
            const Impression near{resolved_maximum(before.rise, under + drawn.rise, ridge, under.value), before.pressed + (1.0F - before.pressed) * drawn.pressed, min(before.wall, drawn.wall)};
            const auto faded = [&]() -> Impression {
                const float2 deep = depths * level.size;
                const float count = level.share / (narrowing * ceiling);
                const auto bare = [&](const auto below) {
                    const decltype(below) inverse = 1.0F / easing;
                    return 1.0F - 0.5F * (metal::powr(metal::min(below / deep.x, 1.0F), inverse) + metal::powr(metal::min(below / deep.y, 1.0F), inverse));
                };
                const auto deeper = [&](const float floor) {
                    const float left = metal::fdim(deep.y, floor);
                    const float4 below = deep.y - left + left * levels;
                    const auto met = around.missed(count * bare(below), evenness);
                    const metal::float4x4 terms(float4(1.0F), below, metal::powr(below / deep.y, float4(1.0F - 1.0F / easing)), float4(0.0F));
                    return left * float4((weights * (1.0F - met.none) * terms).xy, (weights * met.rate * terms).xz);
                };
                const float ground = before.pressed.value;
                const float floor = safe_div((1.0F - nesting) * before.rise.value, ground);
                const float4 further = metal::mix(deeper(0.0F), deeper(floor), ground);
                const float2 covered = 1.0F - around.missed(count * bare(floor * float2(1.0F, shallow)), evenness).none;
                const auto any = around.missed(count, evenness);
                const auto followed = [&](const float value, const float rate) { return around.content.mapped(value, safe_div(rate, around.content.value)); };
                const float sunken = ground * floor + further.x;
                const float scatter = metal::max(before.rise.variance, ground * floor * floor + 2.0F * further.y - sunken * sunken);
                const Dual<2> earlier(0.0F, float2(0.0F), metal::float2x2(0.0F), scatter, before.rise.slope_covariance * (1.0F - covered.y * (1.0F - nesting * nesting)));
                const Dual<2> known = before.rise.without_unresolved_variance().mapped(before.rise.value, 1.0F - covered.x) + followed(further.x, further.z);
                const Dual<2> lost = earlier + slanted * metal::sqrt(4.0F * varied * further.w / (deep.x + deep.y));
                const float unseen = 1.0F - level.seen;
                return {
                    near.rise * level.seen + known * unseen + lost * metal::sqrt(level.hidden()),
                    near.pressed * level.seen + (before.pressed + (1.0F - before.pressed) * followed(1.0F - any.none, any.rate)) * unseen,
                    near.wall
                };
            };
            return level.seen < 1.0F ? faded() : near;
        };
        const Impression all = boolean_fold<2, visits>(law, at, seed, Impression{}, one, settled);
        return Impression{depth > 0.0F ? -all.rise : all.rise, all.pressed, all.wall};
    };
    return active() ? pressed() : Impression{};
}

[[gnu::always_inline]] inline auto material_marks::landed(const Surface_location at, const float lay, const float through, const float beyond) const -> Impression {
    return landed(at, lay, [](const Surface_location) { return Dual<2>(1.0F); }, 1.0F, through, beyond);
}

MEANING("Opens a body wherever marks reach deeper than it is thick, its edge then lying at the hole") [[gnu::always_inline]] static inline auto pierced(
    const Surface_state held, const Impression marks) -> Surface_state {
    const float thickness = held.surface.thickness;
    const auto opened = [&] {
        const float share = safe_div(1.0F, marks.pressed.value);
        const Dual<2> deep = marks.rise * -share;
        const float scatter = (marks.rise.variance + marks.rise.value * marks.rise.value) * share - deep.value * deep.value + metal::length_squared(deep.slope) / 12.0F;
        const float gone = marks.pressed.value * normal_survival((thickness - deep.value) * metal::rsqrt(metal::max(scatter, FLT_MIN)));
        return held.with<&Surface_state::surface, &Surface_state::edge>(with<&metal_surface_properties::opacity>(held.surface, held.surface.opacity * (1.0F - gone)), max(held.edge, -marks.wall));
    };
    return thickness > 0.0F ? opened() : held;
}

[[gnu::always_inline]] inline auto material_marks::operator()(const Surface_state held) const -> Surface_state {
    const float thickness = held.surface.thickness;
    const bool deep = depth * size > thickness;
    const Impression marks = landed(held.site, 0.0F, deep ? thickness : INFINITY, 0.5F * size * float(deep && thickness > 0.0F));
    return pierced(held, marks).raised(thickness > 0.0F ? max(marks.rise, -thickness) : marks.rise);
}

[[gnu::always_inline]] static inline auto landed(const material_marks_rows causes, const Surface_location at, const float lay = 0.0F) -> Impression {
    return fold(Steps<field_rows_limit>(causes.count), Impression{}, [&](const uint index, const thread Impression& before) {
        const material_marks cause = causes.first[index];
        return before.joined(cause.landed(at, lay), cause.ridge);
    });
}

#endif
