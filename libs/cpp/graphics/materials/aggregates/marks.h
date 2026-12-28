#pragma once

#include "clustering.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/impressions.h"
#include "graphics/shading/parameter.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/filtered.h"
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
    float nesting PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Share of the depth of longer ones that shorter ones inside them add to, 0 where the deepest alone shows and 1 for shot that strikes the floor of each");
    uint32_t halvings PARAMETER(parameter_unit_one, 0, material_mark_halvings, "Halvings from the longest grade to the shortest");
    uint32_t seed SEED("Draw of the marks");
    uint32_t reserved;
    STAGE
#ifdef __METAL_VERSION__
    auto active() const -> bool { return share * size > 0.0F; }

    auto landed(const Surface_location at, const float lay = 0.0F) const -> Impression;

    template <typename Rich>
    auto landed(const Surface_location at, const float lay, const Rich rich, const float richest) const -> Impression;

private:
    static auto deepest(const Dual<2> first, const Dual<2> second, const float ridge) -> Dual<2>;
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

    auto averaged(const float x, const Blur blur) const -> Response<float> {
        const auto smooth = [&] {
            const float height = metal::powr(x, easing);
            const float rate = easing * height / x;
            const float bend = (easing - 1.0F) * rate / x;
            const float spread = blur.variance();
            return Response<float>{height + 0.5F * spread * bend, rate, bend, spread * rate * rate, spread * bend * bend};
        };
        return x > 3.0F * blur.width ? smooth() : Profile<Mark_section>{*this}.averaged(x, blur);
    }
};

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

