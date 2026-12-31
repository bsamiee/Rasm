#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include "graphics/imaging/filters/guided.h"
#include "metal/operation.hxx"

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A guided average evens a ripple and keeps the edge between two colors of equal light", "[gpu][filters]") {
    constexpr std::uint32_t side = 64U;
    test::metal::with_stage(side, side, [](const test::metal::Operation_stage& stage) static {
        constexpr packed_float3 weights{.x = 0.2126F, .y = 0.7152F, .z = 0.0722F};
        constexpr float green = weights.x / weights.y;
        constexpr float ripple = 0.05F;
        const auto source = stage.plane([](std::uint32_t x, std::uint32_t) static {
            const float level = x % 2U == 0U ? 1.0F + ripple : 1.0F - ripple;
            return x < side / 2U ? std::array{level, 0.0F, 0.0F, 1.0F} : std::array{0.0F, green * level, 0.0F, 1.0F};
        });
        const imaging_guided_filter filter{.guide = {.light = {.rgb = weights}, .color = 1.0F}, .tolerance = 0.1F, .radius = 8U, .reduction = 1U};
        const auto actual = stage.picture(imaging_guided_filter_plan, filter, imaging_guided_role_smoothed, {{.role = imaging_guided_role_picture, .object = source}});
        const auto at = [&](std::uint32_t x) { return actual[std::size_t{side / 2U} * side + x]; };
        const auto last_red = at(side / 2U - 1U);
        const auto first_green = at(side / 2U);
        CHECK_THAT(last_red[0], Catch::Matchers::WithinRel(1.0F, 0.1F));
        CHECK_THAT(last_red[1], Catch::Matchers::WithinAbs(0.0, 0.03));
        CHECK_THAT(first_green[0], Catch::Matchers::WithinAbs(0.0, 0.05));
        CHECK_THAT(first_green[1], Catch::Matchers::WithinRel(green, 0.1F));
        CHECK(std::abs(at(16U)[0] - at(17U)[0]) < 0.5F * ripple);
    });
}

}
