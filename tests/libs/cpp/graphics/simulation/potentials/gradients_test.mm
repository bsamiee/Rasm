#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <ranges>
#include <span>
#include <vector>

#include "../library.hpp"
#include "graphics/simulation/potentials/gradients.h"

namespace {

using test::metal::checked;
using test::simulation::done;
using test::simulation::Library;

// --- [FIXTURES] ------------------------------------------------------------------------

struct Pictures : Library {
    static constexpr auto width = 131UZ;
    static constexpr auto height = 97UZ;

    static auto drawn(auto value) -> std::vector<float> {
        return std::views::indices(width * height) | std::views::transform([&](std::size_t at) {
            const auto row = at / width;
            return value(static_cast<float>(at % width) + 0.5F, static_cast<float>(row) + 0.5F);
        }) | std::ranges::to<std::vector>();
    }

    auto stored(const std::vector<float>& picture) const -> id<MTLTexture> { return texture(width, height, MTLPixelFormatR32Float, std::as_bytes(std::span{picture})); }

    auto solved(simulation_potential potential) const -> std::vector<float> {
        const auto result = stored(std::vector<float>(width * height));
        potential.problem.pitch = 1.0F;
        potential.problem.channels = 1U;
        potential.cycles = 12U;
        potential.result = result;
        done([&](void** error) { return simulation_potential_solve(held.get(), &potential, scheduling_pace_shared, error); });
        return checked(gpu.read_texture<float>(result));
    }

    static auto farthest(const std::vector<float>& found, const std::vector<float>& expected) -> float {
        return std::ranges::max(std::views::zip_transform([](float one, float other) static { return std::abs(one - other); }, found, expected));
    }
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(Pictures, "a dome over a disc is the paraboloid of its curvature", "[native][gpu][simulation]") {
    constexpr auto radius = 40.0F;
    const auto beyond = [](float x, float y) static { return std::hypot(x - 65.5F, y - 48.5F); };
    const auto mask = stored(drawn([&](float x, float y) { return std::clamp(0.5F + radius - beyond(x, y), 0.0F, 1.0F); }));
    const auto dome = solved({.problem = {.load = {-4.0F / (radius * radius), 0.0F, 0.0F, 0.0F}}, .mask = mask});
    CHECK(farthest(dome, drawn([&](float x, float y) { return std::max(1.0F - std::pow(beyond(x, y) / radius, 2.0F), 0.0F); })) < 0.03F);
}

TEST_CASE_METHOD(Pictures, "a hole filled from another picture keeps its changes and meets the rim", "[native][gpu][simulation]") {
    const auto detail = [](float x, float y) static { return std::sin(0.4F * x) * std::cos(0.3F * y); };
    const auto ramp = [](float x, float y) static { return 3.0F + 0.02F * x - 0.01F * y; };
    const auto guide = stored(drawn(detail));
    const auto expected = drawn([&](float x, float y) { return detail(x, y) + ramp(x, y); });
    const auto inside = [](float x, float y) static { return std::abs(x - 70.0F) < 25.0F && std::abs(y - 50.0F) < 30.0F; };
    const auto rim = stored(drawn([&](float x, float y) { return inside(x, y) ? 0.0F : detail(x, y) + ramp(x, y); }));
    const auto mask = stored(drawn([&](float x, float y) { return inside(x, y) ? 1.0F : 0.0F; }));
    const auto filled = solved({.guide = guide, .mask = mask, .held = rim});
    CHECK(farthest(filled, expected) < 0.01F);
}

}
