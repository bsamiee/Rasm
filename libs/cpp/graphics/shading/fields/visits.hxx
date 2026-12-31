#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstdint>
#include <iterator>
#include <limits>
#include <numbers>
#include <ranges>
#include <type_traits>

#include "graphics/shading/numerics/special_functions.h"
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

struct Strata {
    std::uint32_t levels;
    std::uint32_t flying;
    std::uint32_t layers;
    float spacing;
    float recession;
    bool active;

    explicit Strata(const shading_scatter_settings& scatter);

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
        return (dense >= fade ? dense - (0.5F * fade) : 0.5F * dense * dense / fade) * (scatter.lifetime > 0.0F ? 2.0F * std::numbers::inv_pi_v<float> : 1.0F);
    }

    auto shown(std::uint32_t level, float scale, float cell) const -> Element_reach;
    auto visits() const -> float;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LAWS]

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
        return std::abs(spread * span) < double{std::sqrt(std::numeric_limits<float>::epsilon())} ? std::log(most / positive) / span : spread > 0.0 ? raised : 1.0 - raised;
    }
    case shading_random_law_gamma:
    case shading_random_law_poisson: {
        constexpr int terms = shading_gamma_terms;
        const bool lower = law.law == shading_random_law_poisson;
        const double shape = lower ? (value < most ? std::ceil(positive) : std::floor(value) + 1.0) : spread;
        const double x = lower ? location : positive / location;
        const auto peaked = [&] {
            const double ninth = 1.0 / (9.0 * shape);
            const double standard = (std::cbrt(x / shape) - 1.0 + ninth) / std::sqrt(ninth);
            return above(lower ? -standard : standard);
        };
        const auto summed = [&] {
            const double mass = std::exp(shape * std::log(x) - x) / std::tgamma(shape + 1.0);
            const auto orders = std::views::iota(1, terms + 1) | std::views::reverse;
            const auto series = [&](double sum, double order) { return 1.0 + sum * x / (shape + order); };
            const double first = x + 1.0 - shape;
            const auto fraction = [&](double held, double order) { return first + 2.0 * (order - 1.0) + order * (shape - order) / held; };
            const bool direct = x < shape + 1.0;
            const double share = direct ? mass * std::ranges::fold_left(orders, 1.0, series) : shape * mass / std::ranges::fold_left(orders, first + 2.0 * terms, fraction);
            return std::clamp(lower == direct ? share : 1.0 - share, 0.0, 1.0);
        };
        return shape <= 0.0 ? 1.0 : x <= 0.0 ? static_cast<double>(!lower) : shape < terms ? summed() : peaked();
    }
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
    const auto peak = [&](float base, float variation, const shading_random_distribution& law [[clang::lifetimebound]], float correlation) {
        const float scale = std::max(base, 0.0F) * std::exp2(std::abs(variation));
        const bool ranked = std::abs(correlation) >= 1.0F;
        const float common = ranked ? 0.0F : scale * largest(law, 0.0);
        return [&, scale, common, ranked, correlation](double depth) { return ranked ? scale * largest(law, correlation > 0.0F ? tail(depth + 1.0 + flown) : 1.0 - tail(depth - flown)) : common; };
    };
    const auto size = peak(scatter.size, scatter.variation.x, scatter.size_spread, scatter.ranks.x);
    const auto gain = peak(scatter.gain, scatter.variation.y, scatter.gain_spread, scatter.ranks.y);
    Largest_elements found{};
    std::ranges::transform(std::views::indices(levels), found.levels.begin(), [&](std::uint32_t level) { return Largest_element{.size = size(level), .gain = gain(level)}; });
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

inline Strata::Strata(const shading_scatter_settings& scatter)
    : levels{std::min(scatter.levels, std::uint32_t{shading_scatter_levels})},
      flying{scatter.flying != 0U ? 1U : 0U},
      layers{std::clamp(scatter.layers, 1U, std::uint32_t{shading_scatter_layers})},
      spacing{scatter.spacing},
      recession{scatter.recession},
      active{stands(scatter)} {}

template <Reaches Reach>
inline auto Walk<Reach>::shown(std::uint32_t level, float scale, float cell) const -> Element_reach {
    const auto [size, gain] = ends.levels[level];
    const auto [radius, swept] = reach(Element_seen{.size = size * scale, .gain = gain, .scale = scale, .cell = cell, .level = level});
    return {.radius = radius + (scale * strayed(scatter)), .swept = swept};
}

template <Reaches Reach>
inline auto Walk<Reach>::visits() const -> float {
    const auto base = opening();
    const auto seen = present();
    return Strata{scatter}.fold(0.0F, [&](float held, std::uint32_t level, float scale, float cell) {
        const auto [radius, swept] = shown(level, scale, cell);
        return held + base + (seen < crowd * cell * cell ? places(scatter, radius / cell, swept / cell) : 0.0F);
    });
}

// --- [LIMITS]

auto passing(const std::predicate<double> auto& passes) -> double {
    constexpr auto parts = 1024U;
    constexpr auto doublings = 32U;
    const auto times = [](std::uint32_t step) static { return std::exp2(static_cast<double>(step) / parts); };
    const auto steps = std::views::indices(doublings * parts);
    const auto enough = [&](std::uint32_t step) { return !passes(times(step)); };
    return passes(1.0) ? 1.0 : times(static_cast<std::uint32_t>(std::ranges::distance(steps.begin(), std::ranges::partition_point(steps, enough))));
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
