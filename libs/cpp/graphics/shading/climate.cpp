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

struct Sums {
    double beam{};
    double north{};
    double up{};
    double north_north{};
    double north_up{};
    double up_up{};
    double sky{};
    double level{};
    double drying{};
    double warming{};
    double cooling{};
    double frosts{};
    double frosts_wet{};
    double wet{};

    auto light(double turned) const -> shading_climate_light {
        constexpr auto reflected = 0.2;
        const auto held = [](double value) static { return static_cast<float>(value); };
        return {
            .beam = held(beam),
            .toward = {held(turned * north), held(up)},
            .across = {.x = held(north_north), .y = held(turned * north_up), .z = held(up_up)},
            .sky = held(sky),
            .ground = held(reflected * level)
        };
    }

    auto upright() const -> double { return drying + upright_drying(light(1.0), level > 0.0 ? warming / level : 0.0, cooling); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto operator+(const Sums& one, const Sums& other) -> Sums {
    return {
        .beam = one.beam + other.beam,
        .north = one.north + other.north,
        .up = one.up + other.up,
        .north_north = one.north_north + other.north_north,
        .north_up = one.north_up + other.north_up,
        .up_up = one.up_up + other.up_up,
        .sky = one.sky + other.sky,
        .level = one.level + other.level,
        .drying = one.drying + other.drying,
        .warming = one.warming + other.warming,
        .cooling = one.cooling + other.cooling,
        .frosts = one.frosts + other.frosts,
        .frosts_wet = one.frosts_wet + other.frosts_wet,
        .wet = one.wet + other.wet
    };
}

auto below(double level) -> double { return 0.5 * std::erfc(-level / std::numbers::sqrt2); }

auto swing(std::size_t month, double warmest) -> double { return std::cos(2.0 * std::numbers::pi * (static_cast<double>(month) + 0.5 - warmest) / months); }

auto month_of(const shading_climate& climate, std::size_t month) -> Sums {
    constexpr auto hottest = 6.9;
    constexpr auto brightest = 6.5;
    constexpr auto damp_air = 0.8;
    constexpr auto leaning = 0.236;
    constexpr auto open_air = 4.0;
    constexpr auto driest = 0.001;
    constexpr auto thawing = 4.0;
    constexpr auto freezing = 273.15;
    constexpr auto night_share = 0.6;
    constexpr auto parts = 24UZ;
    constexpr auto solar = 1361.0;
    constexpr auto absorbed_share = 0.6;
    const auto warm = swing(month, hottest);
    const auto bright = swing(month, brightest);

    // --- [LIGHT]

    const auto latitude = std::abs(double{climate.latitude});
    const auto turn = 2.0 * std::numbers::pi * (static_cast<double>(month) + 0.5) / months;
    const auto declination = 0.409 * std::sin(turn - 1.39);
    const auto sunset = std::acos(std::clamp(-std::tan(latitude) * std::tan(declination), -1.0, 1.0));
    const auto rise = std::sin(latitude) * std::sin(declination);
    const auto reach = std::cos(latitude) * std::cos(declination);
    const auto nearness = 1.0 + std::copysign(0.033, double{climate.latitude}) * std::cos(turn);
    const auto above = solar * day_seconds / std::numbers::pi * nearness * (sunset * rise + reach * std::sin(sunset));
    const auto hours = day_hours / std::numbers::pi * sunset;
    const auto shining = hours > 0.0 ? std::clamp(double{climate.sunshine} / months * (1.0 + double{climate.sunshine_season} * bright) / (month_days * hours), 0.0, 1.0) : 0.0;
    const auto clearness = 0.25 + 0.5 * shining;
    const auto level = clearness * above * double{climate.daylight};
    const auto scattered = std::clamp(1.39 + clearness * (-4.027 + clearness * (5.531 - 3.108 * clearness)), 0.1, 1.0);
    const auto path = std::views::indices(parts) | std::views::transform([&](std::size_t part) {
        const auto hour = sunset * (2.0 * (static_cast<double>(part) + 0.5) / parts - 1.0);
        return std::array{std::cos(latitude) * std::sin(declination) - std::sin(latitude) * std::cos(declination) * std::cos(hour), std::max(rise + reach * std::cos(hour), 0.0)};
    });
    const auto raised = std::ranges::fold_left(path, 0.0, [](double sum, const std::array<double, 2>& way) static { return sum + way[1]; });
    const auto share = raised > 0.0 ? (1.0 - scattered) * level * month_days / raised : 0.0;
    const auto lit = std::ranges::fold_left(path, Sums{}, [&](const Sums& sum, const std::array<double, 2>& way) {
        const auto [north, up] = way;
        return sum + Sums{.beam = share, .north = share * north, .up = share * up, .north_north = share * north * north, .north_up = share * north * up, .up_up = share * up * up};
    });

    // --- [AIR]

    const auto temperature = double{climate.temperature} + double{climate.temperature_season} * warm;
    const auto humidity = std::clamp(double{climate.humidity} + double{climate.humidity_season} * bright, driest, 1.0 - driest);
    const auto range = double{climate.temperature_day} * std::max(1.0 + night_share * double{climate.sunshine_season} * bright, 0.0);
    const auto vapor = [](double kelvin) static { return double{shading_climate_vapor_pressure(static_cast<float>(kelvin))}; };
    const auto held = humidity * vapor(temperature);
    const auto deficit = 0.5 * (vapor(temperature + range) + vapor(temperature - range)) - held;
    const auto pressure = shading_climate_pressure(climate.elevation);
    const shading_weather_wind wind{.velocity = {.x = climate.wind}, .roughness = climate.roughness};
    const auto passing = shading_weather_wind_at(wind, 2.0F).x;
    const auto dried = [&](double missing, double absorbed) {
        return month_days * day_seconds * double{shading_climate_evaporation(static_cast<float>(temperature), static_cast<float>(missing), pressure, passing, static_cast<float>(absorbed))};
    };
    const auto open = above > 0.0 && climate.sunshine > 0.0F ? 1.8 * clearness - 0.35 : 0.0;
    const auto radiated = 5.67e-8 * std::pow(temperature, 4.0) * (0.34 - 0.14 * std::sqrt(0.001 * held)) * open;

    // --- [DAYS]

    const auto frozen = [&](double furthest) { return below((freezing - temperature - furthest) / double{climate.temperature_spread}); };
    const auto frosts = month_days * std::max(frozen(-range) - frozen(range), 0.0);
    const auto swinging = std::clamp(std::hypot(double{climate.temperature_day}, double{climate.temperature_spread}) / open_air, 0.01, 1.0);
    const auto odds = [](double chance) static { return std::log(chance / (1.0 - chance)); };
    const auto damp = below((odds(humidity) + leaning * swinging * swinging - odds(damp_air)) / swinging);
    const auto rained = std::clamp(double{climate.rain_days} / (months * month_days) * (1.0 + double{climate.rain_season} * bright), 0.0, 1.0);
    return lit
           + Sums{
               .sky = scattered * level * month_days,
               .level = level * month_days,
               .drying = dried(std::max(deficit, 0.0), 0.0),
               .warming = dried(0.0, absorbed_share * level / day_seconds),
               .cooling = dried(0.0, radiated),
               .frosts = frosts,
               .frosts_wet = frosts * std::max(damp, rained),
               .wet = damp * below((temperature - freezing) / thawing) / months
           };
}

}

// --- [INTERFACE]

auto shading_climate_year_of(const shading_climate* const climate) noexcept -> shading_climate_year {
    constexpr auto midwinter = 0UZ;
    constexpr auto midsummer = months / 2U;
    const auto in = [climate](std::size_t month) { return month_of(*climate, month); };
    const auto sum = std::ranges::fold_left(std::views::indices(months) | std::views::transform(in), Sums{}, std::plus{});
    const auto summer = in(midsummer);
    const auto winter = in(midwinter);
    const auto turned = climate->latitude < 0.0F ? -1.0 : 1.0;
    const auto high = summer.light(turned);
    const auto low = winter.light(turned);
    const auto held = [](double value) static { return static_cast<float>(value); };
    const auto over = [](float most, float least) static { return 0.5F * static_cast<float>(months) * (most - least); };
    const auto season = [&](double most, double least) { return held(most + least > 0.0 ? (most - least) / (most + least) : 0.0); };
    return {
        .light = sum.light(turned),
        .swing =
            {.beam = over(high.beam, low.beam),
                .toward = {over(high.toward.x, low.toward.x), over(high.toward.y, low.toward.y)},
                .across = {.x = over(high.across.x, low.across.x), .y = over(high.across.y, low.across.y), .z = over(high.across.z, low.across.z)},
                .sky = over(high.sky, low.sky),
                .ground = over(high.ground, low.ground)},
        .drying = held(sum.drying),
        .drying_light = held(sum.level > 0.0 ? sum.warming / sum.level : 0.0),
        .drying_sky = held(sum.cooling),
        .drying_season = season(summer.upright(), winter.upright()),
        .frosts = held(sum.frosts),
        .frosts_wet = held(sum.frosts_wet),
        .wet = held(sum.wet),
        .wet_season = season(summer.wet, winter.wet)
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