template <typename Rich>
inline auto material_marks::landed(const Surface_location at, const float lay, const Rich rich, const float richest) const -> Impression {
    constexpr float4 levels(0.0694318442F, 0.330009478F, 0.669990522F, 0.930568156F);
    constexpr float4 weights(0.173927423F, 0.326072577F, 0.326072577F, 0.173927423F);
    constexpr float window = 0.6F;
    constexpr uint visits = (uint(material_mark_halvings) + 1U) * boolean_layer_visits;

    enum Stream : uint { crowd = 64U, lean = 65U };

    struct Buried {
        Impression all;
        float shown;
        float scatter;
    };

    const auto pressed = [&] {
        const uint crowds = branch(seed, crowd);
        const uint leans = branch(seed, lean);
        const Place<2, 2, true> pixel{.pixel = metal::float2x2(1.0F)};
        const float narrowing = metal::exp2(stretch);
        const float ceiling = clustering.ceiling() * richest;
        const Crowd around = clustering.crowd(at, crowds).enriched(rich(at));
        const Boolean_model law{.share = share * narrowing * ceiling, .size = size, .least = least, .falloff = abundance, .levels = metal::min(halvings, uint(material_mark_halvings)) + 1U};
        const float drawable = float(boolean_members) * Boolean_model::disc * law.moments().x;
        const float steep = 2.0F * metal::abs(depth) / narrowing;

        const float flatness = 1.0F / (narrowing * narrowing);
        const float power = 2.0F * depth * depth * easing / (2.0F * easing - 1.0F) * (1.0F - spread + spread * spread / 3.0F);
        const float order = (1.0F - flatness) * safe_div(metal::sin(2.0F * turn), 2.0F * turn, 1.0F);
        const float2 heading = bearing(lay);
        const Dual<2> lengthwise = plane_axis(at, heading);
        const Dual<2> crosswise = plane_axis(at, float2(-heading.y, heading.x));

        const auto one = [&](const Impression before, const Boolean_element<2> mark) -> Impression {
            const float3 middle(at.point.xy - mark.local.value() * mark.radius, at.point.z);
            const auto lying = [&] {
                const float drawn = gathered_draw(mark.draw.w, middle.xy, float3(clustering.reach).xy, clustering.likeness, float2(0.0F), leans);
                const auto local = rotation(-lay - turn * (2.0F * drawn - 1.0F)) * mark.local;
                return squared(local[0]) + squared(local[1]) * (narrowing * narrowing);
            };
            const Dual<2> inside = 1.0F - (narrowing > 1.0F ? lying() : length_squared(mark.local));
            const auto sunk = [&] {
                const float deep = steep * mark.radius * (1.0F - spread * mark.draw.y);
                const Dual<2> level = inside + (inside.curvature[0][0] + inside.curvature[1][1]) / 24.0F;
                return Impression{deepest(before.rise, pixel.averaged(Mark_section{easing}, level) * deep, ridge), max(before.pressed, coverage(-inside))};
            };
            const auto accepted = [&] { return clustering.accepted(middle, 2.0F * mark.radius, crowds) * rich(Surface_location{middle, float3(0.0F), float3(0.0F)}).value / richest; };
            return inside.value > -window * metal::length(inside.slope) && mark.draw.z < accepted() ? sunk() : before;
        };
        const auto settled = [&](const thread Impression& before, const thread Impression& drawn, const Boolean_level level) -> Impression {
            const float kept = metal::min(safe_div(drawable, level.share, 1.0F), 1.0F);
            const float landing = level.share / (narrowing * ceiling);
            const float deep = steep * level.radius * (1.0F - 0.5F * spread);
            const Dual<2> known = before.rise.without_unresolved_variance();
            const Dual<2> floor = known * (1.0F - nesting);
            const auto buried = [&](const thread Impression& held, const float count) -> Buried {
                const auto bare = [&](const auto height) { return 1.0F - metal::powr(height, decltype(height)(1.0F / easing)); };
                const float start = metal::saturate(safe_div(held.rise.value, deep));
                const float4 shares = weights * (1.0F - start);
                const auto deeper = around.missed(count * bare(metal::mix(float4(start), float4(1.0F), levels)));
                const auto any = around.missed(count);
                const float shown = 1.0F - around.missed(count * bare(start)).none;
                const float mean = metal::dot(shares, 1.0F - deeper.none);
                const float second = 2.0F * (1.0F - start) * metal::dot(shares * levels, 1.0F - deeper.none);
                const auto followed = [&](const float value, const float rate) { return around.content.mapped(value, safe_div(rate, around.content.value)); };
                const Dual<2> further = followed(mean, metal::dot(shares, deeper.rate)) * deep + held.rise.without_unresolved_variance().mapped(0.0F, -shown);
                return {{held.rise + further, held.pressed + (1.0F - held.pressed) * followed(1.0F - any.none, any.rate)}, shown, metal::max(second - mean * mean, 0.0F) * deep * deep};
            };
            const Impression near{deepest(floor, drawn.rise, ridge), before.pressed + (1.0F - before.pressed) * drawn.pressed};
            const Impression resolved = kept < 1.0F ? buried(near, landing * (1.0F - kept)).all : near;
            const float lost = 1.0F - kept * level.seen * level.seen;
            const auto faded = [&]() -> Impression {
                const Buried far = buried(Impression{floor, before.pressed}, landing);
                const float hidden_power = power * far.shown * lost;
                const Dual<2> scatter(0.0F, float2(0.0F), metal::float2x2(0.0F), far.scatter * lost);
                const Dual<2> slopes = hidden(lengthwise, hidden_power * (1.0F + flatness - order)) + hidden(crosswise, hidden_power * (1.0F + flatness + order));
                const float unseen = 1.0F - level.seen;
                return {resolved.rise * level.seen + far.all.rise * unseen + scatter + slopes, resolved.pressed * level.seen + far.all.pressed * unseen};
            };
            const Impression all = lost > 0.0F ? faded() : resolved;
            const Dual<2> earlier(0.0F, float2(0.0F), metal::float2x2(0.0F), before.rise.variance, before.rise.slope_covariance);
            return {known * nesting + all.rise + earlier, all.pressed};
        };
        const Impression all = boolean_fold<2, visits>(law, at, seed, Impression{}, one, settled);
        return Impression{depth > 0.0F ? -all.rise : all.rise, all.pressed};
    };
    return active() ? pressed() : Impression{};
}

inline auto material_marks::landed(const Surface_location at, const float lay) const -> Impression {
    return landed(at, lay, [](const Surface_location) { return Dual<2>(1.0F); }, 1.0F);
}

[[gnu::always_inline]] inline auto material_marks::operator()(const Surface_state held) const -> Surface_state { return held.raised(landed(held.site).rise); }

static inline auto landed(const material_marks_rows causes, const Surface_location at, const float lay = 0.0F) -> Impression {
    return fold(Steps<field_rows_limit>(causes.count), Impression{}, [&](const uint index, const Impression before) {
        const material_marks cause = causes.first[index];
        return before.joined(cause.landed(at, lay), cause.ridge);
    });
}

#endif
