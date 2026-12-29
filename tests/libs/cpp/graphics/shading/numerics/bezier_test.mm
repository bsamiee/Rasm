#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <functional>
#include <ranges>
#include <vector>

#include "graphics/shading/dispatch.hxx"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Posed {
    std::array<std::array<float, 2>, 3> curve;
    std::array<float, 2> point;

    auto from_point() const {
        constexpr int samples = 10'000;
        const auto wide = [](const std::array<float, 2>& at) static { return simd_double2{static_cast<double>(at[0]), static_cast<double>(at[1])}; };
        return std::views::indices(samples + 1) | std::views::transform([origin = wide(point), start = wide(curve[0]), control = wide(curve[1]), end = wide(curve[2])](int step) {
            const double t = static_cast<double>(step) / samples;
            return (1 - t) * (1 - t) * start + 2 * (1 - t) * t * control + t * t * end - origin;
        });
    }
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(graphics::shading::Probes, "Quadratic winding agrees with the crossings of a polyline, vertices on the ray included", "[gpu][shading][numerics]") {
    auto curves = std::views::indices(8U) | std::views::transform([](unsigned above) static {
        return Posed{.curve = {{{-1, (above & 1U) != 0U ? 1.0F : -1.0F}, {2, (above & 2U) != 0U ? 3.0F : -3.0F}, {3, (above & 4U) != 0U ? 1.0F : -1.0F}}}, .point = {0, 0}};
    }) | std::ranges::to<std::vector>();
    curves.append_range(std::to_array<Posed>({
        {.curve = {{{1, -2}, {2, -1}, {3, -0.0F}}}, .point = {0, 0}},
        {.curve = {{{1, 2}, {2, 1}, {3, 0}}}, .point = {0, 0}},
        {.curve = {{{1, -0.0F}, {2, -1}, {3, -2}}}, .point = {0, 0}},
        {.curve = {{{1, 0}, {2, 1}, {3, 2}}}, .point = {0, 0}},
        {.curve = {{{1, 0}, {2, 0}, {3, 0}}}, .point = {0, 0}},
        {.curve = {{{1, 0}, {1, 0}, {1, 0}}}, .point = {0, 0}},
        {.curve = {{{1, 1}, {2, -1}, {3, 1}}}, .point = {0, 0}},
        {.curve = {{{-1, 0.3F}, {0, 0}, {1, 0}}}, .point = {0, 0}},
        {.curve = {{{0.25F, 1}, {-1e6F, -1e6F}, {-2e6F, -1999999}}}, .point = {0, 0}},
        {.curve = {{{2, 1}, {-1e6F, -1e6F}, {-2e6F, -1999999}}}, .point = {0, 0}},
    }));
    const auto crossed = [](simd_double2 start, simd_double2 end) static {
        const bool above = start.y > 0;
        return above != (end.y > 0) && (start.x * end.y - end.x * start.y) / (end.y - start.y) > 0 ? (above ? 1 : -1) : 0;
    };
    const auto found = probe<std::array<float, 2>>("bezier_probe", curves.size(), curves);
    std::ranges::for_each(std::views::zip(curves, found), [&](const auto& pair) {
        const auto& [posed, got] = pair;
        const auto winding = std::ranges::fold_left(posed.from_point() | std::views::adjacent_transform<2>(crossed), 0, std::plus{});
        CAPTURE(posed.curve);
        CHECK_THAT(got[0], Catch::Matchers::WithinAbs(winding, 0));
    });
}

TEST_CASE_METHOD(graphics::shading::Probes, "The nearest place on a quadratic is the nearest of all, on a folded or collapsed one too", "[gpu][shading][numerics]") {
    constexpr std::array across{-3.0F, -0.125F, 0.0F, 0.1F, 0.15F, 3.0F};
    constexpr std::array above{-1.0F, 1.0F, 2.0F};
    auto curves = graphics::shading::crossed([](float x, float y) static { return Posed{.curve = {{{-1, 0}, {0, 2}, {1, 0}}}, .point = {x, y}}; }, across, above);
    curves.append_range(std::to_array<Posed>({
        {.curve = {{{-1, 0}, {0, 0}, {1, 0}}}, .point = {0, 2}},
        {.curve = {{{2, 3}, {2, 3}, {2, 3}}}, .point = {4, 4}},
        {.curve = {{{-1, 0}, {1, 0}, {-1, 0}}}, .point = {0.05F, 0.01F}},
    }));
    const auto found = probe<std::array<float, 2>>("bezier_probe", curves.size(), curves);
    std::ranges::for_each(std::views::zip(curves, found), [](const auto& pair) static {
        const auto& [posed, got] = pair;
        const auto nearest = std::ranges::min(posed.from_point() | std::views::transform([](simd_double2 way) static { return simd_length_squared(way); }));
        CAPTURE(posed.curve, posed.point);
        CHECK_THAT(got[1], Catch::Matchers::WithinAbs(nearest, 1e-5));
    });
}

}
