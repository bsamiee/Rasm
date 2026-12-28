#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/media/codecs.h"
}

namespace imaging {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr NSUInteger side = 32;
constexpr NSUInteger blocks = side / codec_limit_block;

auto coded(NSUInteger first, NSUInteger second, NSUInteger third) -> std::array<float, 4> {
    return {static_cast<float>(first) / 255, static_cast<float>(second) / 255, static_cast<float>(third) / 255, 1};
}

auto shown(NSUInteger x, NSUInteger y) -> std::array<float, 4> { return coded(40 + 4 * x + 2 * y, 200 - 3 * x, 90 + 2 * y); }

auto earlier(NSUInteger x, NSUInteger y) -> std::array<float, 4> { return coded(220 - 3 * x - 4 * y, 30 + 5 * x, 60 + x + 3 * y); }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A stream with nothing broken shows its picture, whatever stood there before", "[gpu][media]") {
    with_image(side, side, [](const Image& image) static {
        const Codec_prediction stream{.correction = {.quality = 100, .color = jpeg_color_code_ratio444}};
        const auto seen = image.pass("codec_prediction", {image.plane(side, side, shown), image.plane(side, side, earlier), nil}, {image.uniform(stream)});
        image.each_pixel(seen, [](NSUInteger x, NSUInteger y, const auto& pixel) static {
            CAPTURE(x, y);
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(shown(x, y), test::Tolerance{2.01 / 255}));
        });
    });
}

TEST_CASE("Corrections that all arrive broken leave the picture before, carried along the new motion", "[gpu][media]") {
    const auto motion = GENERATE(NSUInteger{0}, NSUInteger{4});
    CAPTURE(motion);
    with_image(side, side, [motion](const Image& image) {
        const Codec_prediction broken{.correction = {.quality = 100, .color = jpeg_color_code_ratio444}, .damage = {.luma = 1, .chroma = 1}};
        const auto vectors = motion == 0U ? nil : image.solid({static_cast<float>(motion), 0, 0, 0}, blocks, blocks);
        const auto seen = image.pass("codec_prediction", {image.plane(side, side, shown), image.plane(side, side, earlier), vectors}, {image.uniform(broken)});
        image.each_pixel(seen, [motion](NSUInteger x, NSUInteger y, const auto& pixel) {
            CAPTURE(x, y);
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(earlier(std::min(x + motion, side - 1U), y), test::Tolerance{1e-6}));
        });
    });
}

}
