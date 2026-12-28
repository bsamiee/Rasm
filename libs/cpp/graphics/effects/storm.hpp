#pragma once

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <numeric>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/weather.h"
#include "storm.h"

namespace graphics::effects {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr auto gravity = 9.80665F;
inline constexpr auto water_density = 998.0F;
inline constexpr auto hour_of_millimeters = 3.6e6F;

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

inline auto prevailing(std::span<const shading_weather_spell> lived) -> shading_weather_spell {
    const auto share = wind_of(lived).share;
    const auto& before = lived[lived.size() > 1U ? lived.size() - 2U : 0U];
    auto spell = lived.back();
    const auto rate = std::lerp(before.fall.rate, spell.fall.rate, share);
    const auto frozen = std::lerp(before.fall.rate * before.fall.frozen, spell.fall.rate * spell.fall.frozen, share);
    spell.wind.velocity = {
        std::lerp(before.wind.velocity.x, spell.wind.velocity.x, share),
        std::lerp(before.wind.velocity.y, spell.wind.velocity.y, share),
        std::lerp(before.wind.velocity.z, spell.wind.velocity.z, share)
    };
    spell.fall.frozen = rate > 0.0F ? frozen / rate : spell.fall.frozen;
    spell.fall.rate = rate;
    spell.drying = std::lerp(before.drying, spell.drying, share);
    return spell;
}

inline auto accepted(const shading_weather_storm& storm) -> std::expected<void, scheduling_refusal> {
    return scheduling::within("storm.count", storm.count, 1U, shading_weather_most_spells).and_then([&] {
        return scheduling::each_row(std::span{storm.spells}.first(storm.count), [](const shading_weather_spell& spell, std::uint32_t row) static {
            return scheduling::every(scheduling::within("storm.spells.seconds", spell.seconds, 0.0, scheduling::greatest_finite, row),
                scheduling::within("storm.spells.wind.roughness", spell.wind.roughness, scheduling::least_normal, scheduling::greatest_finite, row),
                scheduling::within("storm.spells.wind.gust_length", spell.wind.gust_length, scheduling::least_normal, scheduling::greatest_finite, row),
                scheduling::within("storm.spells.fall.rate", spell.fall.rate, 0.0, scheduling::greatest_finite, row),
                scheduling::within("storm.spells.fall.frozen", spell.fall.frozen, 0.0, 1.0, row));
        });
    });
}

}
