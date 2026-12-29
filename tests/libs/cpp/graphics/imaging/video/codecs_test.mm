#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <initializer_list>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/imaging/presets.h"
#include "graphics/imaging/video/codecs.h"
#include "graphics/session/session.h"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace imaging {

using test::metal::Operation_stage;
using test::metal::Supplied;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::uint32_t side = 32U;

auto coded(std::uint32_t first, std::uint32_t second, std::uint32_t third) -> std::array<float, 4> {
    return {static_cast<float>(first) / 255, static_cast<float>(second) / 255, static_cast<float>(third) / 255, 1};
}

// --- [STREAMS]

auto portrait(std::uint32_t x, std::uint32_t y) -> std::array<float, 4> { return coded(40 + 4 * x + 2 * y, 200 - 3 * x, 90 + 2 * y); }

auto earlier(std::uint32_t x, std::uint32_t y) -> std::array<float, 4> { return coded(220 - 3 * x - 4 * y, 30 + 5 * x, 60 + x + 3 * y); }

auto lit(std::uint32_t x, std::uint32_t y) -> std::array<float, 4> {
    auto color = portrait(x, y);
    std::ranges::transform(color | std::views::take(3), color.begin(), [](float code) static { return std::pow((code + 0.055F) / 1.055F, 2.4F); });
    return color;
}

auto lossless() -> imaging_codec {
    auto stream = imaging_codec_stream_clean;
    stream.motion.field = shading_motion_field_displacement(-1);
    stream.partition = {.largest = 16U, .smallest = 8U, .spread = 0.5F, .precision = 1, .form = 0};
    stream.correction = {.quality = 100, .color = imaging_jpeg_color_ycbcr_444, .steps = {}};
    stream.tolerance = 255;
    stream.smoothing = 0;
    stream.interval = 1;
    stream.frame = 1U;
    return {.stream = stream, .fields = nullptr, .pixels = {.encoding = {.transfer = shading_color_transfer_srgb}}};
}

auto decoder() -> Operation_stage {
    Operation_stage stage{side, side};
    stage.stream.reset(graphics_stream_create());
    return stage;
}

auto played(const Operation_stage& stage, const imaging_codec& clip, std::initializer_list<Supplied> given) -> std::vector<std::array<float, 4>> {
    const auto shown = stage.target(MTLPixelFormatRGBA16Float);
    stage.run(imaging_codec_plan, clip, {.role = imaging_codec_role_shown, .object = shown}, given);
    return Operation_stage::texels<std::array<_Float16, 4>>(shown) | std::views::transform([](const std::array<_Float16, 4>& texel) static {
        return std::array{static_cast<float>(texel[0]), static_cast<float>(texel[1]), static_cast<float>(texel[2]), static_cast<float>(texel[3])};
    }) | std::ranges::to<std::vector>();
}

auto check_each(std::span<const std::array<float, 4>> pixels, double tolerance, auto expected) -> void {
    std::ranges::for_each(std::views::indices(side * side), [&](std::uint32_t at) {
        const auto x = at % side;
        const auto y = at / side;
        CAPTURE(x, y);
        CHECK_THAT(pixels[at], Catch::Matchers::RangeEquals(std::array<float, 4>{expected(x, y)}, test::Tolerance{tolerance}));
    });
}

// --- [JPEG]

auto gray(double code) -> std::array<float, 4> {
    const auto light = static_cast<float>(code / 255);
    return {light, light, light, 1.0F};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [STREAMS]

TEST_CASE("A stream with nothing broken shows its picture as it was given, display values or light, whatever stood there before", "[gpu][media]") {
    const auto transfer = GENERATE(shading_color_transfer_srgb, shading_color_transfer_linear);
    CAPTURE(transfer);
    @autoreleasepool {
        const auto stage = decoder();
        auto clip = lossless();
        clip.pixels.encoding.transfer = transfer;
        const bool light = transfer == shading_color_transfer_linear;
        const auto picture = light ? lit : portrait;
        stage.run(
            imaging_codec_plan, clip, {.role = imaging_codec_role_shown, .object = stage.target(MTLPixelFormatRGBA16Float)}, {{.role = imaging_codec_role_picture, .object = stage.plane(earlier)}});
        check_each(played(stage, clip, {{.role = imaging_codec_role_picture, .object = stage.plane(picture)}}), (light ? 4.5 : 2.1) / 255, picture);
    }
}

TEST_CASE("Corrections that all arrive broken leave the picture before, carried along the new motion", "[gpu][media]") {
    const auto motion = GENERATE(0U, 4U);
    CAPTURE(motion);
    @autoreleasepool {
        const auto stage = decoder();
        const auto before = played(stage, lossless(), {{.role = imaging_codec_role_picture, .object = stage.plane(earlier)}});
        auto broken = lossless();
        broken.stream.damage.corrections = {1, 1};
        const auto vectors = stage.plane([motion](std::uint32_t, std::uint32_t) { return std::array{static_cast<float>(motion), 0.0F, 1.0F, 0.0F}; });
        check_each(played(stage, broken, {{.role = imaging_codec_role_picture, .object = stage.plane(portrait)}, {.role = imaging_codec_role_motion, .object = vectors}}),
            1e-3,
            [&](std::uint32_t x, std::uint32_t y) { return before[y * side + std::min(x + motion, side - 1U)]; });
    }
}

// --- [JPEG]

TEST_CASE("Quality scales the steps of a camera, and those of Annex K where it states none, as the Independent JPEG Group does", "[gpu][media]") {
    const auto [quality, stated, step] = GENERATE(table<int, std::uint8_t, double>({{50, 80, 80}, {25, 40, 80}, {75, 160, 80}, {20, 0, 40}}));
    CAPTURE(quality, stated);
    @autoreleasepool {
        constexpr std::uint32_t width = 48U;
        const auto code = [](std::uint32_t x, std::uint32_t) static {
            const auto block = x / 8U;
            return 60.0 + (26.0 * block);
        };
        imaging_jpeg_copy copy{.coding = {.quality = quality, .color = imaging_jpeg_color_luminance, .steps = {}}, .left = 0U, .top = 0U, .width = 0U, .height = 0U};
        std::ranges::fill(copy.coding.steps, stated);
        const Operation_stage stage{width, 8U};
        const auto pixels = stage.picture(imaging_jpeg_plan,
            imaging_jpeg_history{.copies = &copy, .copy_count = 1U, .pixels = {.encoding = {.transfer = shading_color_transfer_srgb}}},
            imaging_jpeg_role_saved,
            {{.role = imaging_jpeg_role_picture, .object = stage.plane([&](std::uint32_t x, std::uint32_t y) { return gray(code(x, y)); })}});
        std::ranges::for_each(std::views::indices(pixels.size()), [&](std::size_t at) {
            const auto given = code(static_cast<std::uint32_t>(at % width), 0U);
            CAPTURE(given);
            CHECK_THAT(pixels[at], Catch::Matchers::RangeEquals(gray(128 + (step / 8 * std::nearbyint(8 * (given - 128) / step))), test::Tolerance{1e-5}));
        });
    }
}

}
