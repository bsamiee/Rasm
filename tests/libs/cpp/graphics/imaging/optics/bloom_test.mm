#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <cstddef>
#include <ranges>
#include <span>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

extern "C" {
#include "graphics/imaging/optics/bloom.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Ghost copies span the narrow to wide sources from the first copy to the last", "[gpu][optics]") {
    const auto count = GENERATE(1, 2);
    CAPTURE(count);
    const Image image{.extent = MTLSizeMake(3, 1, 1)};
    constexpr std::array narrow{std::array{0.25F, 0.5F, 0.75F, 1.0F}, std::array{0.5F, 0.25F, 1.0F, 1.0F}, std::array{0.75F, 1.0F, 0.25F, 1.0F}};
    constexpr std::array wide{std::array{1.0F, 0.0F, 0.5F, 1.0F}, std::array{0.0F, 0.75F, 0.5F, 1.0F}, std::array{0.5F, 0.5F, 0.0F, 1.0F}};
    const Ghost_copies settings{.count = count, .first = 1, .last = 1, .modulation = 0, .shift = 0};
    const auto actual = test::metal::rgba32f_pass(image.gpu,
        {.entry = "ghost_copies",
            .grid = image.extent,
            .buffers = {{.index = 0, .buffer = checked(image.gpu.upload(std::array{settings}))}},
            .textures = {{.index = 1, .texture = image.plane(narrow, 3)}, {.index = 2, .texture = image.plane(wide, 3)}}});
    const auto expected = std::views::indices(3) | std::views::transform([&](int channel) {
        const auto at = static_cast<std::size_t>(channel);
        return count == 1 ? narrow[1][at] : (narrow[1][at] + wide[1][at]) / 2;
    });
    CHECK_THAT(std::span{actual[1]}.first<3>(), Catch::Matchers::RangeEquals(expected, test::Tolerance{1e-6}));
    CHECK(actual[1][3] == 0.0F);
}

}
