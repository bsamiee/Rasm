#pragma once

#include "clustering.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/impressions.h"
#include "graphics/shading/parameter.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/gathering.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_mark_halvings = 8, material_mark_causes = 16 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.2F) material_marks {
    material_clustering clustering;
    float share PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Area under all of them over the area struck, past 1 where they land on each other and 0 for none") USUAL(0.01F, 4.0F);
    float size PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Length of the largest") USUAL(0.0001F, 0.1F);
    float least PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shortest of one grade over its longest");
    float abundance PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Area under the next grade, half as long, over that of this one");
    float depth PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Depth over the width, below 0 for a lump, a blister or a raised grain") USUAL(-0.15F, 0.15F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that depth that differs from one to the next");
    float easing PARAMETER(parameter_unit_one, 0.55F, 4.0F, "Section of one: near 0.55 a ball's with an upright rim, 1 a bowl's, 2 a dish that eases into the face") USUAL(0.6F, 2.0F);
    float stretch PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Halvings of the width against the length, 0 for a round one, as angular grit and a cross peen strike") USUAL(0.0F, 1.5F);
    float turn PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Farthest a long one turns from the lay, every direction being equal at a quarter turn");
    float ridge PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height over which the ridge between two that overlap rounds off") USUAL(0.000001F, 0.00005F);
    uint32_t halvings PARAMETER(parameter_unit_one, 0, material_mark_halvings, "Halvings from the longest grade to the shortest");
    uint32_t seed MEANING("Draw of the marks");
    STAGE
#ifdef __METAL_VERSION__
    auto active() const -> bool { return share * size > 0.0F && depth != 0.0F; }

    auto landed(const Surface_location at, const float lay = 0.0F) const -> Impression;

private:
    static auto deepest(const Dual<2> first, const Dual<2> second, const float ridge) -> Dual<2>;
#endif
} material_marks;

MATERIAL_ROWS(material_marks);

