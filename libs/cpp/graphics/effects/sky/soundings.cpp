#include "soundings.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <functional>
#include <iterator>
#include <limits>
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
constexpr auto steepest_bend = 200.0F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Moisture {
    float height;
    float spread;
};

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
        return std::ranges::fold_left(heights(least), Moisture{.height = least, .spread = std::numeric_limits<float>::infinity()}, [this](const Moisture& held, float height) {
            const auto next = spread(height);
            return next < held.spread ? Moisture{.height = height, .spread = next} : held;
        }).height;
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

struct Rise {
    float base;
    float depth;
    float speed;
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

auto rise_of(const effect_cloud_deck& deck, const Sounding& air, bool based) -> Rise {
    const auto risen_from = [&](float base) {
        const auto parcel = risen(air, base);
        return Rise{.base = base, .depth = parcel.top - base, .speed = updraft_speed(parcel)};
    };
    const auto layered = [&](float base) { return Rise{.base = base, .depth = air.moist_top(base) - base, .speed = updraft_speed({})}; };
    const auto head = [&] { return std::max(air.moistest(air.falls_to(cirrus_air)) - deck.depth, 0.0F); };
    switch (deck.body) {
    case effect_cloud_body_updrafts:
        return risen_from(based ? rise_for_spread * air.spread(0.0F) : deck.base_height);
    case effect_cloud_body_sheet:
    case effect_cloud_body_noise:
        return layered(based ? air.moistest(surface_layer) : deck.base_height);
    case effect_cloud_body_streaks:
        return {.base = based ? head() : deck.base_height, .depth = deck.depth, .speed = updraft_speed({})};
    case effect_cloud_body_volume:
        return {.base = deck.base_height, .depth = deck.depth, .speed = updraft_speed({})};
    }
}

auto formed(effect_cloud_deck deck, const Sounding& air, effect_cloud_derived_flags derived) -> effect_cloud_deck {
    const auto wants = [derived](effect_cloud_derived_flags part) { return (derived & part) != 0U; };
    const auto choose = [&](effect_cloud_derived_flags part, auto found, auto given) { return wants(part) ? found : given; };
    const auto rise = rise_of(deck, air, wants(effect_cloud_derived_flags_base));
    deck.base_height = rise.base;
    deck.depth = choose(effect_cloud_derived_flags_depth, std::max(rise.depth, step), deck.depth);
    const auto top = deck.base_height + deck.depth;
    const auto level = deck.base_height + (0.5F * deck.depth);
    const auto beside = air.at(level);
    const auto density = pressure_at(level + air.elevation()) / (dry_air_constant * beside.temperature);
    const auto lacking = (saturation_pressure(beside.temperature) - saturation_pressure(beside.dew_point)) / (vapor_constant * beside.temperature);
    const auto gained = density * dry_air_heat * (dry_cooling - moist_cooling(beside.temperature, level + air.elevation())) / condensation_heat;
    const auto freezing = air.falls_to(first_ice);
    const auto falling = shading_weather_mean_pace(shading_weather_form_rain, shading_weather_drops_of({.rate = deck.matter.rain}, shading_weather_form_rain)).speed;
    deck.lean = choose(effect_cloud_derived_flags_lean, deck.body == effect_cloud_body_updrafts ? sheared(air, deck.base_height, top, rise.speed, steepest_lean) : deck.lean, deck.lean);
    deck.wind = choose(effect_cloud_derived_flags_wind, packed_float2{beside.wind.x, beside.wind.z}, deck.wind);
    deck.matter.rain_slant = choose(effect_cloud_derived_flags_lean, sheared(air, level, 0.5F * deck.base_height, falling, steepest_lean), deck.matter.rain_slant);
    deck.matter.condensate = choose(effect_cloud_derived_flags_water, gained, deck.matter.condensate);
    deck.matter.deficit = choose(effect_cloud_derived_flags_water, std::max(lacking, 0.0F), deck.matter.deficit);
    deck.matter.freezing = choose(effect_cloud_derived_flags_ice, freezing, deck.matter.freezing);
    deck.matter.glaciation = choose(effect_cloud_derived_flags_ice, std::max(air.falls_to(last_drops) - freezing, step), deck.matter.glaciation);
    const auto bent = [&] {
        deck.streaks.bend = choose(effect_cloud_derived_flags_lean, sheared(air, top, deck.base_height, crystal_fall, steepest_bend), deck.streaks.bend);
        return deck;
    };
    return deck.body == effect_cloud_body_streaks ? bent() : deck;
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
