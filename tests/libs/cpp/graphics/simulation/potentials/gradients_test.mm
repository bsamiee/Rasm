#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <cmath>
#include <vector>

#include "../library.hpp"
#include "graphics/simulation/potentials/gradients.h"

namespace {

using Catch::Matchers::RangeEquals;
using test::simulation::done;
using test::simulation::Library;

// --- [FIXTURES] ------------------------------------------------------------------------

struct Pictures : Library {
    auto drawn(auto value) const -> id<MTLTexture> {
        return filled(131U, 97U, [&](NSUInteger column, NSUInteger row) { return value(static_cast<float>(column) + 0.5F, static_cast<float>(row) + 0.5F); });
    }

    auto stored(id<MTLTexture> picture) const -> std::vector<float> { return test::metal::checked(gpu.read_texture<float>(picture)); }

    auto solved(simulation_potential potential) const -> std::vector<float> {
        const auto result = drawn([](float, float) static { return 0.0F; });
        potential.problem.pitch = 1.0F;
        potential.problem.channels = 1U;
        potential.problem.cycles = 12U;
        potential.result = result;
        done(simulation_potential_solve, held.get(), &potential, scheduling_pace_shared);
        return stored(result);
    }
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(Pictures, "a dome over a disc is the paraboloid of its curvature", "[native][gpu][simulation]") {
    constexpr auto radius = 40.0F;
    const auto beyond = [](float x, float y) static { return std::hypot(x - 65.5F, y - 48.5F); };
    const auto mask = drawn([&](float x, float y) { return std::clamp(0.5F + radius - beyond(x, y), 0.0F, 1.0F); });
    const auto expected = drawn([&](float x, float y) { return std::max(1.0F - std::pow(beyond(x, y) / radius, 2.0F), 0.0F); });
    const auto dome = solved({.problem = {.load = {-4.0F / (radius * radius), 0.0F, 0.0F, 0.0F}}, .mask = mask});
    CHECK_THAT(dome, RangeEquals(stored(expected), [](float found, float stated) static { return std::abs(found - stated) < 0.03F; }));
}

TEST_CASE_METHOD(Pictures, "a hole filled from another picture keeps its changes and meets the rim", "[native][gpu][simulation]") {
    const auto detail = [](float x, float y) static { return std::sin(0.4F * x) * std::cos(0.3F * y); };
    const auto whole = [&](float x, float y) { return detail(x, y) + 3.0F + 0.02F * x - 0.01F * y; };
    const auto inside = [](float x, float y) static { return std::abs(x - 70.0F) < 25.0F && std::abs(y - 50.0F) < 30.0F; };
    const auto guide = drawn(detail);
    const auto mask = drawn([&](float x, float y) { return inside(x, y) ? 1.0F : 0.0F; });
    const auto rim = drawn([&](float x, float y) { return inside(x, y) ? 0.0F : whole(x, y); });
    CHECK_THAT(solved({.guide = guide, .mask = mask, .held = rim}), RangeEquals(stored(drawn(whole)), [](float found, float stated) static { return std::abs(found - stated) < 0.01F; }));
}

}