static_assert(sizeof(material_marks) == 200U && alignof(material_marks) == 8U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_marks::deepest(const Dual<2> first, const Dual<2> second, const float ridge) -> Dual<2> {
    const bool deeper = second.value > first.value;
    const Dual<2> high = select(first, second, deeper);
    const Dual<2> low = select(second, first, deeper);
    const auto rounded = [&]() -> Dual<2> {
        const float2 scaled = metal::exp(float2(low.value - high.value, -high.value) / ridge);
        const float total = 1.0F + (scaled.x - scaled.y);
        const float2 weights = float2(1.0F, scaled.x) / total;
        const float2 slope = weights.x * high.slope + weights.y * low.slope;
        const auto bend = [&](const Dual<2> mark) { return mark.curvature + Dual<2>::outer(mark.slope, (mark.slope - slope) / ridge); };
        return {high.value + ridge * metal::log(total), slope, weights.x * bend(high) + weights.y * bend(low), high.variance, high.slope_covariance};
    };
    return ridge > 0.0F && low.value > 0.0F ? rounded() : high;
}

inline auto material_marks::landed(const Surface_location at, const float lay) const -> Impression {
    constexpr float4 levels(0.0694318442F, 0.330009478F, 0.669990522F, 0.930568156F);
    constexpr float4 weights(0.173927423F, 0.326072577F, 0.326072577F, 0.173927423F);

    enum Stream : uint { crowd = 64U, lean = 65U };

    const auto pressed = [&] {
        const uint crowds = branch(seed, crowd);
        const uint leans = branch(seed, lean);
        const float narrowing = metal::exp2(stretch);
        const float ceiling = clustering.ceiling();
        const float steep = 2.0F * metal::abs(depth) / narrowing;
        const Dual<2> content = clustering.content(at, crowds);
        const float4 clear = 1.0F - metal::powr(levels, float4(1.0F / easing));

        const float flatness = 1.0F / (narrowing * narrowing);
        const float power = 2.0F * depth * depth * easing / (2.0F * easing - 1.0F) * (1.0F - spread + spread * spread / 3.0F);
        const float order = (1.0F - flatness) * safe_div(metal::sin(2.0F * turn), 2.0F * turn, 1.0F);
        const float2 heading = bearing(lay);
        const Dual<2> lengthwise = plane_axis(at, heading);
        const Dual<2> crosswise = plane_axis(at, float2(-heading.y, heading.x));

        const auto one = [&](const Impression before, const Boolean_element<2> mark) -> Impression {
            const float2 middle = at.point.xy - mark.local.value() * mark.radius;
            const auto lying = [&] {
                const float drawn = gathered_draw(mark.draw.w, middle, float3(clustering.reach).xy, clustering.likeness, float2(0.0F), leans);
                const auto local = rotation(-lay - turn * (2.0F * drawn - 1.0F)) * mark.local;
                return squared(local[0]) + squared(local[1]) * (narrowing * narrowing);
            };
            const Dual<2> inside = 1.0F - (narrowing > 1.0F ? lying() : length_squared(mark.local));
            const auto sunk = [&] {
                const float deep = steep * mark.radius * (1.0F - spread * mark.draw.y);
                return Impression{deepest(before.rise, powr(max(inside, 0.0F), easing) * deep, ridge), max(before.pressed, coverage(-inside))};
            };
            return inside.value > 0.0F && mark.draw.z < clustering.accepted(float3(middle, at.point.z), 2.0F * mark.radius, crowds) ? sunk() : before;
        };
        const auto settled = [&](const Impression before, const Impression drawn, const Boolean_level level) -> Impression {
            const Dual<2> load = content * (level.share / (narrowing * ceiling));
            const float4 missed = metal::exp(-load.value * clear);
            const float passed = metal::exp(-load.value);
            const Dual<2> filled = load.mapped(metal::dot(weights, 1.0F - missed), metal::dot(weights, clear * missed), -metal::dot(weights, clear * clear * missed));
            const Dual<2> cover = load.mapped(-expm1(-load.value, passed), passed, -passed);
            const float second = 2.0F * metal::dot(weights * levels, 1.0F - missed);
            const float deep = steep * level.radius * (1.0F - 0.5F * spread);
            const float unseen = 1.0F - level.seen;
            const Dual<2> room = max(1.0F - before.rise * safe_div(1.0F, deep), 0.0F);
            const Dual<2> scatter(0.0F, float2(0.0F), metal::float2x2(0.0F), metal::max(second - filled.value * filled.value, 0.0F) * deep * deep * level.hidden());
            const float hidden_power = power * cover.value * level.hidden();
            const Dual<2> slopes = hidden(lengthwise, hidden_power * (1.0F + flatness - order)) + hidden(crosswise, hidden_power * (1.0F + flatness + order));
            const Dual<2> area = drawn.pressed * level.seen + cover * unseen;
            return {deepest(before.rise, drawn.rise * level.seen, ridge) + room * filled * (deep * unseen) + scatter + slopes, before.pressed + (1.0F - before.pressed) * area};
        };
        const Boolean_model law{.share = share * narrowing * ceiling, .size = size, .least = least, .falloff = abundance, .levels = metal::min(halvings, uint(material_mark_halvings)) + 1U};
        const Impression all = boolean_fold<2>(law, at, seed, Impression{}, one, settled);
        return Impression{depth > 0.0F ? -all.rise : all.rise, all.pressed};
    };
    return active() ? pressed() : Impression{};
}

inline auto material_marks::operator()(const Surface_state held) const -> Surface_state { return held.raised(landed(held.site).rise); }

static inline auto landed(const material_marks_rows causes, const Surface_location at, const float lay = 0.0F) -> Impression {
    return fold(Steps<material_mark_causes>(causes.count), Impression{}, [&](const uint index, const Impression before) {
        const material_marks cause = causes.first[index];
        const Impression next = cause.landed(at, lay);
        return Impression{before.rise + next.rise, before.pressed + (1.0F - before.pressed) * next.pressed};
    });
}

#endif
