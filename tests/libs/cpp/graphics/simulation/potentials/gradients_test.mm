#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <initializer_list>
#include <vector>

#include "graphics/simulation/potentials/gradients.h"
#include "metal/operation.hpp"

namespace {

using Catch::Matchers::RangeEquals;

// --- [FIXTURES] ------------------------------------------------------------------------

struct Pictures : test::metal::Operation_stage {
    Pictures()
        : Operation_stage{131U, 97U, SIMULATION_SHADERS} {}

    auto drawn(auto value) const -> id<MTLTexture> {
        return filled(size, MTLPixelFormatR32Float, [&](std::uint32_t column, std::uint32_t row) { return value(static_cast<float>(column) + 0.5F, static_cast<float>(row) + 0.5F); });
    }

    auto solved(float load, std::initializer_list<test::metal::Supplied> supplied) const -> std::vector<float> {
        const auto result = target(MTLPixelFormatR32Float);
        const simulation_potential_problem problem{.load = {load, 0.0F, 0.0F, 0.0F}, .pitch = 1.0F, .channels = 1U, .cycles = 12U};
        run(simulation_potential_plan, problem, {.role = simulation_potential_role_result, .object = result}, supplied);
        return texels<float>(result);
    }
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(Pictures, "a dome over a disc is the paraboloid of its curvature", "[native][gpu][simulation]") {
    constexpr auto radius = 40.0F;
    const auto beyond = [](float x, float y) static { return std::hypot(x - 65.5F, y - 48.5F); };
    const auto mask = drawn([&](float x, float y) { return std::clamp(0.5F + radius - beyond(x, y), 0.0F, 1.0F); });
    const auto expected = drawn([&](float x, float y) { return std::max(1.0F - std::pow(beyond(x, y) / radius, 2.0F), 0.0F); });
    CHECK_THAT(solved(-4.0F / (radius * radius), {{simulation_potential_role_mask, mask}}),
        RangeEquals(texels<float>(expected), [](float found, float stated) static { return std::abs(found - stated) < 0.03F; }));
}

TEST_CASE_METHOD(Pictures, "a hole filled from another picture keeps its changes and meets the rim", "[native][gpu][simulation]") {
    const auto detail = [](float x, float y) static { return std::sin(0.4F * x) * std::cos(0.3F * y); };
    const auto whole = [&](float x, float y) { return detail(x, y) + 3.0F + 0.02F * x - 0.01F * y; };
    const auto inside = [](float x, float y) static { return std::abs(x - 70.0F) < 25.0F && std::abs(y - 50.0F) < 30.0F; };
    const auto guide = drawn(detail);
    const auto mask = drawn([&](float x, float y) { return inside(x, y) ? 1.0F : 0.0F; });
    const auto rim = drawn([&](float x, float y) { return inside(x, y) ? 0.0F : whole(x, y); });
    CHECK_THAT(solved(0.0F, {{simulation_potential_role_guide, guide}, {simulation_potential_role_mask, mask}, {simulation_potential_role_held, rim}}),
        RangeEquals(texels<float>(drawn(whole)), [](float found, float stated) static { return std::abs(found - stated) < 0.01F; }));
}

}
