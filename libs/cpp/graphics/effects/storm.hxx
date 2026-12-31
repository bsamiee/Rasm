#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <numeric>
#include <ranges>
#include <span>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/weather.h"

#include "storm.h"

namespace graphics::effects {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr auto water_density = 998.0F;
inline constexpr auto hour_of_millimeters = 3.6e6F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Storm {
    std::span<const shading_weather_spell> spells;
    effect_storm_wind wind;

    static auto at(const shading_weather_storm& storm, double time) -> Storm {
        const auto all = std::span{storm.spells}.first(storm.count);
        const auto now = std::max(time, 0.0);
        std::array<double, shading_weather_most_spells> starts{};
        std::transform_exclusive_scan(all.begin(), all.end(), starts.begin(), 0.0, std::plus{}, [](const shading_weather_spell& spell) static { return double{spell.seconds}; });
        const auto active = std::span{starts}.first(all.size());
        const auto count = static_cast<std::size_t>(std::ranges::upper_bound(active, now) - active.begin());
        const auto lived = all.first(count);
        const auto& spell = lived.back();
        const auto& before = lived.last(std::min(count, 2UZ)).front();
        const auto since = static_cast<float>(now - starts[count - 1UZ]);
        return {
            .spells = lived,
            .wind = {.before = before.wind, .wind = spell.wind, .begun = before.seconds + since, .since = since, .share = count > 1UZ && spell.onset > since ? since / spell.onset : 1.0F}
        };
    }

    auto lived() const {
        auto now = spells.back();
        now.seconds = wind.since;
        return std::views::concat(spells.first(spells.size() - 1UZ), std::views::single(now));
    }

    auto prevailing() const -> shading_weather_spell {
        const auto mix = [&](float before, float now) { return std::lerp(before, now, wind.share); };
        const auto& before = spells.last(std::min(spells.size(), 2UZ)).front();
        auto spell = spells.back();
        const auto rate = mix(before.fall.rate, spell.fall.rate);
        const auto frozen = mix(before.fall.rate * before.fall.frozen, spell.fall.rate * spell.fall.frozen);
        const auto& from = before.wind.velocity;
        const auto& to = spell.wind.velocity;
        spell.wind.velocity = {.x = mix(from.x, to.x), .y = mix(from.y, to.y), .z = mix(from.z, to.z)};
        spell.fall.frozen = rate > 0.0F ? frozen / rate : spell.fall.frozen;
        spell.fall.rate = rate;
        spell.drying = mix(before.drying, spell.drying);
        spell.seconds = wind.since;
        return spell;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto accepted(const shading_weather_storm& storm) -> std::expected<void, scheduling_refusal> {
    return scheduling::within("storm.count", storm.count, 1U, shading_weather_most_spells).and_then([&] {
        return scheduling::each_row(std::span{storm.spells}.first(storm.count), [](const shading_weather_spell& spell, std::uint32_t row) static {
            return scheduling::entry_within_limits<&shading_weather_storm::spells>(spell, row, spell.seconds, spell.wind.roughness, spell.wind.gust_length, spell.fall.rate, spell.fall.frozen);
        });
    });
}

}
