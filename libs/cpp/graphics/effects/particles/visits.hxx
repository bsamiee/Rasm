#pragma once

#include <algorithm>
#include <cmath>
#include <concepts>
#include <cstdint>
#include <expected>
#include <limits>
#include <numbers>
#include <ranges>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/fields/visits.hxx"
#include "populations.h"

#pragma clang assume_nonnull begin

namespace graphics::effects {

// --- [TYPES] ---------------------------------------------------------------------------

struct Visits {
    float elements;
    float clusters;
    float members;

    auto whole() const -> float { return elements + clusters + members; }
};

struct Population_controls {
    scheduling::Control_name elements;
    scheduling::Control_name clusters;
    scheduling::Control_name members;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VISITS]

auto visited(const effect_population_scatter& population, const graphics::shading::Largest_elements& ends, const graphics::shading::Reaches auto& reach, float crowd) -> Visits {
    const auto& [elements, clusters, shape] = population;
    const graphics::shading::Walk walk{.scatter = elements, .ends = ends, .reach = reach, .crowd = crowd};
    const auto levels = walk.levels();
    const auto present = walk.present();

    // --- [CLUSTERS]

    const auto widest = clusters.size * graphics::shading::largest(clusters.size_spread, 0.0) * std::exp2(std::abs(clusters.variation.x));
    const auto narrowest = clusters.size * graphics::shading::smallest(clusters.size_spread) * std::exp2(-std::abs(clusters.variation.x));
    const auto most = clusters.gain * graphics::shading::largest(clusters.gain_spread, 0.0) * std::exp2(std::abs(clusters.variation.y));
    const auto fewest = clusters.gain * graphics::shading::smallest(clusters.gain_spread) * std::exp2(-std::abs(clusters.variation.y));
    const auto knots = shape.knots > 0.0F ? std::min(shape.knot_count, std::uint32_t{effect_cluster_knots}) : 0U;
    const auto core = std::max(shape.core, std::sqrt(std::numeric_limits<float>::epsilon()));
    const auto kept =
        0.5F * (effect_cluster_grown(core, shape.falloff, 1.0F - (0.5F * shape.edge)) + effect_cluster_grown(core, shape.falloff, 1.0F - shape.edge)) / effect_cluster_grown(core, shape.falloff, 1.0F);
    const auto strata = elements.density * (4.0F - std::exp2(2.0F - (2.0F * static_cast<float>(levels)))) / 3.0F;
    const auto gathered = [&](float scale) {
        return std::ranges::fold_left(std::views::indices((knots > 0U ? 2U : 1U) * levels), 0.0F, [&](float held, std::uint32_t part) {
            const bool knotted = part >= levels;
            const auto level = part % levels;
            const auto depth = static_cast<float>(level);
            const auto share = knotted ? shape.knots / static_cast<float>(knots) : knots > 0U ? 1.0F - shape.knots : 1.0F;
            const auto extent = scale * (knotted ? shape.knot_radius : 1.0F);
            const auto filled = std::numbers::pi_v<float> * strata * std::exp2(2.0F * depth) / share;
            const auto center = std::max(core * std::exp2(-shape.segregation * depth), std::sqrt(std::numeric_limits<float>::min()));
            const auto whole = effect_cluster_grown(center, shape.falloff, 1.0F);
            const auto wide = center * extent * widest;
            const auto crowds = present * fewest / (crowd * filled * whole * wide * wide);
            const auto averaged = crowds > 1.0F ? center * std::sqrt(std::pow(crowds, 1.0F / shape.falloff) - 1.0F) : 0.0F;
            const auto open = std::min(averaged, 1.0F - shape.edge);
            const auto [radius, swept] = walk.shown(level, scale, std::sqrt(kept * filled * whole / fewest) * (1.0F - shape.flattening) * wide);
            const auto near = (radius + swept) / (extent * (1.0F - shape.flattening) * narrowest);
            const auto inner = open > 1.5F * near ? open - near : 0.5F * near;
            const auto inside = effect_cluster_grown(center, shape.falloff, inner) / whole;
            const auto width = near * std::sqrt(std::min(inside, 1.0F)) / inner;
            const auto cells = std::sqrt(most / (kept * filled));
            return held + ((knotted ? static_cast<float>(knots) : 1.0F) * (walk.opening() + graphics::shading::places(elements, (width < 1.0F ? width : 1.0F) * cells)));
        });
    };
    const auto margin = std::ranges::fold_left(std::views::indices(levels), 0.0F, [&](float held, std::uint32_t level) {
        const auto [radius, swept] = walk.shown(level, 1.0F, elements.spacing * std::exp2(static_cast<float>(level)));
        return std::max(held, radius + swept);
    });
    const auto clustered = [&](const Visits& held, std::uint32_t stratum) {
        const auto behind = stratum / clusters.levels;
        const auto scale = std::pow(clusters.recession, -static_cast<float>(behind));
        const auto cell = clusters.spacing * scale * std::exp2(static_cast<float>(stratum % clusters.levels));
        const auto found = graphics::shading::places(clusters, ((scale * (graphics::shading::strayed(clusters) + ((knots > 0U ? 1.0F + shape.knot_radius : 1.0F) * widest))) + margin) / cell);
        return Visits{.elements = held.elements, .clusters = held.clusters + 1.0F + found, .members = held.members + (found * gathered(scale))};
    };
    const Visits alone{.elements = walk.visits(), .clusters = 0.0F, .members = 0.0F};
    const auto groups = graphics::shading::stands(elements) && graphics::shading::stands(clusters) ? clusters.levels * std::max(clusters.layers, 1U) : 0U;
    return std::ranges::fold_left(std::views::indices(groups), alone, clustered);
}

// --- [REFUSALS]

auto within_visits(const effect_population_scatter& population, float most, const Population_controls& controls, const std::invocable<const effect_population_scatter&> auto& count)
    -> std::expected<void, scheduling_refusal> {
    const auto found = count(population);
    const auto factor = [&](float Visits::* part, const auto& changed) {
        const auto counted = [&](double times) {
            auto asked = population;
            changed(asked, static_cast<float>(times));
            return count(asked);
        };
        const bool enough = counted(0x1p32).whole() <= most;
        return graphics::shading::passing([&](double times) {
            const auto held = counted(times);
            return enough ? held.whole() <= most : held.*part <= most / 3.0F;
        });
    };
    const auto spaced = [&](scheduling::Control_name control, shading_scatter_settings effect_population_scatter::* scatter, float Visits::* part) {
        const auto spacing = double{(population.*scatter).spacing};
        return scheduling::within(
            control, spacing, spacing * factor(part, [scatter](effect_population_scatter& asked, float times) { (asked.*scatter).spacing *= times; }), scheduling::greatest_finite);
    };
    const auto refused = [&] {
        const auto gain = double{population.clusters.gain};
        return found.members >= std::max(found.elements, found.clusters)
                   ? scheduling::within(controls.members, gain, 0.0, gain / factor(&Visits::members, [](effect_population_scatter& asked, float times) static { asked.clusters.gain /= times; }))
               : found.clusters > found.elements ? spaced(controls.clusters, &effect_population_scatter::clusters, &Visits::clusters)
                                                 : spaced(controls.elements, &effect_population_scatter::elements, &Visits::elements);
    };
    return found.whole() <= most ? std::expected<void, scheduling_refusal>{} : refused();
}

}

#pragma clang assume_nonnull end
