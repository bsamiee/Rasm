#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <ranges>

#include "graphics/shading/dispatch.hpp"

namespace {

using Catch::Matchers::WithinAbs;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(shading::Probes, "The share a depth removes holds near zero, across its series and where a medium gains light", "[gpu][shading][numerics]") {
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

}
