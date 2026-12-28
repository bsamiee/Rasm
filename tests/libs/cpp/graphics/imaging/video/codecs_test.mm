#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <ranges>
#include <vector>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/video/codecs.h"
}

namespace imaging {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr NSUInteger side = 32;
constexpr NSUInteger cells = side / codec_limit_cell;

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
        const auto seen = image.pass("imaging_codec_prediction", {nil, image.plane(side, side, shown), nil, nil, image.plane(side, side, earlier)}, {image.uniform(stream)});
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
        const Codec_prediction broken{.damage = {.luma = {.value = 1}, .chroma = {.value = 1}}, .correction = {.quality = 100, .color = jpeg_color_code_ratio444}};
        const auto vectors = motion == 0U ? nil : image.solid({static_cast<float>(motion), 0, 1, codec_limit_macroblock}, cells, cells);
        const auto seen = image.pass("imaging_codec_prediction", {nil, image.plane(side, side, shown), vectors, nil, image.plane(side, side, earlier)}, {image.uniform(broken)});
        image.each_pixel(seen, [motion](NSUInteger x, NSUInteger y, const auto& pixel) {
            CAPTURE(x, y);
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(earlier(std::min(x + motion, side - 1U), y), test::Tolerance{1e-6}));
        });
    });
}

TEST_CASE("A mask chooses the blocks that hold, and the rest show the new picture", "[gpu][media]") {
    with_image(side, side, [](const Image& image) static {
        const auto left = [](NSUInteger x) static { return x < side / 2; };
        const auto mask = image.plane(side, side, [&](NSUInteger x, NSUInteger) { return std::array{static_cast<float>(left(x)), 0.0F, 0.0F, 1.0F}; });
        const Codec_prediction stream{
            .damage = {.holds = {.coverage = std::bit_cast<metal_table_texture>(mask.gpuResourceID), .value = 1}}, .correction = {.quality = 100, .color = jpeg_color_code_ratio444}
        };
        const auto seen = image.pass("imaging_codec_prediction", {nil, image.plane(side, side, shown), nil, nil, image.plane(side, side, earlier)}, {image.uniform(stream)}, {mask});
        image.each_pixel(seen, [&](NSUInteger x, NSUInteger y, const auto& pixel) {
            CAPTURE(x, y);
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(left(x) ? earlier(x, y) : shown(x, y), test::Tolerance{2.01 / 255}));
        });
    });
}

TEST_CASE("What broke stays broken in a stream whose encoder never saw it, until a block changes enough to arrive", "[gpu][media]") {
    const auto arrives = GENERATE(0.0F, 8.0F);
    CAPTURE(arrives);
    with_image(side, side, [arrives](const Image& image) {
        const auto changes = [](NSUInteger x) static { return x >= side / 2; };
        const auto encoded = image.plane(side, side, [&](NSUInteger x, NSUInteger y) { return changes(x) ? coded(0, 0, 0) : shown(x, y); });
        const Codec_prediction stream{.damage = {.arrives = {.value = arrives}}, .correction = {.quality = 100, .color = jpeg_color_code_ratio444}};
        const auto seen = image.pass("imaging_codec_prediction", {nil, image.plane(side, side, shown), nil, encoded, image.solid(coded(20, 20, 20), side, side)}, {image.uniform(stream)});
        image.each_pixel(seen, [&](NSUInteger x, NSUInteger y, const auto& pixel) {
            const auto added = shown(x, y) | std::views::transform([](float light) static { return std::min(light + 20.0F / 255, 1.0F); }) | std::ranges::to<std::vector>();
            CAPTURE(x, y);
            CHECK((changes(x) && arrives == 0.0F ? Catch::Matchers::RangeEquals(added, test::Tolerance{4.01 / 255}).match(pixel)
                   : changes(x)                  ? Catch::Matchers::RangeEquals(shown(x, y), test::Tolerance{2.01 / 255}).match(pixel)
                                                 : Catch::Matchers::RangeEquals(coded(20, 20, 20), test::Tolerance{2.01 / 255}).match(pixel)));
        });
    });
}

TEST_CASE("Blocks follow the motion of a clip of any size in their own pixels, and divide where it changes", "[gpu][media]") {
    const auto extent = GENERATE(side, side / 2);
    CAPTURE(extent);
    with_image(cells, cells, [extent](const Image& image) {
        const bool smaller = extent < side;
        const auto motion = image.plane(extent, extent, [smaller](NSUInteger x, NSUInteger) { return std::array{smaller || x >= codec_limit_cell ? 3.0F : 0.0F, 0.0F, 1.0F, 0.0F}; });
        const Codec_motion settings{
            .field = {.across = {1, 0}, .down = {0, 1}, .span = -0.5F, .confident = 1U}, .interval = 1, .spread = 0.5F, .known = 0.5F, .largest = 16, .smallest = codec_limit_cell
        };
        const auto seen = image.pass("imaging_codec_vectors", {image.solid({}, side, side), motion, nil}, {image.uniform(settings)});
        image.each_pixel(seen, [smaller](NSUInteger x, NSUInteger y, const auto& vector) {
            CAPTURE(x, y);
            const bool divided = !smaller && x < 2;
            CHECK(vector == std::array{smaller ? 12.0F : x == 0 ? 0.0F : 6.0F, 0.0F, 1.0F, divided ? 8.0F : 16.0F});
        });
    });
}

TEST_CASE("A file's own steps round a flat block to eighths of their first", "[gpu][media]") {
    const auto code = GENERATE(range(60, 200, 27));
    constexpr int step = 80;
    CAPTURE(code);
    with_image(side, side, [code](const Image& image) {
        Jpeg_parameters file{.color = jpeg_color_code_luminance};
        std::ranges::fill(file.steps, static_cast<std::uint8_t>(step));
        const auto gray = [](int value) static { return std::array{static_cast<float>(value) / 255, static_cast<float>(value) / 255, static_cast<float>(value) / 255, 1.0F}; };
        const auto expected = 128 + (step / 8) * static_cast<int>(std::nearbyint(8.0 * (code - 128) / step));
        image.each_pixel(image.pass("imaging_jpeg", {image.solid(gray(code), side, side)}, {image.uniform(file)}),
            [&](NSUInteger, NSUInteger, const auto& pixel) { CHECK_THAT(pixel, Catch::Matchers::RangeEquals(gray(expected), test::Tolerance{1e-5})); });
    });
}

}
