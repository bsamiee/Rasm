#include "climate.h"

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <numbers>
#include <ranges>
#include <utility>

#include "data/parameters/vectors.h"
#include "weather.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto months = 12UZ;
constexpr auto day_hours = double{std::chrono::hours{std::chrono::days{1}}.count()};
constexpr auto month_days = double{shading_climate_year_hours} / (day_hours * months);
constexpr auto day_seconds = double{std::chrono::seconds{std::chrono::days{1}}.count()};

// --- [UPRIGHT FACES] -------------------------------------------------------------------

auto upright_drying(const shading_climate_light& light, double warming, double cooling) -> double {
    const auto diffuse = 0.5 * (warming * (double{light.sky} + double{light.ground}) - cooling);
    const auto north = warming * double{shading_climate_beam_on(light, {.x = 1.0F})};
    const auto south = warming * double{shading_climate_beam_on(light, {.x = -1.0F})};
    const auto east = warming * double{shading_climate_beam_on(light, {.z = 1.0F})};
    const auto quadratic = 0.5 * (north + south) - east;
    const auto linear = 0.5 * (north - south);
    const auto offset = east + std::min(diffuse, 0.0);
    const auto mean = 0.5 * quadratic + offset;
    const auto discriminant = linear * linear - 4.0 * quadratic * offset;
    const auto clipped = [&] {
        const auto numerator = -0.5 * (linear + std::copysign(std::sqrt(discriminant), linear));
        const auto first = quadratic != 0.0 ? numerator / quadratic : 1.0;
        const auto last = offset / numerator;
        const auto primitive = [&](double cosine) {
            const auto x = std::clamp(cosine, -1.0, 1.0);
            return (mean * std::acos(x) + (linear + 0.5 * quadratic * x) * std::sqrt(1.0 - x * x)) * std::numbers::inv_pi;
        };
        const auto start = primitive(std::max(first, last));
        const auto end = primitive(std::min(first, last));
        return std::max(start, 0.0) + std::max(end - start, 0.0) + std::max(mean - end, 0.0);
    };
    return std::max(diffuse, 0.0) + (discriminant > 0.0 ? clipped() : std::max(mean, 0.0));
}

// --- [TYPES] ---------------------------------------------------------------------------

template <std::size_t Count, typename Operation, typename... Arrays>
auto combine(Operation operation, const std::array<double, Count>& first, const Arrays&... rest) -> std::array<double, Count> {
    const auto combined = [&](std::size_t at) { return operation(first[at], rest[at]...); };
    return [&]<std::size_t... At>(std::index_sequence<At...>) { return std::array{combined(At)...}; }(std::make_index_sequence<Count>{});
}

struct Sums {
    enum class Field : std::uint8_t { beam, north, up, north_north, north_up, up_up, sky, level, drying, warming, cooling, frosts, frosts_wet, wet, count };

    std::array<double, std::to_underlying(Field::count)> values{};

    auto operator[](Field field) const -> double { return values[std::to_underlying(field)]; }

    auto light(double turned) const -> shading_climate_light {
        constexpr auto reflected = 0.2;
        const auto held = [](double value) static { return static_cast<float>(value); };
        return {
            .beam = held((*this)[Field::beam]),
            .toward = {held(turned * (*this)[Field::north]), held((*this)[Field::up])},
            .across = {.x = held((*this)[Field::north_north]), .y = held(turned * (*this)[Field::north_up]), .z = held((*this)[Field::up_up])},
            .sky = held((*this)[Field::sky]),
            .ground = held(reflected * (*this)[Field::level])
        };
    }

    auto upright() const -> double {
        return (*this)[Field::drying] + upright_drying(light(1.0), (*this)[Field::level] > 0.0 ? (*this)[Field::warming] / (*this)[Field::level] : 0.0, (*this)[Field::cooling]);
    }

    friend auto operator+(const Sums& one, const Sums& other) -> Sums { return {.values = combine(std::plus{}, one.values, other.values)}; }

    friend auto operator-(const Sums& one, const Sums& other) -> Sums { return {.values = combine(std::minus{}, one.values, other.values)}; }

    friend auto operator*(const Sums& one, double scale) -> Sums {
        return {.values = combine([scale](double value) { return value * scale; }, one.values)};
    }
};

}

// --- [INTERFACE]

