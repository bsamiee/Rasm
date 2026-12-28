#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/masks/keying.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr imaging_screen_key whole{.backings = {{.x = 0.1F, .y = 0.7F, .z = 0.2F}}, .count = 1U, .light = {.x = 1.0F, .y = 0.5F, .z = 0.25F}, .balance = 0.5F, .backing = 1.0F, .spill = 1.0F};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Hair keyed by a clean plate keeps its coverage and loses the backing, bright or dim", "[gpu][masks]") {
    constexpr std::array plate{std::array{0.1F, 0.7F, 0.2F, 1.0F}, std::array{0.05F, 0.35F, 0.1F, 1.0F}};
    const auto coverage = GENERATE(0.0F, 0.25F, 1.0F);
    CAPTURE(coverage);
    with_image(plate.size(), 1, [&](const Image& image) {
        const auto clean = image.plane(plate, plate.size());
        auto key = whole;
        key.plate = std::bit_cast<metal_table_texture>(clean.gpuResourceID);
        const float hair = coverage * 0.5F;
        const auto before = [&](float backing) { return hair + (1.0F - coverage) * backing; };
        const std::array shot{std::array{before(plate[0][0]), before(plate[0][1]), before(plate[0][2]), 1.0F}, std::array{before(plate[1][0]), before(plate[1][1]), before(plate[1][2]), 1.0F}};
        std::ranges::for_each(image.color_program("imaging_screen_key", key, shot, {clean}),
            [&](const auto& pixel) { CHECK_THAT(pixel, Catch::Matchers::RangeEquals(std::array{hair, hair, hair, coverage}, test::Tolerance{1e-6})); });
    });
}

TEST_CASE("Light the backing threw on a subject gives way to as much light of the new ground", "[gpu][masks]") {
    constexpr float thrown = 0.1F;
    constexpr float gray = 0.5F;
    const auto lit = [](const packed_float3& light) static { return std::array{gray + thrown * light.x, gray + thrown * light.y, gray + thrown * light.z, 1.0F}; };
    with_image(1, 1, [&](const Image& image) {
        auto key = whole;
        key.subject = 2.0F * thrown;
        const auto actual = image.color_program("imaging_screen_key", key, std::array{lit(whole.backings[0])});
        CHECK_THAT(actual.front(), Catch::Matchers::RangeEquals(lit(whole.light), test::Tolerance{1e-6}));
    });
}

}
