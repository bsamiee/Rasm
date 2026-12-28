#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <limits>
#include <ranges>

#include "metal/image.hpp"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/filters/edges.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Line width sets the ink fraction independently of the background opacity floor", "[gpu][optics]") {
    const float floor = GENERATE(0.0F, 0.375F, 1.0F);
    CAPTURE(floor);
    constexpr NSUInteger width = 8;
    constexpr auto label_scale = static_cast<float>(std::numeric_limits<std::uint16_t>::max());
    with_image(width, 1, [&](const Image& image) {
        const auto mask = image.plane(width, 1, [](NSUInteger x, NSUInteger) static { return std::array{static_cast<float>(x) / width, 0.0F, 0.0F, 1.0F}; });
        const auto labels = image.plane(width, 1, [](NSUInteger x, NSUInteger) static { return std::array{static_cast<float>(x + 1U) / label_scale, 2.0F / label_scale, 0.0F, 0.0F}; });
        imaging_outlines settings{};
        settings.pixels = {.coverage = std::bit_cast<metal_table_texture>(mask.gpuResourceID), .value = 4, .least = 0};
        settings.faded = 1.0F - floor;
        const auto actual =
            image.pass("imaging_outlines", {labels, nil, image.solid({1.0F, 0.0F, 0.0F, 1.0F}), nil, nil, nil, image.solid({0.0F, 0.0F, 1.0F, 1.0F})}, {image.uniform(settings)}, {mask});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger, const auto& texel) {
            CAPTURE(x);
            const float line = settings.pixels.value * static_cast<float>(x) / width;
            const float ink = std::clamp(0.5F * (line - 1.0F), 0.0F, 1.0F);
            const float paper = floor * (1.0F - ink);
            CHECK(texel == std::array{ink, 0.0F, paper, ink + paper});
        });
    });
}

TEST_CASE("A bank of filters answers with its strongest filter or the root of the sum of their squares", "[gpu][optics]") {
    const auto [strongest, expected] = GENERATE(table<std::uint32_t, float>({{0U, 10.0F}, {1U, 8.0F}}));
    CAPTURE(strongest);
    constexpr NSUInteger side = 7;
    constexpr NSUInteger middle = side / 2;
    constexpr auto taps = 9UZ;
    with_image(side, side, [&](const Image& image) {
        const auto dot = image.plane(side, side, [](NSUInteger x, NSUInteger y) static {
            const float light = x == middle && y == middle ? 1.0F : 0.0F;
            return std::array{light, light, light, 1.0F};
        });
        const imaging_edge_filters filters{
            .window = {.width = 3U, .height = 3U, .origin_x = -1, .origin_y = -1, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp},
            .count = 2U,
            .strongest = strongest,
            .gain = 2.0F
        };
        std::array<float, 2 * taps> weights{};
        std::ranges::fill(weights | std::views::take(taps), 3.0F);
        std::ranges::fill(weights | std::views::drop(taps), -4.0F);
        const auto actual = image.pass(
            {.entry = "imaging_edge_response",
                .buffers = {{.index = 0, .buffer = image.uniform(filters)}, {.index = 2, .buffer = checked(image.gpu.upload(weights))}},
                .textures = {{.index = 1, .texture = dot}},
                .threadgroup = MTLSizeMake(4, 2, 1)});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            const bool near = x + 1 >= middle && x <= middle + 1 && y + 1 >= middle && y <= middle + 1;
            const float answer = near ? expected : 0.0F;
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(std::array{answer, answer, answer, 1.0F}, test::Tolerance{1e-5}));
        });
    });
}

TEST_CASE("Earlier contour claims retain priority as later strokes ink each pixel by its overlap with the local width", "[gpu][optics]") {
    const auto later = GENERATE(true, false);
    CAPTURE(later);
    constexpr NSUInteger width = 7;
    constexpr NSUInteger height = 3;
    with_image(width, height, [&](const Image& image) {
        constexpr auto spine = static_cast<float>(width - 1U) / 2.0F;
        constexpr float claimed = 0.25F;
        constexpr auto label_scale = static_cast<float>(std::numeric_limits<std::uint16_t>::max());
        const auto weight = [](NSUInteger y) static { return static_cast<float>(y) / (height - 1U); };
        const auto mask = image.plane(1, height, [&](NSUInteger, NSUInteger y) { return std::array{weight(y), 0.0F, 0.0F, static_cast<float>(y != 0U)}; });
        const auto seeds =
            image.plane(width, height, [](NSUInteger, NSUInteger y) static { return std::array{(spine + 1.0F) / label_scale, (static_cast<float>(y) + 1.0F) / label_scale, 0.0F, 0.0F}; });
        const auto layer = image.solid({0.0F, claimed, 0.0F, claimed}, width, height);
        const auto ink = image.solid({1.0F, 0.0F, 0.0F, 1.0F});
        const imaging_outlines settings{
            .pixels = {.coverage = std::bit_cast<metal_table_texture>(mask.gpuResourceID), .value = 4, .least = 0.125F},
            .alignment = 0,
            .near = 0,
            .meters = 0,
            .camera = {},
            .wobble = 0,
            .breaks = 0,
            .spacing = 0,
            .seed = 0,
            .narrowing = 0,
            .faded = 0,
            .reserved = 0
        };
        const auto actual = image.pass("imaging_outlines", {seeds, layer, ink, nil, later ? layer : nil}, {image.uniform(settings)}, {mask});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const auto& texel) {
            CAPTURE(x, y);
            const float distance = std::abs(static_cast<float>(x) - spine);
            const float half = 0.5F * settings.pixels.value * std::lerp(settings.pixels.least, 1.0F, weight(y));
            const float coverage = std::clamp(std::min(half, distance + 0.5F) - std::max(-half, distance - 0.5F), 0.0F, 1.0F);
            const float prior = later ? claimed : 0.0F;
            const float inked = coverage * (1 - prior);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(std::array{inked, prior, 0.0F, inked + prior}, test::Tolerance{1e-6}));
        });
    });
}