auto shading_climate_year_of(const shading_climate* const climate) noexcept -> shading_climate_year {
    constexpr auto hottest = 6.9;
    constexpr auto brightest = 6.5;
    constexpr auto damp_air = 0.8;
    constexpr auto leaning = 0.236;
    constexpr auto open_air = 4.0;
    constexpr auto driest = 0.001;
    constexpr auto thawing = 4.0;
    constexpr auto freezing = 273.15;
    constexpr auto night_share = 0.6;
    constexpr auto half_parts = 12UZ;
    constexpr auto solar = 1361.0;
    constexpr auto absorbed_share = 0.6;
    constexpr auto midwinter = 0UZ;
    constexpr auto midsummer = months / 2U;

    const auto latitude = std::abs(double{climate->latitude});
    const auto sin_latitude = std::sin(latitude);
    const auto cos_latitude = std::cos(latitude);
    const auto pressure = shading_climate_pressure(climate->elevation);
    const auto passing = shading_weather_wind_at({.velocity = {.x = climate->wind}, .roughness = climate->roughness}, 2.0F).x;
    const auto swinging = std::clamp(std::hypot(double{climate->temperature_day}, double{climate->temperature_spread}) / open_air, 0.01, 1.0);
    const auto odds = [](double chance) static { return std::log(chance / (1.0 - chance)); };
    const auto below = [](double level) static { return 0.5 * std::erfc(-level / std::numbers::sqrt2); };
    const auto swing = [](std::size_t month, double warmest) static { return std::cos(2.0 * std::numbers::pi * (static_cast<double>(month) + 0.5 - warmest) / months); };
    const auto vapor = [](double kelvin) static { return double{shading_climate_vapor_pressure(static_cast<float>(kelvin))}; };
    const auto damp_threshold = odds(damp_air) - leaning * swinging * swinging;

    const auto month_of = [&](std::size_t month) -> Sums {
        const auto warm = swing(month, hottest);
        const auto bright = swing(month, brightest);
        const auto turn = 2.0 * std::numbers::pi * (static_cast<double>(month) + 0.5) / months;
        const auto declination = 0.409 * std::sin(turn - 1.39);
        const auto sin_declination = std::sin(declination);
        const auto cos_declination = std::cos(declination);
        const auto rise = sin_latitude * sin_declination;
        const auto reach = cos_latitude * cos_declination;
        const auto sunset = std::acos(std::clamp(-rise / reach, -1.0, 1.0));
        const auto above = solar * day_seconds / std::numbers::pi * (1.0 + std::copysign(0.033, double{climate->latitude}) * std::cos(turn)) * (sunset * rise + reach * std::sin(sunset));
        const auto hours = day_hours / std::numbers::pi * sunset;
        const auto shining = hours > 0.0 ? std::clamp(double{climate->sunshine} / months * (1.0 + double{climate->sunshine_season} * bright) / (month_days * hours), 0.0, 1.0) : 0.0;
        const auto clearness = 0.25 + 0.5 * shining;
        const auto level = clearness * above * double{climate->daylight};
        const auto scattered = std::clamp(1.39 + clearness * (-4.027 + clearness * (5.531 - 3.108 * clearness)), 0.1, 1.0);
        const auto flat_north = cos_latitude * sin_declination;
        const auto sweep_north = sin_latitude * cos_declination;
        const auto raw = std::ranges::fold_left(std::views::indices(half_parts), std::array<double, 6>{}, [&](std::array<double, 6> sum, std::size_t part) {
            const auto cosine = std::cos(sunset * (static_cast<double>(part) + 0.5) / half_parts);
            const auto north = flat_north - sweep_north * cosine;
            const auto up = std::max(rise + reach * cosine, 0.0);
            return combine(std::plus{}, sum, std::array{1.0, north, up, north * north, north * up, up * up});
        });
        const auto share = raw[2] > 0.0 ? (1.0 - scattered) * level * month_days / raw[2] : 0.0;

        const auto temperature = double{climate->temperature} + double{climate->temperature_season} * warm;
        const auto humidity = std::clamp(double{climate->humidity} + double{climate->humidity_season} * bright, driest, 1.0 - driest);
        const auto range = double{climate->temperature_day} * std::max(1.0 + night_share * double{climate->sunshine_season} * bright, 0.0);
        const auto held = humidity * vapor(temperature);
        const auto deficit = 0.5 * (vapor(temperature + range) + vapor(temperature - range)) - held;
        const auto dried = [&](double missing, double absorbed) {
            return month_days * day_seconds * double{shading_climate_evaporation(static_cast<float>(temperature), static_cast<float>(missing), pressure, passing, static_cast<float>(absorbed))};
        };
        const auto open = above > 0.0 && climate->sunshine > 0.0F ? 1.8 * clearness - 0.35 : 0.0;
        const auto temperature_squared = temperature * temperature;
        const auto radiated = 5.67e-8 * (temperature_squared * temperature_squared) * (0.34 - 0.14 * std::sqrt(0.001 * held)) * open;
        const auto frozen = [&](double furthest) { return below((freezing - temperature - furthest) / double{climate->temperature_spread}); };
        const auto frosts = month_days * std::max(frozen(-range) - frozen(range), 0.0);
        const auto damp = below((odds(humidity) - damp_threshold) / swinging);
        const auto rained = std::clamp(double{climate->rain_days} / (months * month_days) * (1.0 + double{climate->rain_season} * bright), 0.0, 1.0);
        return {
            .values = std::array{
                share * raw[0],
                share * raw[1],
                share * raw[2],
                share * raw[3],
                share * raw[4],
                share * raw[5],
                scattered * level * month_days,
                level * month_days,
                dried(std::max(deficit, 0.0), 0.0),
                dried(0.0, absorbed_share * level / day_seconds),
                dried(0.0, radiated),
                frosts,
                frosts * std::max(damp, rained),
                damp * below((temperature - freezing) / thawing) / months
            }
        };
    };
    const auto monthly = [&]<std::size_t... Month>(std::index_sequence<Month...>) { return std::array{month_of(Month)...}; }(std::make_index_sequence<months>{});
    const auto sum = std::ranges::fold_left(monthly, Sums{}, std::plus{});
    const auto& summer = monthly[midsummer];
    const auto& winter = monthly[midwinter];
    const auto turned = climate->latitude < 0.0F ? -1.0 : 1.0;
    const auto held = [](double value) static { return static_cast<float>(value); };
    const auto season = [&](double most, double least) { return held(most + least > 0.0 ? (most - least) / (most + least) : 0.0); };
    return {
        .light = sum.light(turned),
        .swing = ((summer - winter) * (0.5 * months)).light(turned),
        .drying = held(sum[Sums::Field::drying]),
        .drying_light = held(sum[Sums::Field::level] > 0.0 ? sum[Sums::Field::warming] / sum[Sums::Field::level] : 0.0),
        .drying_sky = held(sum[Sums::Field::cooling]),
        .drying_season = season(summer.upright(), winter.upright()),
        .frosts = held(sum[Sums::Field::frosts]),
        .frosts_wet = held(sum[Sums::Field::frosts_wet]),
        .wet = held(sum[Sums::Field::wet]),
        .wet_season = season(summer[Sums::Field::wet], winter[Sums::Field::wet])
    };
}

