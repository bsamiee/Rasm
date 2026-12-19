#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <ranges>
#include <utility>
#include <vector>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

extern "C" {
#include "graphics/imaging/optics/bloom.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Ghost copies average the narrow and wide sources with cyclic color within the image ellipse", "[gpu][optics]") {
    const auto count = GENERATE(0, 1, 2, 5);
    const auto colored = GENERATE(false, true);
    CAPTURE(count, colored);
    @autoreleasepool {
        constexpr auto width = 5UZ;
        constexpr auto height = 3UZ;
        const auto cells = std::views::indices(width * height) | std::views::transform([](std::size_t at) static { return std::pair{at / width, at % width}; });
        const auto narrow = cells | std::views::transform([](const auto cell) static {
            const auto [y, x] = cell;
            return std::array{0.125F * static_cast<float>(1UZ + x), 0.25F * static_cast<float>(y), 0.875F, 1.0F};
        }) | std::ranges::to<std::vector>();
        const auto wide = cells | std::views::transform([](const auto cell) static {
            const auto [y, x] = cell;
            return std::array{0.75F, 0.125F * static_cast<float>(height - y), 0.25F * static_cast<float>(x), 0.25F};
        }) | std::ranges::to<std::vector>();
        const Image image{.extent = MTLSizeMake(width, height, 1)};
        const Ghost_copies settings{.count = count, .first = 1, .last = 1, .modulation = colored ? 1.0F : 0.0F, .shift = 0};
        const auto actual = test::metal::rgba32f_pass(image.gpu,
            {.entry = "ghost_copies",
                .grid = image.extent,
                .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{settings}))}},
                .textures = {{.index = 1, .texture = image.plane(narrow, width)}, {.index = 2, .texture = image.plane(wide, width)}}});
        REQUIRE(actual.size() == narrow.size());
        std::ranges::for_each(cells, [&](const auto cell) {
            const auto [y, x] = cell;
            const auto at = y * width + x;
            CAPTURE(x, y);
            const auto dx = static_cast<double>(2 * x + 1) / static_cast<double>(width) - 1;
            const auto dy = static_cast<double>(2 * y + 1) / static_cast<double>(height) - 1;
            const auto fade = std::max(0.0, 1 - dx * dx - dy * dy);
            const auto light = [&](int channel) {
                const auto lane = static_cast<std::size_t>(channel);
                const auto narrow_light = static_cast<double>(narrow[at][lane]);
                const auto wide_light = static_cast<double>(wide[at][lane]);
                const auto copies = colored ? (count + 2 - channel) / 3 : count;
                const auto mean_copy = colored ? channel + 1.5 * (copies - 1) : 0.5 * (count - 1);
                const auto wide_share = mean_copy / std::max(1, count - 1);
                return count == 0 ? 0.0 : fade * copies * ((1 - wide_share) * narrow_light + wide_share * wide_light) / count;
            };
            const std::array expected{light(0), light(1), light(2), 0.0};
            CHECK_THAT(actual[at], Catch::Matchers::RangeEquals(expected, test::Tolerance{1e-6}));
        });
    }
}

}
