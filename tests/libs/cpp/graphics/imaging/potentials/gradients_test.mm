#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <initializer_list>
#include <vector>

#include "graphics/imaging/potentials/gradients.h"
#include "metal/bindings.hxx"
#include "metal/buffer.hxx"
#include "metal/operation.hxx"

namespace {

using Catch::Matchers::RangeEquals;
using test::metal::Operation_stage;
using test::metal::Supplied;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t width = 131U;
constexpr std::uint32_t height = 97U;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto centered(auto value) {
    return [value](std::uint32_t column, std::uint32_t row) { return value(static_cast<float>(column) + 0.5F, static_cast<float>(row) + 0.5F); };
}

// --- [FIXTURES] ------------------------------------------------------------------------

auto solved(const Operation_stage& stage, float load, std::initializer_list<Supplied> supplied) -> std::vector<float> {
    return stage.picture<float>(
        imaging_poisson_plan, imaging_poisson_problem{.load = {load, 0.0F, 0.0F, 0.0F}, .pitch = {1.0F, 1.0F}, .channels = 1U, .cycles = 12U}, imaging_poisson_role_result, supplied);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a dome over a disc is the paraboloid of its curvature", "[gpu][potentials]") {
    constexpr auto radius = 40.0F;
    const auto beyond = [](float x, float y) static { return std::hypot(x - 65.5F, y - 48.5F); };
    const auto expected = test::metal::sampled(width, height, centered([&](float x, float y) { return std::max(1.0F - std::pow(beyond(x, y) / radius, 2.0F), 0.0F); }));
    test::metal::with_stage(width, height, [&](const Operation_stage& stage) {
        const auto mask = stage.plane(centered([&](float x, float y) { return std::clamp(0.5F + radius - beyond(x, y), 0.0F, 1.0F); }));
        CHECK_THAT(solved(stage, -4.0F / (radius * radius), {{.role = imaging_poisson_role_mask, .object = mask}}),
            RangeEquals(expected, [](float found, float stated) static { return std::abs(found - stated) < 0.03F; }));
    });
}

TEST_CASE("a hole filled from another picture keeps its changes and meets the rim", "[gpu][potentials]") {
    const auto detail = [](float x, float y) static { return std::sin(0.4F * x) * std::cos(0.3F * y); };
    const auto whole = [&](float x, float y) { return detail(x, y) + 3.0F + 0.02F * x - 0.01F * y; };
    const auto inside = [](float x, float y) static { return std::abs(x - 70.0F) < 25.0F && std::abs(y - 50.0F) < 30.0F; };
    const auto expected = test::metal::sampled(width, height, centered(whole));
    test::metal::with_stage(width, height, [&](const Operation_stage& stage) {
        const auto guide = stage.plane(centered(detail));
        const auto mask = stage.plane(centered([&](float x, float y) { return inside(x, y) ? 1.0F : 0.0F; }));
        const auto rim = stage.plane(centered([&](float x, float y) { return inside(x, y) ? 0.0F : whole(x, y); }));
        CHECK_THAT(
            solved(stage, 0.0F, {{.role = imaging_poisson_role_guide, .object = guide}, {.role = imaging_poisson_role_mask, .object = mask}, {.role = imaging_poisson_role_held, .object = rim}}),
            RangeEquals(expected, [](float found, float stated) static { return std::abs(found - stated) < 0.01F; }));
    });
}
