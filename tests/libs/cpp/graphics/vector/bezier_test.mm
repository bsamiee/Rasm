#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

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

#include "../shading/dispatch.hpp"

namespace {

using Catch::Matchers::WithinAbs;
using shading::probe;

// --- [CONSTANTS] -----------------------------------------------------------------------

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
    return std::ranges::fold_left(std::views::indices(samples) | std::views::transform([&](int step) {
        return line_winding(bezier_at(curve, double(step) / samples) - origin, bezier_at(curve, double(step + 1) / samples) - origin);
    }),
        0,
        std::plus{});
};

constexpr auto distance_reference = [](const std::array<std::array<float, 2>, 4>& curve) static {
    const auto target = complex_point(curve[3]);
    const auto dist_sq = [&](double param) { return std::norm(bezier_at(curve, param) - target); };
    const auto best = std::ranges::min(std::views::indices(samples + 1), {}, [&](int step) { return dist_sq(double(step) / samples); });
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

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Quadratic winding agrees with independent polyline crossings including half-open vertices", "[gpu][shading][bezier]") {
    const auto signs = std::views::indices(8U) | std::views::transform([](unsigned mask) {
        return std::array{
            std::array<float, 2>{-1, (mask & 1U) ? 1.0F : -1.0F}, std::array<float, 2>{2, (mask & 2U) ? 3.0F : -3.0F}, std::array<float, 2>{3, (mask & 4U) ? 1.0F : -1.0F}, std::array<float, 2>{0, 0}
        };
    });
    constexpr std::array directions{-1.0F, 1.0F};
    const auto vertices = std::views::indices(directions.size() * directions.size()) | std::views::transform([&directions](std::size_t index) {
        const auto direction = directions[index / directions.size()];
        const auto elevation = directions[index % directions.size()];
        return std::array{std::array{1.0F, elevation * (1 - direction)}, std::array{2.0F, elevation}, std::array{3.0F, elevation * (1 + direction)}, std::array<float, 2>{}};
    });
    const std::array limits{
        std::array{std::array<float, 2>{1, 0}, std::array<float, 2>{2, 0}, std::array<float, 2>{3, 0}, std::array<float, 2>{0, 0}},
        std::array{std::array<float, 2>{1, 0}, std::array<float, 2>{1, 0}, std::array<float, 2>{1, 0}, std::array<float, 2>{0, 0}},
        std::array{std::array<float, 2>{1, 1}, std::array<float, 2>{2, -1}, std::array<float, 2>{3, 1}, std::array<float, 2>{0, 0}},
        std::array{std::array<float, 2>{-1, 0.3F}, std::array<float, 2>{0, 0}, std::array<float, 2>{1, 0}, std::array<float, 2>{0, 0}}
    };
    constexpr std::array starts{0.25F, 2.0F};
    const auto steep =
        starts | std::views::transform([](float start) static { return std::array{std::array{start, 1.0F}, std::array{-1e6F, -1e6F}, std::array{-2e6F, -1999999.0F}, std::array<float, 2>{}}; });
    const auto curves = std::views::concat(signs, vertices, limits, steep) | std::ranges::to<std::vector<std::array<std::array<float, 2>, 4>>>();
    const auto actual = probe<std::array<float, 2>>("bezier_probe", curves.size(), curves);
    std::ranges::for_each(std::views::zip(curves, actual), [](const auto& entry) static {
        const auto [curve, got] = entry;
        CAPTURE(curve);
        CHECK_THAT(got[0], WithinAbs(winding_reference(curve), 0));
    });
}

TEST_CASE("A quadratic distance finds the global minimum even on a folded or collapsed segment", "[gpu][shading][bezier]") {
    constexpr std::array across{-3.0F, -0.125F, 0.0F, 0.1F, 0.15F, 3.0F};
    constexpr std::array above{-1.0F, 1.0F, 2.0F};
    const auto arch = std::views::indices(across.size() * above.size()) | std::views::transform([&](std::size_t index) {
        return std::array{std::array<float, 2>{-1, 0}, std::array<float, 2>{0, 2}, std::array<float, 2>{1, 0}, std::array{across[index / above.size()], above[index % above.size()]}};
    });
    const std::array degenerate{
        std::array{std::array<float, 2>{-1, 0}, std::array<float, 2>{0, 0}, std::array<float, 2>{1, 0}, std::array<float, 2>{0, 2}},
        std::array{std::array<float, 2>{2, 3}, std::array<float, 2>{2, 3}, std::array<float, 2>{2, 3}, std::array<float, 2>{4, 4}},
        std::array{std::array<float, 2>{-1, 0}, std::array<float, 2>{1, 0}, std::array<float, 2>{-1, 0}, std::array<float, 2>{0.05F, 0.01F}}
    };
    const auto curves = std::views::concat(arch, degenerate) | std::ranges::to<std::vector<std::array<std::array<float, 2>, 4>>>();
    const auto actual = probe<std::array<float, 2>>("bezier_probe", curves.size(), curves);
    std::ranges::for_each(std::views::zip(curves, actual), [](const auto& entry) static {
        const auto [curve, got] = entry;
        CAPTURE(curve);
        REQUIRE(std::isfinite(got[1]));
        CHECK_THAT(double(got[1]), WithinAbs(distance_reference(curve), 1e-5));
    });
}

}
