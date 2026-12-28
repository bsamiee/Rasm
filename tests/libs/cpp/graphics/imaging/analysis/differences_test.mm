#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cstdint>

#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/analysis/differences.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::uint32_t side = 32;
constexpr metal_packed_float3x2 together{.rows = {{1, 0}, {0, 1}, {0, 0}}};

auto edge(std::uint32_t place) {
    return [=](std::uint32_t x, std::uint32_t) { return x < place ? std::array{0.1F, 0.1F, 0.1F, 1.0F} : std::array{0.6F, 0.6F, 0.6F, 1.0F}; };
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("An edge moved by no more than the reach makes no difference, and a farther one shows which picture is lighter", "[gpu]") {
    const auto [first, second, light] = GENERATE(table<std::uint32_t, std::uint32_t, float>({{16, 18, 0}, {16, 22, -1}, {22, 16, 1}}));
    CAPTURE(first, second);
    const test::metal::Operation_stage stage{side, side};
    const imaging_difference settings{.alignment = together, .reach = 2};
    const auto pixels = stage.picture(imaging_difference_plan,
        settings,
        imaging_difference_role_picture,
        {{.role = imaging_difference_role_first, .object = stage.plane(edge(first))}, {.role = imaging_difference_role_second, .object = stage.plane(edge(second))}});
    const auto& between = pixels[(8U * side) + 17U];
    CHECK_THAT(pixels[(8U * side) + 4U][0], Catch::Matchers::WithinAbs(0, 1e-3));
    CHECK((between[0] > 0.1F) == (light != 0));
    CHECK(between[1] * light >= 0);
}

TEST_CASE("Pictures that show the same through an alignment are equal", "[gpu]") {
    const test::metal::Operation_stage stage{side, side};
    const imaging_difference mirrored{.alignment = {.rows = {{-1, 0}, {0, 1}, {1, 0}}}};
    const auto pixels = stage.picture(imaging_difference_plan,
        mirrored,
        imaging_difference_role_picture,
        {{.role = imaging_difference_role_first, .object = stage.plane(edge(10))},
            {.role = imaging_difference_role_second, .object = stage.plane([](std::uint32_t x, std::uint32_t y) static { return edge(10)(side - 1U - x, y); })}});
    CHECK_THAT(pixels[(8U * side) + 9U][0], Catch::Matchers::WithinAbs(0, 1e-3));
    CHECK_THAT(pixels[(8U * side) + 10U][0], Catch::Matchers::WithinAbs(0, 1e-3));
}

}
