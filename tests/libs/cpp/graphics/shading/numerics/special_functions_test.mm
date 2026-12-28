#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <numbers>
#include <ranges>

#include "graphics/shading/dispatch.hxx"

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(graphics::shading::Probes, "The share a depth removes holds near zero, across its series and where a medium gains light", "[gpu][shading][numerics]") {
    const std::array depths{-2.0F, -0.501F, -0.499F, -1e-3F, 0.0F, 1e-7F, 1e-5F, 0.0101F, 0.499F, 0.501F, 10.0F};
    const auto actual = probe<std::array<float, 2>>("exponential_probe", depths.size(), depths);
    std::ranges::for_each(std::views::zip(depths, actual), [](const auto& entry) static {
        const auto [depth, got] = entry;
        CAPTURE(depth);
        const double removed = -std::expm1(-double(depth));
        const double mean = depth == 0.0F ? 1.0 : removed / double(depth);
        CHECK_THAT(double(got[0]), WithinAbs(removed, std::abs(removed) * 4e-7));
        CHECK_THAT(double(got[1]), WithinAbs(mean, std::abs(mean) * 4e-7));
    });
}

TEST_CASE_METHOD(graphics::shading::Probes, "Normal and error quantiles return to their probability down to tails below the ulp of one", "[gpu][shading][numerics]") {
    const std::array probabilities{0x1p-28F, 0x1p-26F, 1e-6F, 1e-4F, 0.01F, 0.1F, 0.4375F, 0.5F, 0.9F, 0.99F, 0.9999F, 1.0F - 1e-6F};
    const auto result = probe<std::array<float, 3>>("quantile_probe", probabilities.size(), probabilities);
    std::ranges::for_each(std::views::zip(probabilities, result), [](const auto& entry) static {
        const auto& [probability, quantiles] = entry;
        CAPTURE(probability);
        const auto chance = double(probability);
        const double side = chance <= 0.5 ? -1 : 1;
        const auto tail = [side](float quantile) { return 0.5 * std::erfc(side * double(quantile) / std::numbers::sqrt2); };
        CHECK_THAT(tail(quantiles[0]), WithinRel(std::min(chance, 1 - chance), 1e-3));
        CHECK_THAT(tail(quantiles[1]), WithinRel(std::min(chance, 1 - chance), 1e-3));
        CHECK_THAT(std::erf(double(quantiles[2])), WithinAbs(2 * chance - 1, 2e-6));
    });
}

}
