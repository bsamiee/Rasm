#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <limits>
#include <numbers>
#include <ranges>
#include <type_traits>

#include "graphics/shading/random/distributions.h"
#include "scatter.h"

namespace graphics::shading {

// --- [TYPES] ---------------------------------------------------------------------------

struct Largest_element {
    float size;
    float gain;
};

struct Largest_elements {
    std::array<Largest_element, shading_scatter_levels> levels;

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

template <typename Reach>
concept Reaches = std::is_invocable_r_v<Element_reach, const Reach&, const Element_seen&>;

// --- [OPERATIONS] ----------------------------------------------------------------------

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

inline auto survival(const shading_random_distribution& law, double value) -> double {
    const auto location = double{law.location};
    const auto spread = double{law.spread};
    const auto least = double{law.least};
    const auto most = double{law.most};
    const auto positive = std::max(value, 0.0);
    const auto above = [](double standard) static { return 0.5 * std::erfc(standard / std::numbers::sqrt2); };
    switch (law.law) {
    case shading_random_law_fixed:
    case shading_random_law_tabulated:
        return 1.0;
    case shading_random_law_uniform:
        return (most - value) / (most - least);
    case shading_random_law_normal:
        return above((value - location) / spread);
    case shading_random_law_log_normal:
        return above(std::log(positive / location) / spread);
    case shading_random_law_power: {
        const auto span = std::log(most / least);
        const auto raised = std::pow(positive / (spread > 0.0 ? least : most), -spread);
        return std::abs(spread * span) < 1.0e-6 ? std::log(most / positive) / span : spread > 0.0 ? raised : 1.0 - raised;
    }
    case shading_random_law_gamma:
        return gamma_above(spread, positive / location);
    case shading_random_law_poisson:
        return positive > 0.0 ? 1.0 - gamma_above(std::ceil(positive), location) : 1.0;
    case shading_random_law_marshall_palmer:
        return std::exp(-positive / double{shading_distribution_drop_scale(law)});
    case shading_random_law_weibull:
        return std::exp(-std::pow(positive / location, spread));
    }
}

inline auto largest(const shading_random_distribution& law, double rank) -> float {
    constexpr auto rarest = 0x1p-64;
    const auto high = std::min(law.most, std::numeric_limits<float>::max());
    const auto drawn = [&] {
        const auto wanted = std::lerp(std::max(survival(law, double{high}), rarest), std::max(survival(law, double{law.least}), rarest), rank);
        const auto first = std::bit_cast<std::uint32_t>(std::fmax(law.least, 0.0F));
        const auto values = std::views::iota(first, std::max(first, std::bit_cast<std::uint32_t>(high)));
        const auto found = std::ranges::partition_point(values, [&](std::uint32_t bits) { return survival(law, double{std::bit_cast<float>(bits)}) > wanted; });
        return std::bit_cast<float>(first + static_cast<std::uint32_t>(std::ranges::distance(values.begin(), found)));
    };
    const bool ended = law.law == shading_random_law_tabulated || (rank <= 0.0 && std::isfinite(law.most));
    return law.law == shading_random_law_fixed ? 1.0F : ended ? law.most : high > 0.0F ? drawn() : 0.0F;
}

inline auto smallest(const shading_random_distribution& law) -> float { return law.law == shading_random_law_fixed ? 1.0F : law.least; }

// --- [ELEMENTS]

inline auto largest_elements(const shading_scatter_settings& scatter) -> Largest_elements {
    const auto levels = std::clamp(scatter.levels, 1U, std::uint32_t{shading_scatter_levels});
    const auto rarest = std::exp2(-2.0 * levels);
    const auto flown = scatter.flying != 0U ? 1.0 : 0.0;
    const auto tail = [rarest](double depth) { return std::clamp((std::exp2(-2.0 * depth) - rarest) / (1.0 - rarest), 0.0, 1.0); };
    const auto drawn = [&](const shading_random_distribution& law, float correlation, double depth) {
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

inline auto stands(const shading_scatter_settings& scatter) -> bool { return scatter.levels > 0U && scatter.spacing > 0.0F && scatter.density > 0.0F; }

inline auto strayed(const shading_scatter_settings& scatter) -> float {
    return std::abs(scatter.attraction) + scatter.wander + (scatter.lifetime > 0.0F ? scatter.launch + std::hypot(scatter.fall.x, scatter.fall.y) : 0.0F);
}

inline auto jitter_of(const shading_scatter_settings& scatter) -> float { return scatter.sites.handle != 0U ? 2.0F : 1.0F - std::clamp(scatter.separation / scatter.spacing, 0.0F, 1.0F); }

inline auto places(const shading_scatter_settings& scatter, float radius, float swept = 0.0F) -> float {
    const auto jitter = jitter_of(scatter);
    const auto along = std::floor((2.0F * radius) + swept + jitter) + 1.0F;
    const auto across = std::floor((2.0F * std::numbers::sqrt2_v<float> * radius) + (2.0F * jitter) + 2.0F);
    return along * (swept > 0.0F ? std::min(along, across) : along);
}

// --- [WALKS]

struct Strata {
    std::uint32_t levels;
    std::uint32_t flying;
    std::uint32_t layers;
    float spacing;
    float recession;
    bool active;

    explicit Strata(const shading_scatter_settings& scatter)
        : levels{std::min(scatter.levels, std::uint32_t{shading_scatter_levels})},
          flying{scatter.flying != 0U ? 1U : 0U},
          layers{std::clamp(scatter.layers, 1U, std::uint32_t{shading_scatter_layers})},
          spacing{scatter.spacing},
          recession{scatter.recession},
          active{stands(scatter)} {}

    auto count() const -> std::uint32_t { return (levels + flying) * layers; }

    auto fold(auto initial, const auto& visit) const {
        return std::ranges::fold_left(std::views::indices(active ? layers : 0U), initial, [&](const auto& previous, std::uint32_t layer) {
            const auto scale = std::pow(recession, -static_cast<float>(layer));
            return std::ranges::fold_left(std::views::indices(levels + flying), previous, [&](const auto& held, std::uint32_t step) {
                const auto cell = spacing * scale * std::exp2(static_cast<float>(step) - static_cast<float>(flying));
                return visit(held, step > flying ? step - flying : 0U, scale, cell);
            });
        });
    }
};

template <Reaches Reach>
struct Walk {
    shading_scatter_settings scatter{};
    Largest_elements ends{};
    Reach reach;
    float crowd = std::numeric_limits<float>::infinity();

    auto opening() const -> float { return std::isfinite(crowd) ? 2.0F : 1.0F; }

    auto present() const -> float {
        const auto dense = scatter.density;
        const auto fade = scatter.fade;
        return (dense > fade ? dense - (0.5F * fade) : 0.5F * dense * dense / fade) * (scatter.lifetime > 0.0F ? 2.0F * std::numbers::inv_pi_v<float> : 1.0F);
    }

    auto shown(std::uint32_t level, float scale, float cell) const -> Element_reach {
        const auto [size, gain] = ends.levels[level];
        const auto [radius, swept] = reach(Element_seen{.size = size * scale, .gain = gain, .scale = scale, .cell = cell, .level = level});
        return {.radius = radius + (scale * strayed(scatter)), .swept = swept};
    }

    auto visits() const -> float {
        return Strata{scatter}.fold(0.0F, [&](float held, std::uint32_t level, float scale, float cell) {
            const auto [radius, swept] = shown(level, scale, cell);
            return held + opening() + (present() < crowd * cell * cell ? places(scatter, radius / cell, swept / cell) : 0.0F);
        });
    }
};

// --- [LIMITS]

auto passing(const std::predicate<double> auto& passes) -> double {
    constexpr auto parts = 1024U;
    constexpr auto doublings = 32U;
    const auto times = [](std::uint32_t step) static { return std::exp2(static_cast<double>(step) / parts); };
    const auto steps = std::views::indices(doublings * parts);
    return times(static_cast<std::uint32_t>(std::ranges::distance(steps.begin(), std::ranges::partition_point(steps, [&](std::uint32_t step) { return !passes(times(step)); }))));
}

auto least_spacing(const shading_scatter_settings& scatter, const Reaches auto& reach) -> double {
    const auto ends = largest_elements(scatter);
    const auto passes = [&](double times) {
        auto asked = scatter;
        asked.spacing *= static_cast<float>(times);
        return Walk{.scatter = asked, .ends = ends, .reach = reach}.visits() <= float{shading_scatter_visits};
    };
    return double{scatter.spacing} * passing(passes);
}

inline auto most_layers(const shading_scatter_settings& scatter) -> double {
    const auto still = [](const Element_seen&) static { return Element_reach{}; };
    auto alone = scatter;
    alone.layers = 1U;
    alone.spacing = std::numeric_limits<float>::max() * std::exp2(-static_cast<float>(shading_scatter_levels));
    return double{std::floor(float{shading_scatter_visits} / std::max(Walk{.scatter = alone, .ends = {}, .reach = still}.visits(), 1.0F))};
}

}
