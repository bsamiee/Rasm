#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_adapters.hpp>
#include <catch2/generators/catch_generators_random.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <tuple>
#include <vector>

#include "catch2/tolerance.hpp"
#include "dispatch.hpp"

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr float nan = std::numeric_limits<float>::quiet_NaN();
constexpr float inf = std::numeric_limits<float>::infinity();
constexpr std::array pcg_cases{shading_pcg_case_three, shading_pcg_case_four};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(shading::Probes, "Undoing the vector permutation recovers each lane of the congruential generator", "[gpu][shading][hash]") {
    const auto seed = GENERATE(0U, UINT32_MAX, take(4, random(0U, UINT32_MAX)));
    const auto inputs = std::views::indices(32U) | std::views::transform([seed](unsigned bit) {
        const auto mask = 1U << bit;
        return std::array{seed ^ mask, ~seed, std::rotl(seed, int(bit)), mask};
    }) | std::ranges::to<std::vector>();
    const auto hashes = probe<std::array<std::uint32_t, 4>, pcg_cases>("pcg_probe", inputs.size(), inputs);
    const auto compare = [](const std::array<std::uint32_t, 4>& words, std::array<std::uint32_t, 4> hash, std::size_t lanes) static {
        CAPTURE(words, lanes);
        const auto undo = [lanes](std::array<std::uint32_t, 4> state) {
            const auto subtract = [](std::uint32_t sum, std::uint32_t multiplicand, std::uint32_t multiplier) static {
                return std::uint32_t((1ULL << 32U) + sum - std::uint32_t(std::uint64_t{multiplicand} * multiplier));
            };
            const auto [x, y, z, w] = state;
            const auto third = subtract(z, x, y);
            const auto second = subtract(y, third, x);
            const auto fourth = lanes == 3 ? third : subtract(w, y, z);
            return std::array{subtract(x, second, fourth), second, third, fourth};
        };
        const auto unmixed = std::apply([](auto... lane) static { return std::array{(lane ^ (lane >> 16U))...}; }, undo(hash));
        const auto initial = undo(unmixed);
        const auto expected = std::span{words}.first(lanes) | std::views::transform([](std::uint32_t word) static { return std::uint32_t(1664525ULL * word + 1013904223ULL); });
        CHECK_THAT(std::span{initial}.first(lanes), Catch::Matchers::RangeEquals(expected));
    };
    std::ranges::for_each(hashes.zip(inputs), [compare](const auto& observation) {
        const auto& [words, three, four] = observation;
        compare(words, three, 3);
        compare(words, four, 4);
    });
}

TEST_CASE_METHOD(shading::Probes, "Uniform draws land at the center of their 23-bit interval even at either extreme", "[gpu][shading][hash]") {
    const auto words = std::views::indices(1U << 14U)
                       | std::views::transform([](unsigned sample) static { return std::uint32_t((std::uint64_t{sample} * UINT32_MAX) / ((1U << 14U) - 1U)); })
                       | std::ranges::to<std::vector>();
    const auto draws = probe<float>("unit_draws_probe", words.size(), words);
    CHECK_THAT(draws, Catch::Matchers::RangeEquals(words | std::views::transform([](unsigned word) static { return (double(word >> 9U) + 0.5) / 8388608.0; }), test::Tolerance{0}));
}

TEST_CASE_METHOD(shading::Probes, "Probabilities outside the unit interval have no real normal quantile", "[gpu][shading][quantile]") {
    const std::array inputs{-0x1p-24F, std::nextafter(1.0F, inf), -inf, inf, nan};
    const auto result = probe<std::array<float, 2>>("quantile_probe", inputs.size(), inputs);
    std::ranges::for_each(std::views::zip(inputs, result), [](const auto& entry) static {
        const auto [value, actual] = entry;
        CAPTURE(value);
        CHECK(std::isnan(actual[0]));
    });
}

TEST_CASE_METHOD(shading::Probes, "Normal inverse CDF and signed-tail inversion return to their probability down to tails below the ulp of one", "[gpu][shading][hash]") {
    const std::array probabilities{0x1p-28F, 0x1p-26F, 1e-6F, 1e-4F, 0.01F, 0.1F, 0.5F, 0.9F, 0.99F, 0.9999F, 1.0F - 1e-6F};
    const auto result = probe<std::array<float, 2>>("quantile_probe", probabilities.size(), probabilities);
    std::ranges::for_each(std::views::zip(probabilities, result), [](const auto& entry) static {
        const auto [prob, actual] = entry;
        CAPTURE(prob);
        const double tail = std::min(double(prob), 1.0 - double(prob));
        const double side = prob <= 0.5F ? -1.0 : 1.0;
        CHECK_THAT(0.5 * std::erfc(side * double(actual[0]) / std::numbers::sqrt2), WithinRel(tail, 1e-3));
        CHECK_THAT(0.5 * std::erfc(side * double(actual[1]) / std::numbers::sqrt2), WithinRel(tail, 1e-3));
    });
}

TEST_CASE_METHOD(shading::Probes, "Inverse error function evaluates its own argument including exact endpoint infinities", "[gpu][shading][quantile]") {
    constexpr std::array inputs{-1.0F, -0.98F, -0.75F, -0.125F, 0.0F, 0.125F, 0.75F, 0.98F, 1.0F};
    const auto result = probe<float>("erfinv_probe", inputs.size(), inputs);
    std::ranges::for_each(std::views::zip(inputs, result), [](const auto& observation) static {
        const auto [value, actual] = observation;
        CAPTURE(value);
        CHECK_THAT(std::erf(double(actual)), WithinAbs(double(value), 2e-6));
    });
    CHECK(std::isinf(result.front()));
    CHECK(std::signbit(result.front()));
    CHECK(std::isinf(result.back()));
    CHECK_FALSE(std::signbit(result.back()));
}

}
