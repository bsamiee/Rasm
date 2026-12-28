#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <numbers>
#include <numeric>
#include <ranges>
#include <type_traits>
#include <utility>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/random/distributions.h"

#pragma clang assume_nonnull begin

namespace graphics::effects {

// --- [TYPES] ---------------------------------------------------------------------------

struct Largest_element {
    float size;
    float gain;
};

struct Largest_elements {
    std::array<Largest_element, metal_scatter_levels> levels;

    auto widest() const -> float { return std::ranges::max(levels | std::views::transform(&Largest_element::size)); }
};

struct Element_seen {
    float size;
    float gain;
    float scale;
    float cell;
    std::uint32_t level;
};

struct Element_reach {
    float radius;
    float swept;
};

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

template <typename Reach>
concept Reaches = std::is_invocable_r_v<Element_reach, const Reach&, const Element_seen&>;

template <typename Count>
concept Counts_visits = std::is_invocable_r_v<Visits, const Count&, const metal_population_parameters&>;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SEARCH]

auto halved(double low, double high, std::uint32_t times, const std::predicate<double> auto& short_of) -> double {
    return std::ranges::fold_left(std::views::indices(times), std::pair{low, high}, [&](const std::pair<double, double>& held, std::uint32_t) {
        const auto middle = std::midpoint(held.first, held.second);
        return short_of(middle) ? std::pair{middle, held.second} : std::pair{held.first, middle};
    }).second;
}

// --- [LAWS]

inline auto log_gamma(double shape) -> double {
    constexpr auto lift = 8;
    const auto lifted = shape + lift;
    const auto rising = std::ranges::fold_left(std::views::indices(lift), 1.0, [shape](double product, int step) { return product * (shape + step); });
    return ((lifted - 0.5) * std::log(lifted)) - lifted + (0.5 * std::log(2.0 * std::numbers::pi)) + (1.0 / (12.0 * lifted)) - (1.0 / (360.0 * lifted * lifted * lifted)) - std::log(rising);
}

inline auto gamma_above(double shape, double value) -> double {
    const auto mass = [&] { return std::exp((shape * std::log(value)) - value - log_gamma(shape)); };
    const auto series = [&] {
        const auto terms = 64 + static_cast<int>(8.0 * std::min(std::sqrt(value), 1.0e4));
        return std::ranges::fold_left(std::views::indices(terms), 1.0, [&](double held, int index) { return 1.0 + (held * value / (shape + (terms - index))); });
    };
    const auto fraction = [&] {
        constexpr auto depth = 64;
        const auto first = value + 1.0 - shape;
        return std::ranges::fold_left(std::views::indices(depth), first + (2.0 * depth), [&](double held, int index) {
            const auto order = static_cast<double>(depth - index);
            return first + (2.0 * (order - 1.0)) + (order * (shape - order) / held);
        });
    };
    return value <= 0.0 ? 1.0 : value < shape + 1.0 ? 1.0 - (mass() * series() / shape) : mass() / fraction();
}

inline auto survival(const metal_distribution_parameters& law, double value) -> double {
    const auto location = double{law.location};
    const auto spread = double{law.spread};
    const auto least = double{law.least};
    const auto most = double{law.most};
    const auto positive = std::max(value, 0.0);
    const auto above = [](double standard) static { return 0.5 * std::erfc(standard / std::numbers::sqrt2); };
    switch (law.law) {
    case metal_distribution_code_fixed:
    case metal_distribution_code_tabulated:
        return 1.0;
    case metal_distribution_code_uniform:
        return (most - value) / (most - least);
    case metal_distribution_code_normal:
        return above((value - location) / spread);
    case metal_distribution_code_log_normal:
        return above(std::log(positive / location) / spread);
    case metal_distribution_code_power: {
        const auto span = std::log(most / least);
        const auto raised = std::pow(positive / (spread > 0.0 ? least : most), -spread);
        return std::abs(spread * span) < 1.0e-6 ? std::log(most / positive) / span : spread > 0.0 ? raised : 1.0 - raised;
    }
    case metal_distribution_code_gamma:
        return gamma_above(spread, positive / location);
    case metal_distribution_code_poisson:
        return positive > 0.0 ? 1.0 - gamma_above(std::ceil(positive), location) : 1.0;
    case metal_distribution_code_marshall_palmer:
        return std::exp(-positive / double{metal_distribution_drop_scale(law)});
    case metal_distribution_code_weibull:
        return std::exp(-std::pow(positive / location, spread));
    }
}

inline auto largest(const metal_distribution_parameters& law, double rank) -> float {
    constexpr auto rarest = 0x1p-64;
    constexpr auto times = 200U;
    const auto high = std::min(double{law.most}, scheduling::greatest_finite);
    const auto drawn = [&] {
        const auto wanted = std::lerp(std::max(survival(law, high), rarest), std::max(survival(law, double{law.least}), rarest), rank);
        return static_cast<float>(halved(std::max(double{law.least}, 0.0), high, times, [&](double value) { return survival(law, value) > wanted; }));
    };
    const bool ended = law.law == metal_distribution_code_tabulated || (rank <= 0.0 && std::isfinite(law.most));
    return law.law == metal_distribution_code_fixed ? 1.0F : ended ? law.most : drawn();
}