auto shading_climate_drying_around(const shading_climate_year* const year) noexcept -> float {
    return year->drying + static_cast<float>(upright_drying(year->light, double{year->drying_light}, double{year->drying_sky}));
}

auto shading_climate_storm_of(const shading_climate* const climate, float season, float north, std::uint32_t seed) noexcept -> shading_weather_spell {
    constexpr auto melting = 274.15F;
    const auto year = shading_climate_year_of(climate);
    const auto air = climate->temperature + season * climate->temperature_season;
    const auto depth = climate->rain_days > 0.0F ? climate->rain / climate->rain_days : 0.0F;
    return {
        .wind =
            {.velocity = shading_weather_wind_from(climate->rain_wind, climate->rain_bearing, north),
                .roughness = climate->roughness,
                .gustiness = 0.2F,
                .gust_length = 20.0F,
                .gust_life = 10.0F,
                .seed = seed},
        .fall = {.rate = climate->rain_rate, .frozen = 1.0F / (1.0F + std::exp(1.7F * (air - melting) / climate->temperature_spread)), .temperature = 258.0F, .seed = seed},
        .seconds = climate->rain_rate > 0.0F ? depth * 3.6e6F / climate->rain_rate : 0.0F,
        .drying = shading_climate_drying_on(year, {.y = 1.0F}) * (1.0F + season * year.drying_season) * 1000.0F / shading_climate_year_hours,
        .air = air
    };
}
