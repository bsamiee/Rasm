#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <functional>
#include <ranges>
#include <vector>

#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/filters/downsampling.h"
}

namespace imaging {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

struct Level {
    NSUInteger width;
    NSUInteger height;
    std::vector<std::array<float, 4>> texels;
};

auto halved(const Image& image, const Level& finer) -> Level {
    const auto width = std::max<NSUInteger>(finer.width / 2U, 1U);
    const auto height = std::max<NSUInteger>(finer.height / 2U, 1U);
    const Image level{.gpu = image.gpu, .extent = MTLSizeMake(width, height, 1U)};
    return {.width = width, .height = height, .texels = level.pass("imaging_downsample", {image.plane(finer.texels, finer.width)}, {image.uniform(Imaging_downsample{.restraint = 0.0F})})};
}

auto light(const Level& level, auto place) -> double {
    return std::ranges::fold_left(
        std::views::indices(level.texels.size()), 0.0, [&](double sum, std::size_t at) { return sum + double{level.texels[at][0]} * std::invoke(place, static_cast<double>(at % level.width) + 0.5); });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Every halving keeps the light of a lamp and its place, wherever in a texel it stands", "[gpu][filters]") {
    const auto width = GENERATE(256UZ, 330UZ);
    const auto lamp = GENERATE(0UZ, 1UZ, 5UZ, range(144UZ, 177UZ, 3UZ));
    CAPTURE(width, lamp);
    constexpr auto height = 64UZ;
    with_image(width, height, [&](const Image& image) {
        Level start{.width = width, .height = height, .texels = std::vector<std::array<float, 4>>(width * height)};
        start.texels[height / 2U * width + lamp] = {1.0F, 1.0F, 1.0F, 1.0F};
        const auto levels = std::ranges::fold_left(std::views::indices(4), std::vector{start}, [&](std::vector<Level> held, int) {
            held.push_back(halved(image, held.back()));
            return held;
        });
        std::ranges::for_each(levels | std::views::drop(1), [&](const Level& level) {
            const auto texel = static_cast<double>(width) / static_cast<double>(level.width);
            const auto whole = light(level, [](double) static { return 1.0; });
            CHECK_THAT(whole * texel * static_cast<double>(height) / static_cast<double>(level.height), Catch::Matchers::WithinRel(1.0, 0.005));
            CHECK_THAT(light(level, std::identity{}) / whole, Catch::Matchers::WithinAbs((static_cast<double>(lamp) + 0.5) / texel, lamp < 144UZ ? 1.0 : 0.15));
        });
    });
}

}
