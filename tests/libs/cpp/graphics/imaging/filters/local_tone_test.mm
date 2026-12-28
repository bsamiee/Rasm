#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <cmath>
#include <cstddef>
#include <ranges>
#include <span>
#include <vector>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/filters/local_tone.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr NSUInteger tone_side = 256;
constexpr auto tone_levels = 6UZ;
constexpr std::size_t finest_level = local_tone_direct_level;
constexpr Local_tone_pass neutral{
    .tone = {.light = {.rgb = {.x = 0.2126F, .y = 0.7152F, .z = 0.0722F}}, .pivot = -2.473931F, .contrast = {1, 1}, .reach = 2, .detail = {1, 1}, .edge = 1, .darkest = -9, .brightest = 6},
    .references = 16,
    .levels = tone_levels,
    .base = tone_levels
};

auto toned(const Image& image, id<MTLTexture> source, const Local_tone_pass& pass) -> std::vector<std::array<float, 4>> {
    const auto settings = image.uniform(pass);
    const auto size = [](std::size_t level) static { return MTLSizeMake(tone_side >> level, tone_side >> level, 1); };
    const auto levels = std::views::iota(finest_level, tone_levels + 1) | std::ranges::to<std::vector>();
    const auto fields = levels | std::views::transform([&](std::size_t level) {
        return checked(image.gpu.texture(size(level), MTLPixelFormatRGBA16Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, {}, {.slices = (pass.references / 4) + 1}));
    }) | std::ranges::to<std::vector>();
    const auto halvings = image.uniform(std::uint32_t{local_tone_direct_level});
    auto passes = std::vector<Step>{test::metal::Dispatch{
        .entry = "imaging_tone_averages",
        .grid = size(finest_level),
        .buffers = {{.buffer = settings}, {.index = 1, .buffer = halvings}},
        .textures = {{.texture = fields[0]}, {.index = 2, .texture = source}}
    }};
    passes.append_range(std::views::iota(1UZ, fields.size()) | std::views::transform([&](std::size_t at) {
        const auto grid = size(levels[at]);
        return test::metal::Dispatch{
            .entry = "imaging_tone_reduced", .grid = MTLSizeMake(grid.width, grid.height, (pass.references / 4) + 1), .textures = {{.texture = fields[at]}, {.index = 1, .texture = fields[at - 1]}}
        };
    }));
    auto textures = std::vector<test::metal::Texture_binding>{{.index = 1, .texture = source}};
    textures.append_range(std::views::zip_transform(
        [](std::size_t level, id<MTLTexture> field) static { return test::metal::Texture_binding{.index = 5 + static_cast<NSUInteger>(level), .texture = field}; }, levels, fields));
    return image.pass(
        {.entry = "imaging_tone_by_area", .buffers = {{.buffer = settings}, {.index = 1, .buffer = checked(image.gpu.upload(std::array<float, tone_levels>{}))}}, .textures = textures}, passes);
}

auto step_edge(const Image& image, float shadow, float light) -> id<MTLTexture> {
    return image.plane(tone_side, tone_side, [=](NSUInteger x, NSUInteger) {
        const float level = 0.18F * std::exp2(x < tone_side / 2 ? shadow : light);
        return std::array{level, level, 0.09F, 0.5F};
    });
}

auto lifted(float stops, float lift) -> double {
    const float light = ((0.2126F + 0.7152F) * 0.36F * std::exp2(stops)) + (0.0722F * 0.18F);
    const float above = std::log2(light / 0.18F);
    return double{lift * above * above / ((above * above) + 4.0F)};
}

auto gained(const std::array<float, 4>& pixel, float stops) -> double { return double{std::log2(pixel[1] / (0.18F * std::exp2(stops)))}; }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Local tone without a change returns every pixel exactly", "[gpu][filters]") {
    with_image(tone_side, tone_side, [](const Image& image) static {
        const auto source = step_edge(image, -3, 3);
        const auto expected = image.pass("present_copy", {source}, {});
        CHECK(toned(image, source, neutral) == expected);
    });
}

TEST_CASE("Lifted shadows gain what the lift states and stay flat on both sides of an edge of six stops", "[gpu][filters]") {
    const float shadow = GENERATE(-3.0F, -3.4F, -2.75F);
    const float light = GENERATE(0.0F, -2.0F);
    CAPTURE(shadow, light);
    with_image(tone_side, tone_side, [&](const Image& image) {
        auto pass = neutral;
        pass.tone.lift = {2, light};
        const auto actual = toned(image, step_edge(image, shadow, shadow + 6), pass);
        const auto row = tone_side / 2 * tone_side;
        CHECK_THAT(std::span{actual[row + (tone_side / 2) - 1]}, Catch::Matchers::RangeEquals(actual[row], test::Tolerance{1e-4, 0.01}));
        CHECK_THAT(std::span{actual[row + (tone_side / 2)]}, Catch::Matchers::RangeEquals(actual[row + tone_side - 1], test::Tolerance{1e-4, 0.01}));
        CHECK_THAT(gained(actual[row], shadow), Catch::Matchers::WithinAbs(lifted(shadow, 2), 0.01));
        CHECK_THAT(gained(actual[row + tone_side - 1], shadow + 6), Catch::Matchers::WithinAbs(lifted(shadow + 6, light), 0.01));
    });
}

}
