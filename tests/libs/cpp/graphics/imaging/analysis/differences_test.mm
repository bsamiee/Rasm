#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cmath>
#include <cstdint>

#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/analysis/differences.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Grays differ by their step in Oklab lightness through an alignment, and an edge that moved no farther than the reach not at all", "[gpu]") {
    constexpr std::uint32_t side = 32U;
    constexpr std::uint32_t pixel = 8U * side + 17U;
    const auto [first, second, sign] = GENERATE(table<std::uint32_t, std::uint32_t, double>({{16U, 18U, 0.0}, {16U, 22U, -1.0}, {22U, 16U, 1.0}}));
    const auto mirrored = GENERATE(false, true);
    CAPTURE(first, second, mirrored);
    const auto edge = [](std::uint32_t place, bool turned) {
        return [=](std::uint32_t x, std::uint32_t) { return (turned ? side - 1U - x : x) < place ? std::array{0.1F, 0.1F, 0.1F, 1.0F} : std::array{0.6F, 0.6F, 0.6F, 1.0F}; };
    };
    const metal_packed_float3x2 alignment{.rows = {{mirrored ? -1.0F : 1.0F, 0.0F}, {0.0F, 1.0F}, {mirrored ? 1.0F : 0.0F, 0.0F}}};
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        const auto found = stage.picture(imaging_difference_plan,
            imaging_difference{.alignment = alignment, .reach = 2},
            imaging_difference_role_picture,
            {{.role = imaging_difference_role_first, .object = stage.plane(edge(first, false))}, {.role = imaging_difference_role_second, .object = stage.plane(edge(second, mirrored))}});
        const auto step = sign * (std::cbrt(0.6) - std::cbrt(0.1));
        CHECK_THAT(double{found[pixel][0]}, Catch::Matchers::WithinAbs(std::abs(step), 1e-3));
        CHECK_THAT(double{found[pixel][1]}, Catch::Matchers::WithinAbs(step, 1e-3));
    }
}

}
