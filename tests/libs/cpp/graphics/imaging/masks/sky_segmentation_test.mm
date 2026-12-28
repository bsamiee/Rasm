#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>

#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/masks/sky_segmentation.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A matte tells a white sky from a white wall of the same color", "[gpu][masks]") {
    constexpr std::uint32_t side = 64U;
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        const auto picture = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{0.8F, 0.8F, 0.8F, 1.0F}; });
        const auto marked = stage.plane({2U, 1U}, [](std::uint32_t x, std::uint32_t) static { return std::array{x == 0U ? 1.0F : 0.0F, 0.0F, 0.0F, 1.0F}; });
        const auto found =
            stage.picture(imaging_sky_plan, imaging_sky{.band = 0.14F, .retention = 1.0F}, imaging_sky_role_sky, {{imaging_sky_role_picture, picture}, {imaging_sky_role_matte, marked}});
        auto decided = std::views::indices(side * side) | std::views::filter([](std::uint32_t at) static { return at % side < 14U || at % side >= 50U; });
        std::ranges::for_each(decided, [&](std::uint32_t at) {
            CAPTURE(at % side, at / side);
            CHECK_THAT(double{found[at][0]}, Catch::Matchers::WithinAbs(at % side < 14U ? 1.0 : 0.0, 1e-3));
        });
    }
}

TEST_CASE("A picture larger than the analysis gives its sky at full size", "[gpu][masks]") {
    constexpr std::uint32_t width = 1400U;
    constexpr std::uint32_t height = 1300U;
    constexpr std::array sky{0.15F, 0.3F, 0.7F, 1.0F};
    constexpr std::array ground{0.25F, 0.12F, 0.05F, 1.0F};
    @autoreleasepool {
        const test::metal::Operation_stage stage{width, height};
        const auto picture = stage.plane([=](std::uint32_t, std::uint32_t y) { return y < height / 2U ? sky : ground; });
        const auto found = stage.picture(imaging_sky_plan, imaging_sky{.band = 0.14F, .retention = 0.5F}, imaging_sky_role_sky, {{imaging_sky_role_picture, picture}});
        const auto at = [&](std::uint32_t x, std::uint32_t y) { return found[std::size_t{y} * width + x][0]; };
        CHECK_THAT(at(700U, 300U), Catch::Matchers::WithinAbs(1.0, 1e-3));
        CHECK_THAT(at(200U, 1000U), Catch::Matchers::WithinAbs(0.0, 1e-3));
    }
}

}
