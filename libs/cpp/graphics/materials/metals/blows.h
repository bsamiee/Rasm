#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/tool_marks.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_blow_grades = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_blows {
    float share PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Area under dents over the area struck, past 1 where they land on each other and 0 for none") USUAL(0.01F, 4.0F);
    float size PARAMETER(parameter_unit_meter, 0.00001F, 1.0F, "Length of the largest dent") USUAL(0.0001F, 0.03F);
    float least PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Smallest dent of a grade over its largest");
    float slope PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Steepest slope of a dent's wall, its depth being a quarter of that over its width, negative raising grains") USUAL(0.03F, 0.6F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that slope that differs from dent to dent");
    float softness PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Height over which the ridge between dents rounds off") USUAL(0.000001F, 0.00005F);
    float stretch PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Halvings of a dent's width against its length, 0 for a round one, as angular grit and a cross peen strike") USUAL(0.0F, 1.5F);
    float turn PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Farthest a long dent turns from the lay, every direction being equal at a quarter turn");
    float abundance PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Area under dents of the next grade, half as wide, over that of this one");
    float clustering PARAMETER(parameter_unit_one,
        0.0F,
        4.0F,
        "How far dents gather in clusters, as the fall of the logarithm of their number from a crowded place, which keeps the share above, to an average one, 0 striking evenly") USUAL(0.0F, 2.5F);
    float cluster PARAMETER(parameter_unit_meter, 0.00001F, 10.0F, "Distance between crowded places") USUAL(0.005F, 0.1F);
    uint32_t grades PARAMETER(parameter_unit_one, 0, material_blow_grades, "Halvings of the size");
#ifdef __METAL_VERSION__
    auto active() const -> bool { return grades > 0U && share > 0.0F && slope != 0.0F; }

    auto narrowing() const -> float { return metal::exp2(stretch); }

    auto depth() const -> float { return 0.25F * metal::abs(slope) * size / narrowing(); }

    auto crowding() const -> float;
#endif
} material_blows;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/noise.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_blows::crowding() const -> float {
    return clustering > 0.0F ? normal_survival(1.0F) + metal::exp(clustering * (0.5F * clustering - 1.0F)) * normal_survival(clustering - 1.0F) : 1.0F;
}

[[gnu::always_inline]] static inline auto struck(const material_blows blow, const Surface_location at, const uint field, const float angle = 0.0F) -> Tooled_relief {
    const float steepest = metal::abs(blow.slope);
    const float rate = safe_div(1.0F, blow.softness);
    const float narrowing = blow.narrowing();
    const auto joined = [&](const Dual<2> first, const Dual<2> second) {
        const bool deeper = second.value > first.value;
        const Dual<2> high = select(first, second, deeper);
        const Dual<2> low = select(second, first, deeper);
        const auto rounded = [&]() -> Dual<2> {
            const float2 scaled = metal::exp(float2(low.value - high.value, -high.value) * rate);
            const float total = 1.0F + (scaled.x - scaled.y);
            const float2 weights = float2(1.0F, scaled.x) / total;
            const float2 slope = weights.x * high.slope + weights.y * low.slope;
            const auto bend = [&](const Dual<2> dent) { return dent.curvature + Dual<2>::outer(dent.slope, (dent.slope - slope) * rate); };
            return {high.value + blow.softness * metal::log(total), slope, weights.x * bend(high) + weights.y * bend(low), high.variance};
        };
        return rate > 0.0F && low.value > 0.0F ? rounded() : high;
    };
    const auto landed = [&](const Boolean_element<2> dent) {
        const float2 middle = (at.point.xy - dent.local.value() * dent.radius) / blow.cluster;
        return dent.draw.z < metal::exp(blow.clustering * (gradient_noise<float4>(middle, branch(field, 64U)).w / noise_deviation - 1.0F));
    };
    const auto sunk = [&](const Tooled_relief before, const Boolean_element<2> dent) -> Tooled_relief {
        const auto lying = [&] {
            const auto local = rotation(-angle - blow.turn * (2.0F * dent.draw.w - 1.0F)) * dent.local;
            return squared(local[0]) + squared(local[1]) * (narrowing * narrowing);
        };
        const Dual<2> inside = 1.0F - (narrowing > 1.0F ? lying() : dot(dent.local, dent.local));
        const float deep = 0.5F * steepest * dent.radius / narrowing * (1.0F - blow.spread * dent.draw.y);
        return inside.value > 0.0F && (blow.clustering <= 0.0F || landed(dent)) ? Tooled_relief{joined(before.height, inside * deep), before.spread} : before;
    };
    const auto dented = [&]() -> Tooled_relief {
        const float crowding = blow.crowding();
        const float flatness = 1.0F / (narrowing * narrowing);
        const float power = 0.25F * steepest * steepest * (1.0F + flatness) * (1.0F - blow.spread + blow.spread * blow.spread / 3.0F);
        const float order = (1.0F - flatness) / (1.0F + flatness) * safe_div(metal::sin(2.0F * blow.turn), 2.0F * blow.turn, 1.0F);
        const float2 heading = bearing(angle);
        const float3 lie = 0.5F * (directional_spread(at.differential(float3(heading, 0.0F)), 1.0F - order) + directional_spread(at.differential(float3(-heading.y, heading.x, 0.0F)), 1.0F + order));
        const auto gathered = [&](const Tooled_relief before, const Tooled_relief drawn, const Boolean_level grade) -> Tooled_relief {
            const float cover = grade.share * crowding / narrowing;
            const float deep = 0.5F * steepest * grade.radius / narrowing * (1.0F - 0.5F * blow.spread);
            const float sinking = 1.0F - shading::survival_integral(cover);
            const float second = metal::max(1.0F - safe_div(2.0F * sinking, cover, 1.0F), 0.0F);
            const Dual<2> room = max(1.0F - before.height * safe_div(1.0F, deep), 0.0F);
            const Dual<2> unseen(0.0F, 0.0F, metal::float2x2(0.0F), metal::max(second - sinking * sinking, 0.0F) * deep * deep * grade.hidden());
            return {
                joined(before.height, drawn.height * grade.seen) + room * (deep * sinking * (1.0F - grade.seen)) + unseen,
                before.spread + lie * (power * shading::removed_share(cover) * grade.hidden())
            };
        };
        const Tooled_relief all = boolean_fold<2>(
            Boolean_model{.share = blow.share * narrowing, .size = blow.size, .least = blow.least, .falloff = blow.abundance, .levels = blow.grades}, at, field, Tooled_relief{}, sunk, gathered);
        return {blow.slope > 0.0F ? -all.height : all.height, all.spread};
    };
    return blow.active() ? dented() : Tooled_relief{};
}

#endif
