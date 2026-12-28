#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>

#include "graphics/imaging/print/copying.h"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A photocopier spreads a dot evenly in every direction", "[gpu][print]") {
    @autoreleasepool {
        constexpr std::uint32_t side = 64U;
        constexpr float texel = 5.0e-5F;
        constexpr float radius = 4.0F;
        const Imaging_copy_run run{
            .machine = {.texel_size = texel, .blur = 4.0F * texel, .exposure = 0.5F, .contrast = 1.0F, .drum_length = 0.1F, .supply = 1.0F, .enlargement = 1.0F},
            .copies = 1U,
            .columns = side,
            .rows = side
        };
        const test::metal::Operation_stage stage{side, side};
        const auto dot = stage.plane([](std::uint32_t column, std::uint32_t row) static {
            constexpr float middle = 0.5F * (static_cast<float>(side) - 1.0F);
            const float light = std::hypot(static_cast<float>(column) - middle, static_cast<float>(row) - middle) > radius ? 1.0F : 0.0F;
            return std::array{light, light, light, 1.0F};
        });
        const auto copy = stage.picture(imaging_copy_plan, run, imaging_copy_role_picture, {{.role = imaging_copy_role_original, .object = dot}});
        const auto at = [&](std::size_t across, std::size_t down) { return copy[(side * (side / 2U + down)) + (side / 2U) + across]; };
        CHECK(at(0U, 0U)[0] < at(4U, 3U)[0]);
        CHECK(at(4U, 3U)[0] < at(12U, 12U)[0]);
        CHECK_THAT(at(5U, 1U), Catch::Matchers::RangeEquals(at(4U, 3U), test::Tolerance{0.02}));
        CHECK_THAT(at(3U, 4U), Catch::Matchers::RangeEquals(at(4U, 3U), test::Tolerance{0.02}));
    }
}

}
