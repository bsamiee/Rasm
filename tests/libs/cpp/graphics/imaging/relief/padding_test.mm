#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>

#include "graphics/imaging/relief/padding.h"
#include "metal/operation.hxx"

namespace imaging {

using test::metal::Supplied;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Padding copies every plane from the nearest covered texel within its reach and leaves texels without one", "[gpu][relief]") {
    constexpr auto width = 8U;
    constexpr std::array donors{0U, 0U, 0U, 3U, 4U, 5U, 15U, 15U, 0U, 0U, 10U, 11U, 12U, 15U, 15U, 15U};
    @autoreleasepool {
        const test::metal::Operation_stage stage{width, 2U};
        const auto numbered = [&](float scale) { return stage.plane([scale](std::uint32_t x, std::uint32_t y) { return std::array{scale * static_cast<float>(y * width + x), 0.0F, 0.0F, 1.0F}; }); };
        const auto mask = stage.plane([](std::uint32_t x, std::uint32_t y) static { return std::array{x + y == 0U || x + y == width ? 1.0F : 0.0F, 0.0F, 0.0F, 1.0F}; });
        const auto first = stage.plane(stage.size);
        const auto second = stage.plane(stage.size);
        stage.run(imaging_padding_plan,
            imaging_padding{.threshold = 0.5F, .reach = 2U},
            std::array{Supplied{.role = imaging_padding_role_padded, .object = first}, Supplied{.role = imaging_padding_role_padded + 1U, .object = second}},
            std::array{
                Supplied{.role = imaging_padding_role_mask, .object = mask},
                Supplied{.role = imaging_padding_role_planes, .object = numbered(1.0F)},
                Supplied{.role = imaging_padding_role_planes + 1U, .object = numbered(-2.0F)}
            });
        const auto copied = test::metal::Operation_stage::texels(first);
        const auto scaled = test::metal::Operation_stage::texels(second);
        std::ranges::for_each(std::views::indices(donors.size()), [&](std::size_t at) {
            CAPTURE(at);
            CHECK_THAT(copied[at][0], Catch::Matchers::WithinAbs(donors[at], 0));
            CHECK_THAT(scaled[at][0], Catch::Matchers::WithinAbs(-2.0 * donors[at], 0));
        });
    }
}

}
