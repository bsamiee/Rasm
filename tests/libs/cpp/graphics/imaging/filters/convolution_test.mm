#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <vector>

#include "graphics/imaging/filters/convolution.h"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A filter weighs each clamped neighbor by the tap at its offset, up to the most taps it may hold", "[gpu][filters]") {
    constexpr std::int32_t width = 5;
    constexpr std::int32_t height = 3;
    constexpr std::uint32_t most = imaging_convolution_tap_limit;
    const auto [filter, twist] = GENERATE(table<imaging_correlation_filter, std::uint32_t>(
        {{{.width = 3U, .height = 2U, .left = -1, .top = 0}, 0U},
            {{.width = 3U, .height = 2U, .left = -1, .top = 0}, 5U},
            {{.width = most, .height = 1U, .left = -3, .top = 1}, 5U},
            {{.width = 1U, .height = most, .left = 1, .top = -16'380}, 5U}}));
    CAPTURE(filter.width, filter.height, twist);
    const auto taps = filter.width * filter.height;
    const auto weight = [&](std::uint32_t tap) {
        const auto row = tap / filter.width;
        return static_cast<float>(((tap % filter.width % 7U - 2.0) * (row + 1.0) + twist * (tap % 4U)) / taps);
    };
    const auto weights = std::views::indices(taps) | std::views::transform(weight) | std::ranges::to<std::vector>();
    const auto level = [](std::int32_t x, std::int32_t y) static { return x + (2 * width * y); };
    @autoreleasepool {
        const test::metal::Operation_stage stage{std::uint32_t{width}, std::uint32_t{height}};
        const auto picture = stage.plane([&](std::uint32_t x, std::uint32_t y) {
            const auto value = static_cast<float>(level(static_cast<std::int32_t>(x), static_cast<std::int32_t>(y)));
            return std::array{value, 2 * value, -value, 1.0F};
        });
        const imaging_correlation correlation{
            .filters = &filter,
            .filter_count = 1U,
            .weights = weights.data(),
            .weight_count = weights.size(),
            .joining = imaging_correlation_joining_sum,
            .gain = 2.0F,
            .across = shading_texture_wrap_clamp,
            .down = shading_texture_wrap_clamp
        };
        const auto actual = stage.picture(imaging_correlation_plan, correlation, imaging_correlation_role_answer, {{.role = imaging_correlation_role_picture, .object = picture}});
        std::ranges::for_each(std::views::indices(std::int32_t{width * height}), [&](std::int32_t at) {
            const auto x = at % width;
            const auto y = at / width;
            CAPTURE(x, y);
            const auto summed = [&](auto seen) {
                return 2.0 * std::ranges::fold_left(std::views::indices(static_cast<std::int32_t>(taps)), 0.0, [&](double sum, std::int32_t tap) {
                    const auto column = std::clamp(x + filter.left + tap % static_cast<std::int32_t>(filter.width), 0, width - 1);
                    const auto row = std::clamp(y + filter.top + tap / static_cast<std::int32_t>(filter.width), 0, height - 1);
                    return sum + double{weights[static_cast<std::size_t>(tap)]} * seen(column, row);
                });
            };
            const auto light = summed(level);
            const auto coverage = summed([](std::int32_t, std::int32_t) static { return 1; });
            CHECK_THAT(actual[static_cast<std::size_t>(at)], Catch::Matchers::RangeEquals(std::array{light, 2 * light, -light, coverage}, test::Tolerance{.absolute = 1e-4, .relative = 1e-5}));
        });
    }
}

}
