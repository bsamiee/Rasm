#include "soundings.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <functional>
#include <iterator>
#include <ranges>
#include <span>

#include "clouds.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/weather.h"

namespace graphics::effects {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto gravity = 9.80665F;
constexpr auto dry_air_heat = 1004.0F;
constexpr auto dry_air_constant = 287.05F;
constexpr auto vapor_constant = 461.5F;
constexpr auto condensation_heat = 2.501e6F;
constexpr auto dry_cooling = gravity / dry_air_heat;
constexpr auto rise_for_spread = 125.0F;
constexpr auto step = 50.0F;
constexpr auto ceiling_height = 20000.0F;
constexpr auto surface_layer = 100.0F;
constexpr auto saturated_spread = 2.0F;
constexpr auto crossed_deficit = 3.0F;
constexpr auto crossed_depth = 2000.0F;
constexpr auto first_ice = 258.15F;
constexpr auto last_drops = 235.15F;
constexpr auto cirrus_air = 253.15F;
constexpr auto crystal_fall = 0.8F;
constexpr auto steepest_lean = 4.0F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Sounding {
    std::span<const shading_weather_level> levels;

    auto elevation() const -> float { return levels.front().height; }

    auto at(float above_ground) const -> shading_weather_level {
        const auto height = above_ground + elevation();
        const auto above = std::ranges::upper_bound(levels, height, std::less{}, &shading_weather_level::height);
        const auto& high = above == levels.end() ? levels.back() : *above;
        const auto& low = above == levels.begin() ? levels.front() : *std::prev(above);
        const auto span = high.height - low.height;
        const auto share = span > 0.0F ? (height - low.height) / span : 0.0F;
        const auto mixed = [share](float from, float to) { return std::lerp(from, to, share); };
        return {
            .height = above_ground,
            .temperature = mixed(low.temperature, high.temperature),
            .dew_point = mixed(low.dew_point, high.dew_point),
            .wind = {mixed(low.wind.x, high.wind.x), mixed(low.wind.y, high.wind.y), mixed(low.wind.z, high.wind.z)}
        };
    }

    auto spread(float height) const -> float {
        const auto air = at(height);
        return air.temperature - air.dew_point;
    }

    auto ground() const -> const shading_weather_level& { return levels.front(); }

    auto heights(float least) const {
        const auto most = levels.size() > 1U ? std::min(levels.back().height - elevation(), ceiling_height) : ceiling_height;
        return std::views::indices(static_cast<std::size_t>(std::max((most - least) / step, 0.0F)) + 1U)
               | std::views::transform([least](std::size_t index) { return least + step * static_cast<float>(index); });
    }

    auto falls_to(float temperature) const -> float {
        const auto rising = heights(0.0F);
        const auto found = std::ranges::find_if(rising, [&](float height) { return at(height).temperature <= temperature; });
        return found == rising.end() ? ceiling_height : *found;
    }

    auto moistest(float least) const -> float {
        return *std::ranges::min_element(heights(least), std::less{}, [this](float height) { return spread(height); });
    }

    auto moist_top(float base) const -> float {
        return std::ranges::fold_left(
            heights(base) | std::views::take_while([this](float height) { return spread(height) < saturated_spread; }), base, [](float, float height) static { return height; });
    }
};

struct Ascent {
    float temperature;
    float top;
    float energy;
    bool rising;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [THERMODYNAMICS]

auto pressure_at(float height) -> float { return 101325.0F * std::exp(-height / 8400.0F); }

auto saturation_pressure(float temperature) -> float { return 611.2F * std::exp(17.67F * (temperature - 273.15F) / (temperature - 29.65F)); }

auto moist_cooling(float temperature, float height) -> float {
    constexpr auto molar_ratio = dry_air_constant / vapor_constant;
    const auto vapor = saturation_pressure(temperature);
    const auto mixed = molar_ratio * vapor / (pressure_at(height) - vapor);
    const auto released = condensation_heat * mixed / (dry_air_constant * temperature);
    return gravity * (1.0F + released) / (dry_air_heat + condensation_heat * released * molar_ratio / temperature);
}

auto risen(const Sounding& air, float base) -> Ascent {
    const Ascent start{.temperature = air.ground().temperature - dry_cooling * base, .top = base, .energy = 0.0F, .rising = true};
    return std::ranges::fold_left(air.heights(base), start, [&](const Ascent& held, float height) {
        const auto outside = air.at(height).temperature;
        const auto warmer = held.temperature - outside;
        const bool pushed = held.energy == 0.0F && warmer > -crossed_deficit && height < base + crossed_depth;
        return held.rising && (warmer > 0.0F || pushed)
                   ? Ascent{.temperature = held.temperature - moist_cooling(held.temperature, height + air.elevation()) * step, .top = warmer > 0.0F ? height + step : held.top, .energy = held.energy + std::max(gravity * warmer / outside, 0.0F) * step, .rising = true}
                   : Ascent{.temperature = held.temperature, .top = held.top, .energy = held.energy, .rising = false};
    });
}

auto updraft_speed(const Ascent& parcel) -> float { return std::max(0.5F * std::sqrt(2.0F * parcel.energy), 1.0F); }

// --- [WIND]

auto sheared(const Sounding& air, float from, float to, float speed, float most) -> packed_float2 {
    const auto first = air.at(from).wind;
    const auto last = air.at(to).wind;
    const auto slope = [&](float change) { return std::clamp(change / speed, -most, most); };
    return {slope(last.x - first.x), slope(last.z - first.z)};
}

// --- [DECKS]

auto middle_of(const effect_cloud_deck& deck) -> float {
    switch (deck.body) {
    case effect_cloud_body_updrafts:
        return deck.updrafts.condensation + 0.5F * deck.updrafts.growth;
    case effect_cloud_body_sheet:
        return deck.sheet.base + 0.5F * deck.sheet.depth;
    case effect_cloud_body_streaks:
        return deck.streaks.head;
    case effect_cloud_body_volume:
        return 0.5F * (deck.volume.lower.y + deck.volume.upper.y);
    case effect_cloud_body_noise:
        return deck.noise.base + 0.5F * deck.noise.depth;
    }
}

auto formed(const effect_cloud_deck& stated, const Sounding& air, effect_cloud_derived_flags derived) -> effect_cloud_deck {
    const auto choose = [derived](effect_cloud_derived_flags part, const auto& found, const auto& given) { return (derived & part) != 0U ? found : given; };
    const auto layered = [&](auto body) {
        body.base = choose(effect_cloud_derived_flags_base, air.moistest(surface_layer), body.base);
        body.depth = choose(effect_cloud_derived_flags_top, std::max(air.moist_top(body.base) - body.base, step), body.depth);
        return body;
    };
    const auto grown = [&] {
        auto deck = stated;
        auto& body = deck.updrafts;
        body.condensation = choose(effect_cloud_derived_flags_base, rise_for_spread * air.spread(0.0F), body.condensation);
        const auto parcel = risen(air, body.condensation);
        body.growth = choose(effect_cloud_derived_flags_top, std::max(parcel.top - body.condensation, step), body.growth);
        deck.lean = choose(effect_cloud_derived_flags_lean, sheared(air, body.condensation, body.condensation + body.growth, updraft_speed(parcel), steepest_lean), deck.lean);
        return deck;
    };
    const auto fallen = [&] {
        auto deck = stated;
        auto& body = deck.streaks;
        body.head = choose(effect_cloud_derived_flags_base, air.moistest(air.falls_to(cirrus_air)), body.head);
        body.bend = choose(effect_cloud_derived_flags_lean, sheared(air, body.head, body.head - body.fall, crystal_fall, 200.0F), body.bend);
        return deck;
    };
    const auto shaped = [&] -> effect_cloud_deck {
        auto deck = stated;
        switch (stated.body) {
        case effect_cloud_body_updrafts:
            return grown();
        case effect_cloud_body_sheet:
            deck.sheet = layered(deck.sheet);
            return deck;
        case effect_cloud_body_streaks:
            return fallen();
        case effect_cloud_body_noise:
            deck.noise = layered(deck.noise);
            return deck;
        case effect_cloud_body_volume:
            return deck;
        }
    };
    auto deck = shaped();
    const auto level = middle_of(deck);
    const auto beside = air.at(level);
    const auto density = pressure_at(level + air.elevation()) / (dry_air_constant * beside.temperature);
    const auto lacking = (saturation_pressure(beside.temperature) - saturation_pressure(beside.dew_point)) / (vapor_constant * beside.temperature);
    const auto freezing = air.falls_to(first_ice);
    deck.matter.condensate =
        choose(effect_cloud_derived_flags_water, density * dry_air_heat * (dry_cooling - moist_cooling(beside.temperature, level + air.elevation())) / condensation_heat, deck.matter.condensate);
    deck.matter.deficit = choose(effect_cloud_derived_flags_water, std::max(lacking, 0.0F), deck.matter.deficit);
    deck.matter.freezing = choose(effect_cloud_derived_flags_ice, freezing, deck.matter.freezing);
    deck.matter.glaciation = choose(effect_cloud_derived_flags_ice, std::max(air.falls_to(last_drops) - freezing, step), deck.matter.glaciation);
    return deck;
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto effect_cloud_formed(const effect_cloud_deck* deck, const shading_weather_level* levels, std::size_t count, effect_cloud_derived_flags derived) noexcept -> effect_cloud_deck {
#pragma clang unsafe_buffer_usage begin
    const std::span rows{levels, count};
#pragma clang unsafe_buffer_usage end
    return rows.empty() ? *deck : graphics::effects::formed(*deck, {rows}, derived);
}

extern "C" auto effect_cloud_drift(const effect_cloud_deck* deck, const shading_weather_level* levels, std::size_t count) noexcept -> packed_float2 {
#pragma clang unsafe_buffer_usage begin
    const std::span rows{levels, count};
#pragma clang unsafe_buffer_usage end
    const auto wind = rows.empty() ? packed_float3{} : graphics::effects::Sounding{rows}.at(graphics::effects::middle_of(*deck)).wind;
    return {wind.x, wind.z};
}
