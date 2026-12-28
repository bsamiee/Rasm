#pragma once

#include <algorithm>
#include <cstddef>
#include <expected>
#include <functional>
#include <limits>
#include <numeric>
#include <ranges>
#include <span>
#include <tuple>
#include <vector>

#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/weather.h"
#include "storm.h"

namespace graphics::effects {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr auto gravity = 9.80665F;
inline constexpr auto water_density = 998.0F;
inline constexpr auto hour_of_millimeters = 3.6e6F;
inline constexpr auto least_positive = double{std::numeric_limits<float>::min()};
inline constexpr auto unbounded = std::numeric_limits<double>::max();

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto lived(const shading_weather_storm& storm, double time) -> std::vector<shading_weather_spell> {
    const auto spells = std::span{storm.spells}.first(storm.count);
    const auto now = std::max(time, 0.0);
    std::vector<double> starts(spells.size());
    std::transform_exclusive_scan(spells.begin(), spells.end(), starts.begin(), 0.0, std::plus{}, [](const shading_weather_spell& spell) static { return double{spell.seconds}; });
    return std::views::indices(spells.size()) | std::views::take_while([&](std::size_t index) { return starts[index] <= now; }) | std::views::transform([&](std::size_t index) {
        auto spell = spells[index];
        const auto since = now - starts[index];
        spell.seconds = static_cast<float>(index + 1U < spells.size() ? std::min(double{spell.seconds}, since) : since);
        return spell;
    }) | std::ranges::to<std::vector>();
}

inline auto wind_of(std::span<const shading_weather_spell> lived) -> effect_storm_wind {
    const auto& spell = lived.back();
    const auto& before = lived[lived.size() > 1U ? lived.size() - 2U : 0U];
    return {
        .before = before.wind,
        .wind = spell.wind,
        .begun = before.seconds + spell.seconds,
        .since = spell.seconds,
        .share = lived.size() > 1U && spell.onset > spell.seconds ? spell.seconds / spell.onset : 1.0F
    };
}

inline auto accepted(const shading_weather_storm& storm) -> std::expected<void, scheduling_refusal> {
    using scheduling::within;
    return within("storm.count", storm.count, 1.0, shading_weather_most_spells).and_then([&] {
        return data::outcomes::each(std::views::zip(std::views::iota(1U), std::span{storm.spells}.first(storm.count)), [](const auto& numbered) static {
            const auto row = std::get<0>(numbered);
            const shading_weather_spell& spell = std::get<1>(numbered);
            return within("storm.spells.seconds", spell.seconds, 0.0, unbounded, row)
                .and_then([&] { return within("storm.spells.wind.roughness", spell.wind.roughness, least_positive, unbounded, row); })
                .and_then([&] { return within("storm.spells.wind.gust_length", spell.wind.gust_length, least_positive, unbounded, row); })
                .and_then([&] { return within("storm.spells.fall.rate", spell.fall.rate, 0.0, unbounded, row); })
                .and_then([&] { return within("storm.spells.fall.frozen", spell.fall.frozen, 0.0, 1.0, row); });
        });
    });
}

}
