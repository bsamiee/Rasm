#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>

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
    constexpr auto width = 5UZ;
    constexpr auto height = 3UZ;
    with_image(width, height, [&](const Image& image) {
        const auto narrow = [](std::size_t x, std::size_t y) static { return std::array{0.125F * static_cast<float>(1UZ + x), 0.25F * static_cast<float>(y), 0.875F, 1.0F}; };
        const auto wide = [](std::size_t x, std::size_t y) static { return std::array{0.75F, 0.125F * static_cast<float>(height - y), 0.25F * static_cast<float>(x), 0.25F}; };
        const Ghost_copies settings{.count = count, .first = 1, .last = 1, .modulation = static_cast<float>(colored), .shift = 0};
        const auto actual = image.pass("ghost_copies", {image.plane(width, height, narrow), image.plane(width, height, wide)}, {image.uniform(settings)});
        REQUIRE(actual.size() == width * height);
        image.each_pixel(actual, [&](std::size_t x, std::size_t y, const auto& observed) {
            CAPTURE(x, y);
            const auto dx = static_cast<double>(2 * x + 1) / width - 1;
            const auto dy = static_cast<double>(2 * y + 1) / height - 1;
            const auto fade = std::max(0.0, 1 - dx * dx - dy * dy);
            const auto light = [&, near = narrow(x, y), far = wide(x, y)](int channel) {
                const auto lane = static_cast<std::size_t>(channel);
                const auto copies = colored ? (count + 2 - channel) / 3 : count;
                const auto mean = colored ? channel + 1.5 * (copies - 1) : 0.5 * (count - 1);
                return copies == 0 ? 0.0 : fade * copies * std::lerp(double(near[lane]), double(far[lane]), mean / std::max(1, count - 1)) / count;
            };
            CHECK_THAT(observed, Catch::Matchers::RangeEquals(std::array{light(0), light(1), light(2), 0.0}, test::Tolerance{1e-6}));
        });
    });
}

}
