#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <ranges>

#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/analysis/motion.h"
#include "graphics/imaging/analysis/presets.h"
#include "graphics/shading/motion.h"
}

namespace {

using Catch::Matchers::WithinAbs;
using test::metal::Operation_stage;
using test::metal::Picture_size;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr std::uint32_t side = 96U;

auto within(std::uint32_t width, std::uint32_t margin) {
    return std::views::indices(width * width) | std::views::filter([=](std::uint32_t at) { return std::max(at % width, at / width) < width - margin && std::min(at % width, at / width) >= margin; });
}

auto wall(double x, double y, double light = 1.0) -> std::array<float, 4> {
    return {
        static_cast<float>(light * (0.5 + 0.3 * std::sin(0.45 * x + 0.2 * y))),
        static_cast<float>(light * (0.5 + 0.3 * std::sin(0.4 * y - 0.15 * x))),
        static_cast<float>(light * (0.5 + 0.2 * std::cos(0.3 * (x + y)))),
        1.0F
    };
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Flow finds a shift below a pixel, in changed light and at half the size as well, and trusts it where both directions agree", "[gpu][analysis]") {
    const auto [across, down, gain] = GENERATE(table<double, double, double>({{0.0, 0.0, 1.0}, {1.25, -0.75, 1.0}, {-0.5, 1.5, 1.0}, {0.5, -0.25, 1.3}}));
    const auto halvings = GENERATE(0U, 1U);
    CAPTURE(across, down, gain, halvings);
    @autoreleasepool {
        const Operation_stage stage{side, side};
        auto flow = imaging_flow_footage;
        flow.steps = 6U;
        flow.halvings = halvings;
        const Picture_size found{.width = side >> halvings, .height = side >> halvings};
        const auto vectors = stage.picture(imaging_flow_plan,
            flow,
            imaging_flow_role_forward,
            {{.role = imaging_flow_role_first, .object = stage.plane([](std::uint32_t x, std::uint32_t y) static { return wall(x, y); })},
                {.role = imaging_flow_role_second, .object = stage.plane([&](std::uint32_t x, std::uint32_t y) { return wall(x - across, y - down, gain); })}},
            found);
        std::ranges::for_each(within(found.width, 12U >> halvings), [&](std::uint32_t at) {
            const auto& vector = vectors[at];
            CAPTURE(at % found.width, at / found.width, vector);
            CHECK_THAT(double{vector[0]}, WithinAbs(across / (1U << halvings), 0.1));
            CHECK_THAT(double{vector[1]}, WithinAbs(down / (1U << halvings), 0.1));
            CHECK(vector[2] == 1.0F);
        });
    }
}