inline auto smallest(const metal_distribution_parameters& law) -> float { return law.law == metal_distribution_code_fixed ? 1.0F : law.least; }

// --- [ELEMENTS]

inline auto largest_elements(const metal_scatter_parameters& scatter) -> Largest_elements {
    const auto levels = std::clamp(scatter.levels, 1U, std::uint32_t{metal_scatter_levels});
    const auto rarest = std::exp2(-2.0 * levels);
    const auto flown = scatter.flying != 0U ? 1.0 : 0.0;
    const auto tail = [rarest](double depth) { return std::clamp((std::exp2(-2.0 * depth) - rarest) / (1.0 - rarest), 0.0, 1.0); };
    const auto drawn = [&](const metal_distribution_parameters& law, float correlation, double depth) {
        return largest(law, correlation >= 1.0F ? tail(depth + 1.0 + flown) : correlation <= -1.0F ? 1.0 - tail(depth - flown) : 0.0);
    };
    const auto ending = [&](std::uint32_t level) {
        return Largest_element{
            .size = std::max(scatter.size, 0.0F) * std::exp2(std::abs(scatter.variation.x)) * drawn(scatter.size_spread, scatter.ranks.x, level),
            .gain = std::max(scatter.gain, 0.0F) * std::exp2(std::abs(scatter.variation.y)) * drawn(scatter.gain_spread, scatter.ranks.y, level)
        };
    };
    Largest_elements found{};
    std::ranges::transform(std::views::indices(levels), found.levels.begin(), ending);
    return found;
}

// --- [VISITS]

inline auto stands(const metal_scatter_parameters& scatter) -> bool { return scatter.levels > 0U && scatter.spacing > 0.0F && scatter.density > 0.0F; }

inline auto strayed(const metal_scatter_parameters& scatter) -> float {
    return std::abs(scatter.attraction) + scatter.wander + (scatter.lifetime > 0.0F ? scatter.launch + std::hypot(scatter.fall.x, scatter.fall.y) : 0.0F);
}

inline auto places(const metal_scatter_parameters& scatter, float radius, float swept = 0.0F) -> float {
    const auto jitter = scatter.sites.handle != 0U ? 2.0F : 1.0F - std::clamp(scatter.separation / scatter.spacing, 0.0F, 1.0F);
    const auto along = std::floor((2.0F * radius) + swept + jitter) + 1.0F;
    const auto across = std::floor((2.0F * std::numbers::sqrt2_v<float> * radius) + (2.0F * jitter) + 2.0F);
    return along * (swept > 0.0F ? std::min(along, across) : along);
}

