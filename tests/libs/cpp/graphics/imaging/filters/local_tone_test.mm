#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <cmath>
#include <cstddef>
#include <span>

#include "catch2/tolerance.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/filters/local_tone.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr NSUInteger tone_side = 32;
constexpr Local_tone neutral{
    .luminance = {.x = 0.2126F, .y = 0.7152F, .z = 0.0722F},
    .pivot = -2.473931F,
    .contrast = {1, 1},
    .reach = 2,
    .detail = {1, 1},
    .edge = 1,
    .first_reference = -9,
    .reference_spacing = 1,
    .references = 16,
    .veil_level = 1,
    .veil_power = 1
};

auto toned(const Image& image, id<MTLTexture> source, Local_tone tone) -> std::vector<std::array<float, 4>> {
    constexpr auto shared = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    const auto half = MTLSizeMake(tone_side / 2, tone_side / 2, 1);
    const auto fields = checked(image.gpu.texture(half, MTLPixelFormatRGBA16Float, shared, {}, {.slices = 1 + (tone.references / 2)}));
    const auto change = checked(image.gpu.texture(half, MTLPixelFormatR32Float, shared));
    tone.coarsest = 1;
    const auto settings = image.uniform(tone);
    const test::metal::Dispatch measure{
        .entry = "local_tone_fields", .grid = half, .buffers = {{.buffer = settings}}, .textures = {{.texture = fields}, {.index = 1, .texture = source}, {.index = 2, .texture = source}}
    };
    const test::metal::Dispatch collapse{
        .entry = "local_tone_collapse",
        .grid = half,
        .buffers = {{.buffer = settings}},
        .textures = {{.texture = change}, {.index = 1, .texture = fields}, {.index = 2, .texture = fields}, {.index = 3, .texture = source}}
    };
    return image.pass({.entry = "local_tone",
                          .buffers = {{.buffer = settings}},
                          .textures =
                              {{.index = 1, .texture = source},
                                  {.index = 2, .texture = fields},
                                  {.index = 3, .texture = change},
                                  {.index = 4, .texture = fields},
                                  {.index = 5, .texture = source},
                                  {.index = 6, .texture = nil}}},
        {measure, collapse});
}

auto step_edge(const Image& image, float stops) -> id<MTLTexture> {
    return image.plane(tone_side, tone_side, [=](NSUInteger x, NSUInteger) {
        return std::array{0.18F * std::exp2(x < tone_side / 2 ? -stops : stops), 0.18F * std::exp2(x < tone_side / 2 ? -stops : stops), 0.09F, 0.5F};
    });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Local tone without a change returns every pixel exactly", "[gpu][filters]") {
    with_image(tone_side, tone_side, [](const Image& image) static {
        const auto source = step_edge(image, 3);
        const auto expected = image.pass("present_copy", {source}, {});
        CHECK(toned(image, source, neutral) == expected);
    });
}

TEST_CASE("Lifted shadows keep both sides of an edge of six stops within a third of a stop of their flat light", "[gpu][filters]") {
    with_image(tone_side, tone_side, [](const Image& image) static {
        const auto source = step_edge(image, 3);
        auto tone = neutral;
        tone.lift = {2, -2};
        const auto actual = toned(image, source, tone);
        const auto row = tone_side / 2 * tone_side;
        CHECK_THAT(std::span{actual[row + (tone_side / 2) - 1]}, Catch::Matchers::RangeEquals(actual[row], test::Tolerance{1e-4, 0.2}));
        CHECK_THAT(std::span{actual[row + (tone_side / 2)]}, Catch::Matchers::RangeEquals(actual[row + tone_side - 1], test::Tolerance{1e-4, 0.2}));
    });
}

}
