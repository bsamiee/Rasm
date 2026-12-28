#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <functional>
#include <numbers>
#include <ranges>

#include "dispatch.hpp"

extern "C" {
#include "graphics/shading/weather.h"
}

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [VALUES] --------------------------------------------------------------------------

constexpr shading_weather_wind breeze{.velocity = {.x = 8, .y = 0, .z = 3}, .roughness = 0.03F, .gustiness = 0.2F, .gust_length = 20, .gust_life = 10, .seed = 1};

constexpr double millimeters_per_hour = 3.6e6;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto speed_alone = [](double speed, double) static { return speed; };

auto shower(float rate, float frozen) -> shading_weather_precipitation { return {.rate = rate, .frozen = frozen, .temperature = 270, .mist = 0, .seed = 5}; }

auto over_widths(const shading_weather_precipitation& fall, shading_weather_form form, auto value) -> double {
    constexpr std::size_t bins = 20'000;
    constexpr double widest = 0.06;
    const auto drops = shading_weather_drops_of(fall, form);
    const auto weighed = std::views::indices(bins) | std::views::transform([&](std::size_t bin) {
        const auto least = static_cast<float>(widest * static_cast<double>(bin) / bins);
        const auto most = static_cast<float>(widest * static_cast<double>(bin + 1U) / bins);
        const double width = 0.5 * (double(least) + double(most));
        return double(shading_weather_drop_count(drops, least, most)) * std::numbers::pi / 6 * width * width * width
               * value(double(shading_weather_fall_speed(form, static_cast<float>(width))), width);
    });
    return std::ranges::fold_left(weighed, 0.0, std::plus{});
}

auto mean_of(std::ranges::input_range auto&& values) -> double { return std::ranges::fold_left(values, 0.0, std::plus{}) / static_cast<double>(std::ranges::size(values)); }

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Drops of every width together bring the water a shower states", "[shading][weather]") {
    const auto rate = GENERATE(1.0F, 8.0F, 25.0F, 50.0F);
    CAPTURE(rate);
    CHECK_THAT(over_widths(shower(rate, 0), shading_weather_form_rain, speed_alone) * millimeters_per_hour, WithinRel(double(rate), 0.2));
}

TEST_CASE("A shower leans as far as its drops do one width at a time", "[shading][weather]") {
    const auto form = GENERATE(shading_weather_form_rain, shading_weather_form_snow);
    const auto rate = GENERATE(1.0F, 25.0F);
    CAPTURE(form, rate);
    const auto fall = shower(rate, form == shading_weather_form_snow ? 1.0F : 0.0F);
    auto still = breeze;
    still.gustiness = 0;
    const auto approach = shading_weather_slant(still, fall, 10);
    const double landed = over_widths(fall, form, speed_alone);
    const double mean = over_widths(fall, form, [](double, double) static { return 1.0; }) / landed;
    const double squared = over_widths(fall, form, [](double speed, double) static { return speed > 0 ? 1 / speed : 0; }) / landed;
    CHECK_THAT(double(approach.slant.x), WithinRel(8 * mean, 0.01));
    CHECK_THAT(double(approach.slant.y), WithinRel(3 * mean, 0.01));
    CHECK_THAT(double(approach.spread), WithinRel(std::sqrt((squared / (mean * mean)) - 1), 0.1));
}

TEST_CASE("Wind follows the ground below a hundred meters and the rows above it", "[shading][weather]") {
    constexpr std::array rows{
        shading_weather_level{.height = 120, .temperature = 288, .dew_point = 280, .wind = {.x = 1, .y = 0, .z = 0}},
        shading_weather_level{.height = 620, .temperature = 284, .dew_point = 278, .wind = {.x = 12, .y = 0, .z = 0}},
        shading_weather_level{.height = 5120, .temperature = 255, .dew_point = 240, .wind = {.x = 30, .y = 0, .z = 5}}
    };
    const auto aloft = [&](float height) { return double(shading_weather_wind_aloft(breeze, rows.data(), rows.size(), height).x); };
    CHECK(aloft(0) == 0);
    CHECK_THAT(aloft(10), WithinRel(8.0, 1e-6));
    CHECK_THAT(aloft(100.01F), WithinRel(aloft(100), 1e-3));
    CHECK_THAT(aloft(500), WithinRel(12.0, 1e-6));
    CHECK_THAT(aloft(2750), WithinRel(21.0, 1e-6));
    CHECK_THAT(aloft(9000), WithinRel(30.0, 1e-6));
}

TEST_CASE_METHOD(shading::Probes, "Rings stand as high as in the rain tank of Craeye, Sobieski and Bliven, each drop by its squared momentum, and hide as much from afar", "[gpu][shading][weather]") {
    const auto [rate, tank] = GENERATE(table<float, double>({{12.9F, 0.493}, {25.8F, 0.890}, {51.3F, 1.336}, {76.8F, 1.668}}));
    CAPTURE(rate);
    constexpr float tank_width = 0.0028F;
    const double tank_push = std::pow(double{tank_width}, 3) * std::pow(double(shading_weather_fall_speed(shading_weather_form_rain, tank_width)), 2) * double(rate) / millimeters_per_hour;
    const double push = over_widths(shower(rate, 0), shading_weather_form_rain, [](double speed, double width) static { return std::pow(speed * width, 3); });
    constexpr std::size_t samples = 65'536;
    const auto near = probe<std::array<float, 4>>("rain_rings_probe", samples, std::array{shower(rate, 0)}, std::array{0.0F});
    const auto far = probe<std::array<float, 4>>("rain_rings_probe", 1, std::array{shower(rate, 0)}, std::array{1.0F});
    const auto lane = [&](std::size_t at) { return mean_of(near | std::views::transform([at](const std::array<float, 4>& row) { return double(row[at]); })); };
    CHECK_THAT(1000 * std::sqrt(lane(0)), WithinRel(std::sqrt(tank * push / tank_push), 0.08));
    CHECK_THAT(double(far.front()[2]), WithinRel(lane(0), 0.05));
    CHECK_THAT(double(far.front()[3]), WithinRel(lane(1), 0.08));
}

TEST_CASE_METHOD(shading::Probes, "Gusts swing about the mean by the stated share and travel with the wind", "[gpu][shading][weather]") {
    constexpr std::size_t samples = 65'536;
    auto lasting = breeze;
    lasting.gust_life = 0;
    const auto result = probe<std::array<float, 4>>("gust_probe", samples, std::array{lasting}, std::array{3.0F});
    const double speed = std::sqrt(73.0);
    const auto along = result | std::views::transform([&](const std::array<float, 4>& row) { return ((8 * double(row[0])) + (3 * double(row[2]))) / speed; });
    const double mean = mean_of(along);
    CHECK_THAT(mean, WithinRel(speed, 0.01));
    CHECK_THAT(std::sqrt(mean_of(along | std::views::transform([mean](double value) { return (value - mean) * (value - mean); }))) / mean, WithinRel(double(lasting.gustiness), 0.08));
    CHECK_THAT(double(std::ranges::max(result | std::views::transform([](const std::array<float, 4>& row) static { return row[3]; }))), WithinAbs(0.0, 0.02));
}

}