auto visited(const metal_population_parameters& population, const Largest_elements& ends, const Reaches auto& reach, float crowd) -> Visits {
    const auto& [elements, clusters, shape] = population;
    const auto levels = std::min(elements.levels, std::uint32_t{metal_scatter_levels});
    const auto layers = std::clamp(elements.layers, 1U, std::uint32_t{metal_scatter_layers});
    const auto flown = elements.flying != 0U ? 1U : 0U;
    const auto stray = strayed(elements);
    const auto faded = elements.density > elements.fade ? elements.density - (0.5F * elements.fade) : 0.5F * elements.density * elements.density / elements.fade;
    const auto present = faded * (elements.lifetime > 0.0F ? 2.0F * std::numbers::inv_pi_v<float> : 1.0F);
    const auto shown = [&](std::uint32_t level, float scale, float cell) {
        const auto [size, gain] = ends.levels[level];
        const auto [radius, swept] = reach(Element_seen{.size = size * scale, .gain = gain, .scale = scale, .cell = cell, .level = level});
        return Element_reach{.radius = radius + (scale * stray), .swept = swept};
    };
    const auto spread = [&](float held, std::uint32_t stratum) {
        const auto step = stratum % (levels + flown);
        const auto scale = std::pow(elements.recession, -static_cast<float>(stratum / (levels + flown)));
        const auto cell = elements.spacing * scale * std::exp2(static_cast<float>(step) - static_cast<float>(flown));
        const auto [radius, swept] = shown(step > flown ? step - flown : 0U, scale, cell);
        return held + 2.0F + (present < crowd * cell * cell ? places(elements, radius / cell, swept / cell) : 0.0F);
    };

    // --- [CLUSTERS]

    const auto widest = clusters.size * largest(clusters.size_spread, 0.0) * std::exp2(std::abs(clusters.variation.x));
    const auto narrowest = clusters.size * smallest(clusters.size_spread) * std::exp2(-std::abs(clusters.variation.x));
    const auto most = clusters.gain * largest(clusters.gain_spread, 0.0) * std::exp2(std::abs(clusters.variation.y));
    const auto fewest = clusters.gain * smallest(clusters.gain_spread) * std::exp2(-std::abs(clusters.variation.y));
    const auto knots = shape.knots > 0.0F ? std::min(shape.knot_count, std::uint32_t{metal_cluster_knots}) : 0U;
    const auto core = std::max(shape.core, std::sqrt(std::numeric_limits<float>::epsilon()));
    const auto kept =
        0.5F * (metal_cluster_grown(core, shape.falloff, 1.0F - (0.5F * shape.edge)) + metal_cluster_grown(core, shape.falloff, 1.0F - shape.edge)) / metal_cluster_grown(core, shape.falloff, 1.0F);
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
            const auto whole = metal_cluster_grown(center, shape.falloff, 1.0F);
            const auto wide = center * extent * widest;
            const auto crowds = present * fewest / (crowd * filled * whole * wide * wide);
            const auto averaged = crowds > 1.0F ? center * std::sqrt(std::pow(crowds, 1.0F / shape.falloff) - 1.0F) : 0.0F;
            const auto open = std::min(averaged, 1.0F - shape.edge);
            const auto [radius, swept] = shown(level, scale, std::sqrt(kept * filled * whole / fewest) * (1.0F - shape.flattening) * wide);
            const auto near = (radius + swept) / (extent * (1.0F - shape.flattening) * narrowest);
            const auto inner = open > 1.5F * near ? open - near : 0.5F * near;
            const auto inside = metal_cluster_grown(center, shape.falloff, inner) / whole;
            const auto width = near * std::sqrt(std::min(inside, 1.0F)) / inner;
            const auto cells = std::sqrt(most / (kept * filled));
            return held + ((knotted ? static_cast<float>(knots) : 1.0F) * (2.0F + places(elements, (width < 1.0F ? width : 1.0F) * cells)));
        });
    };
    const auto margin = std::ranges::fold_left(std::views::indices(levels), 0.0F, [&](float held, std::uint32_t level) {
        const auto [radius, swept] = shown(level, 1.0F, elements.spacing * std::exp2(static_cast<float>(level)));
        return std::max(held, radius + swept);
    });
    const auto clustered = [&](const Visits& held, std::uint32_t stratum) {
        const auto scale = std::pow(clusters.recession, -static_cast<float>(stratum / clusters.levels));
        const auto cell = clusters.spacing * scale * std::exp2(static_cast<float>(stratum % clusters.levels));
        const auto found = places(clusters, ((scale * (strayed(clusters) + ((knots > 0U ? 1.0F + shape.knot_radius : 1.0F) * widest))) + margin) / cell);
        return Visits{.elements = held.elements, .clusters = held.clusters + 1.0F + found, .members = held.members + (found * gathered(scale))};
    };
    const Visits alone{.elements = stands(elements) ? std::ranges::fold_left(std::views::indices((levels + flown) * layers), 0.0F, spread) : 0.0F, .clusters = 0.0F, .members = 0.0F};
    const auto groups = stands(elements) && stands(clusters) ? clusters.levels * std::max(clusters.layers, 1U) : 0U;
    return std::ranges::fold_left(std::views::indices(groups), alone, clustered);
}

// --- [REFUSALS]

auto passing(const std::predicate<double> auto& passes) -> double {
    constexpr auto farthest = 32.0;
    constexpr auto times = 40U;
    return std::exp2(halved(0.0, farthest, times, [&](double steps) { return !passes(std::exp2(steps)); }));
}

auto within_visits(const metal_population_parameters& population, float most, const Population_controls& controls, const Counts_visits auto& count) -> std::expected<void, scheduling_refusal> {
    const auto found = count(population);
    const auto factor = [&](float Visits::* part, const auto& changed) {
        const auto counted = [&](double times) {
            auto asked = population;
            changed(asked, static_cast<float>(times));
            return count(asked);
        };
        const bool enough = counted(0x1p32).whole() <= most;
        return passing([&](double times) {
            const auto held = counted(times);
            return enough ? held.whole() <= most : held.*part <= most / 3.0F;
        });
    };
    const auto spaced = [&](scheduling::Control_name control, metal_scatter_parameters metal_population_parameters::* scatter, float Visits::* part) {
        const auto spacing = double{(population.*scatter).spacing};
        return scheduling::within(
            control, spacing, spacing * factor(part, [scatter](metal_population_parameters& asked, float times) { (asked.*scatter).spacing *= times; }), scheduling::greatest_finite);
    };
    const auto refused = [&] {
        const auto gain = double{population.clusters.gain};
        return found.members >= std::max(found.elements, found.clusters)
                   ? scheduling::within(controls.members, gain, 0.0, gain / factor(&Visits::members, [](metal_population_parameters& asked, float times) static { asked.clusters.gain /= times; }))
               : found.clusters > found.elements ? spaced(controls.clusters, &metal_population_parameters::clusters, &Visits::clusters)
                                                 : spaced(controls.elements, &metal_population_parameters::elements, &Visits::elements);
    };
    return found.whole() <= most ? std::expected<void, scheduling_refusal>{} : refused();
}

inline auto answered(const std::expected<void, scheduling_refusal>& found, scheduling_refusal* _Nullable refusal) noexcept -> bool {
    std::ranges::fill(data::outcomes::borrowed(refusal, found ? 0UZ : 1UZ), found ? scheduling_refusal{} : found.error());
    return found.has_value();
}

}

#pragma clang assume_nonnull end