TEST_CASE("One pass marks what identities of any format, creases and silhouettes part, with the nearer side first", "[gpu][optics]") {
    constexpr NSUInteger width = 8;
    const auto [slot, parting] = GENERATE(table<NSUInteger, NSUInteger>({{3U, 2U}, {4U, 2U}, {5U, 2U}, {6U, 4U}, {7U, 6U}}));
    CAPTURE(slot, parting);
    with_image(width, 1, [&](const Image& image) {
        const auto depth_at = [](NSUInteger x) static { return x < 6U ? 1.0F : 3.0F; };
        const auto depth = image.plane(width, 1, [&](NSUInteger x, NSUInteger) { return std::array{depth_at(x), 0.0F, 0.0F, 1.0F}; });
        const auto names = image.plane(width, 1, [](NSUInteger x, NSUInteger) static { return std::array{x < 2U ? 0.25F : 0.5F, 0.0F, 0.0F, 1.0F}; });
        const auto normals = image.plane(width, 1, [](NSUInteger x, NSUInteger) static { return x < 4U ? std::array{0.0F, 0.0F, 1.0F, 0.0F} : std::array{1.0F, 0.0F, 0.0F, 0.0F}; });
        const auto numbered = [&](MTLPixelFormat format) {
            const auto made = checked(image.gpu.texture(MTLSizeMake(width, 1, 1), format, MTLTextureUsageShaderRead));
            constexpr std::array<std::int32_t, width> numbers{7, 7, 9, 9, 9, 9, 9, 9};
            [made replaceRegion:MTLRegionMake2D(0, 0, width, 1) mipmapLevel:0 withBytes:numbers.data() bytesPerRow:sizeof(numbers)];
            return made;
        };
        const imaging_outline_marks marks{.crease = 0.5F, .step = 0.1F, .orthographic = 0U};
        const std::array guides{names, numbered(MTLPixelFormatR32Uint), numbered(MTLPixelFormatR32Sint), normals, depth};
        const auto actual = image.pass(
            {.entry = "imaging_outline_marks",
                .buffers = {{.index = 0, .buffer = image.uniform(marks)}},
                .textures = {{.index = 1, .texture = depth}, {.index = slot, .texture = guides.at(slot - 3U)}}});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger, const auto& texel) {
            CAPTURE(x);
            const float before = x + 1U == parting ? 1.0F : 0.0F;
            const float after = x == parting ? 1.0F : 0.0F;
            CHECK(texel == std::array{before, after, before + after > 0.0F ? 1.0F : depth_at(x), 0.0F});
        });
    });
}

TEST_CASE("A traced edge is one pixel wide and goes on where it fades, as far as its rounds reach", "[gpu][optics]") {
    const auto [rounds, whole] = GENERATE(table<std::uint32_t, bool>({{0U, false}, {4U, true}}));
    CAPTURE(rounds);
    const test::metal::Operation_stage stage{32U, 48U};
    const auto scene = stage.plane([](std::uint32_t x, std::uint32_t y) static {
        const float level = x < 16U ? 0.0F : 0.6F - 0.45F * static_cast<float>(y) / 47.0F;
        return std::array{level, level, level, 1.0F};
    });
    const imaging_edge_trace trace{.source = {.measure = imaging_measure_red, .light = {}}, .deviation = 1.0F, .low = 0.1F, .high = 0.4F, .rounds = rounds};
    const auto edges = stage.picture(imaging_edge_trace_plan, trace, imaging_edge_trace_role_edges, {{.role = imaging_edge_trace_role_scene, .object = scene}});
    const auto marked = [&](std::uint32_t row) { return std::ranges::count_if(edges | std::views::drop(row * 32U) | std::views::take(32U), [](const auto& texel) static { return texel[0] > 0.5F; }); };
    CHECK(marked(4U) == 1);
    CHECK(marked(44U) == (whole ? 1 : 0));
}

}
