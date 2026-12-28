#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <complex>
#include <cstddef>
#include <functional>
#include <numbers>
#include <numeric>
#include <ranges>
#include <utility>
#include <vector>

#include "metal/compute_harness.hpp"

namespace {

using Catch::Matchers::WithinAbs;

// --- [VALUES] --------------------------------------------------------------------------

constexpr int samples = 10000;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto complex_point = [](std::array<float, 2> point) static { return std::complex<double>{double(point[0]), double(point[1])}; };

constexpr auto bezier_at = [](const std::array<std::array<float, 2>, 4>& curve, double param) static {
    const double complement = 1.0 - param;
    return complement * complement * complex_point(curve[0]) + 2.0 * complement * param * complex_point(curve[1]) + param * param * complex_point(curve[2]);
};

constexpr auto line_winding = [](std::complex<double> start, std::complex<double> finish) static {
    const bool above = start.imag() > 0;
    const bool next_above = finish.imag() > 0;
    return above != next_above && ((start.real() * finish.imag()) - (finish.real() * start.imag())) / (finish.imag() - start.imag()) > 0 ? (above ? 1 : -1) : 0;
};

constexpr auto winding_reference = [](const std::array<std::array<float, 2>, 4>& curve) static {
    const auto origin = complex_point(curve[3]);
    const auto crossings =
        std::views::indices(samples + 1) | std::views::transform([&](int step) { return bezier_at(curve, double(step) / samples) - origin; }) | std::views::pairwise_transform(line_winding);
    return std::ranges::fold_left(crossings, 0, std::plus{});
};

constexpr auto distance_reference = [](const std::array<std::array<float, 2>, 4>& curve) static {
    const auto target = complex_point(curve[3]);
    const auto dist_sq = [&](double param) { return std::norm(bezier_at(curve, param) - target); };
    const auto [_, best] = std::ranges::min(std::views::indices(samples + 1) | std::views::transform([&](int step) { return std::pair{dist_sq(double(step) / samples), step}; }));
    const double lo = std::max(0.0, double(best - 1) / samples);
    const double hi = std::min(1.0, double(best + 1) / samples);
    constexpr double inv_phi = 1.0 / std::numbers::phi;
    const auto [lower, upper] = std::ranges::fold_left(std::views::indices(48), std::pair{lo, hi}, [&](auto interval, int) {
        const auto [left, right] = interval;
        const double span = right - left;
        const double x1 = right - (inv_phi * span);
        const double x2 = left + (inv_phi * span);
        return dist_sq(x1) < dist_sq(x2) ? std::pair{left, x2} : std::pair{x1, right};
    });
    return std::min({dist_sq(lo), dist_sq(hi), dist_sq(std::midpoint(lower, upper))});
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto observe(const std::vector<std::array<std::array<float, 2>, 4>>& curves, auto&& compare) -> void {
    @autoreleasepool {
        using test::metal::checked;
        const auto harness = checked(test::metal::Compute_harness::open());
        const auto output = checked(harness.buffer(curves.size() * sizeof(std::array<float, 2>)));
        const auto input = checked(harness.upload(curves));
        const std::vector steps{
            test::metal::Step{test::metal::Dispatch{.entry = "bezier_probe", .grid = MTLSizeMake(curves.size(), 1, 1), .buffers = {{.index = 0, .buffer = output}, {.index = 1, .buffer = input}}}}
        };
        const auto actual = checked(harness.run(steps).and_then([&](const auto&) { return harness.template read<std::array<float, 2>>(output); }));
        std::ranges::for_each(std::views::zip(curves, actual), [&compare](const auto& entry) {
            const auto& [curve, got] = entry;
            CAPTURE(curve);
            compare(curve, got);
        });
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Quadratic winding agrees with independent polyline crossings including half-open vertices", "[gpu][vector][bezier]") {
    const auto signs = std::views::indices(8U) | std::views::transform([](unsigned mask) {
        return std::array{
            std::array<float, 2>{-1, (mask & 1U) ? 1.0F : -1.0F}, std::array<float, 2>{2, (mask & 2U) ? 3.0F : -3.0F}, std::array<float, 2>{3, (mask & 4U) ? 1.0F : -1.0F}, std::array<float, 2>{0, 0}
        };
    });
    constexpr auto limits = std::to_array<std::array<std::array<float, 2>, 4>>(
        {{{{1, -2}, {2, -1}, {3, -0.0F}, {0, 0}}},
            {{{1, 2}, {2, 1}, {3, 0}, {0, 0}}},
            {{{1, -0.0F}, {2, -1}, {3, -2}, {0, 0}}},
            {{{1, 0}, {2, 1}, {3, 2}, {0, 0}}},
            {{{1, 0}, {2, 0}, {3, 0}, {0, 0}}},
            {{{1, 0}, {1, 0}, {1, 0}, {0, 0}}},
            {{{1, 1}, {2, -1}, {3, 1}, {0, 0}}},
            {{{-1, 0.3F}, {0, 0}, {1, 0}, {0, 0}}},
            {{{0.25F, 1}, {-1e6F, -1e6F}, {-2e6F, -1999999}, {0, 0}}},
            {{{2, 1}, {-1e6F, -1e6F}, {-2e6F, -1999999}, {0, 0}}}});
    observe(std::views::concat(signs, limits) | std::ranges::to<std::vector>(), [](const auto& curve, const auto& got) static { CHECK_THAT(got[0], WithinAbs(winding_reference(curve), 0)); });
}

TEST_CASE("A quadratic distance finds the global minimum even on a folded or collapsed segment", "[gpu][vector][bezier]") {
    constexpr std::array across{-3.0F, -0.125F, 0.0F, 0.1F, 0.15F, 3.0F};
    constexpr std::array above{-1.0F, 1.0F, 2.0F};
    const auto arch = std::views::indices(across.size() * above.size()) | std::views::transform([&](std::size_t index) {
        return std::array{std::array<float, 2>{-1, 0}, std::array<float, 2>{0, 2}, std::array<float, 2>{1, 0}, std::array{across[index / above.size()], above[index % above.size()]}};
    });
    constexpr auto degenerate =
        std::to_array<std::array<std::array<float, 2>, 4>>({{{{-1, 0}, {0, 0}, {1, 0}, {0, 2}}}, {{{2, 3}, {2, 3}, {2, 3}, {4, 4}}}, {{{-1, 0}, {1, 0}, {-1, 0}, {0.05F, 0.01F}}}});
    observe(std::views::concat(arch, degenerate) | std::ranges::to<std::vector>(), [](const auto& curve, const auto& got) static {
        REQUIRE(std::isfinite(got[1]));
        CHECK_THAT(double(got[1]), WithinAbs(distance_reference(curve), 1e-5));
    });
}

}
