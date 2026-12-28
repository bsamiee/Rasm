#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_adapters.hpp>
#include <catch2/generators/catch_generators_random.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <numbers>
#include <ranges>
#include <set>
#include <utility>
#include <vector>

#include "graphics/shading/dispatch.hpp"

namespace {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(shading::Probes, "Every aligned block of pixels fills each equal-area cell of the unit square once", "[gpu][shading][sequences]") {
    constexpr std::uint32_t side = 4U;
    constexpr std::uint32_t samples = 4U;
    constexpr std::uint32_t points = side * side * samples;
    const auto frame = GENERATE(0U, 1U, take(3, random(0U, 1U << 20U)));
    const auto key = GENERATE(take(3, random(0U, UINT32_MAX)));
    const auto corner = GENERATE(0U, 7U, 200U);
    const auto inputs = std::views::indices(points) | std::views::transform([corner](std::uint32_t index) {
        const std::uint32_t pixel = index / samples;
        return std::array{side * corner + (pixel % side), side * corner + (pixel / side), index % samples, samples};
    }) | std::ranges::to<std::vector>();
    const std::vector places(points, std::array{frame, key});
    const auto drawn = probe<std::array<float, 2>>("sequence_probe", inputs.size(), inputs, places) | std::ranges::to<std::vector>();
    std::ranges::for_each(std::views::indices(std::bit_width(points)), [&](int split) {
        const auto columns = 1U << unsigned(split);
        const auto rows = points / columns;
        const auto cells = drawn
                           | std::views::transform([=](const std::array<float, 2>& at) { return std::pair{std::uint32_t(at[0] * float(columns)), std::uint32_t(at[1] * float(rows))}; })
                           | std::ranges::to<std::set>();
        CAPTURE(frame, key, corner, columns, rows);
        CHECK(cells.size() == points);
    });
}

TEST_CASE_METHOD(shading::Probes, "Golden-ratio places stay exact at indices past the precision of a float", "[gpu][shading][sequences]") {
    constexpr std::array indices{0U, 1U, 2U, 1023U, 262143U, 16777215U};
    std::ranges::for_each(std::views::zip(indices, probe<float>("golden_probe", indices.size(), indices)), [](const auto& entry) static {
        const auto [index, place] = entry;
        const double turns = double(index) * (2 - std::numbers::phi);
        CAPTURE(index, place);
        CHECK_THAT(std::remainder(double(place) - turns, 1.0), Catch::Matchers::WithinAbs(0, 2e-7 + (1.2e-10 * double(index))));
    });
}

TEST_CASE_METHOD(shading::Probes, "Dithering keeps the mean light of a code at every bit depth", "[gpu][shading][sequences]") {
    const auto bits = GENERATE(2U, 6U, 8U, 10U, 12U);
    const auto levels = float((1U << bits) - 1U);
    const auto inputs = std::views::indices(97U) | std::views::transform([levels](std::uint32_t index) { return std::array{float(index) / 96.0F, levels}; }) | std::ranges::to<std::vector>();
    std::ranges::for_each(probe<std::array<float, 2>>("quantized_probe", inputs.size(), inputs), [&](const std::array<float, 2>& observed) {
        const auto light = double(observed[0]);
        CAPTURE(bits, light);
        CHECK_THAT(double(observed[1]), Catch::Matchers::WithinAbs(0, (3.0 / 4096.0 / double(levels)) + 4e-6));
    });
}

}
