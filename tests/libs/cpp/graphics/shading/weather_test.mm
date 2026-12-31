#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <functional>
#include <numbers>
#include <ranges>

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include "graphics/shading/weather.h"

#include "dispatch.hxx"

namespace {

using Catch::Matchers::WithinRel;

// --- [VALUES] --------------------------------------------------------------------------

constexpr double millimeters_per_hour = 3.6e6;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto over_widths(const shading_weather_precipitation& fall, auto value) -> double {
    constexpr std::size_t bins = 20'000;
    constexpr double widest = 0.06;
    const auto drops = shading_weather_drops_of(fall, shading_weather_form_rain);
    const auto weighed = std::views::indices(bins) | std::views::transform([&](std::size_t bin) {
        const auto least = static_cast<float>(widest * static_cast<double>(bin) / bins);
        const auto most = static_cast<float>(widest * static_cast<double>(bin + 1U) / bins);
        const double width = 0.5 * (double(least) + double(most));
        return double(shading_weather_drop_count(drops, least, most)) * std::numbers::pi / 6 * width * width * width
               * value(double(shading_weather_fall_speed(shading_weather_form_rain, static_cast<float>(width))), width);
    });
    return std::ranges::fold_left(weighed, 0.0, std::plus{});
}

auto mean_of(std::ranges::input_range auto&& values) -> double { return std::ranges::fold_left(values, 0.0, std::plus{}) / static_cast<double>(std::ranges::size(values)); }

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(
    graphics::shading::Probes, "Rings stand as high as in the rain tank of Craeye, Sobieski and Bliven, each drop by its squared momentum, and hide as much from afar", "[gpu][shading][weather]") {
    const auto [rate, tank] = GENERATE(table<float, double>({{12.9F, 0.493}, {25.8F, 0.890}, {51.3F, 1.336}, {76.8F, 1.668}}));
    CAPTURE(rate);
    const shading_weather_precipitation fall{.rate = rate, .temperature = 270, .seed = 5};
    constexpr float tank_width = 0.0028F;
    const double tank_push = std::pow(double{tank_width}, 3) * std::pow(double(shading_weather_fall_speed(shading_weather_form_rain, tank_width)), 2) * double(rate) / millimeters_per_hour;
    const double push = over_widths(fall, [](double speed, double width) static { return std::pow(speed * width, 3); });
    constexpr std::size_t samples = 65'536;
    const auto near = probe<std::array<float, 4>>("rain_rings_probe", MTLSizeMake(samples, 1, 1), std::array{fall}, std::array{0.0F});
    const auto far = probe<std::array<float, 4>>("rain_rings_probe", std::array{fall}, std::array{1.0F});
    const auto lane = [&](std::size_t at) { return mean_of(near | std::views::transform([at](const std::array<float, 4>& row) { return double(row[at]); })); };
    CHECK_THAT(1000 * std::sqrt(lane(0)), WithinRel(std::sqrt(tank * push / tank_push), 0.08));
    CHECK_THAT(double(far.front()[2]), WithinRel(lane(0), 0.05));
    CHECK_THAT(double(far.front()[3]), WithinRel(lane(1), 0.08));
}

}
