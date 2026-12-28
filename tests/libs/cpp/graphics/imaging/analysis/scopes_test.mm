#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <ranges>
#include <vector>

#include "metal/image.hpp"
#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/analysis/scopes.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr Light_weights even_light{.rgb = {.x = 0.5F, .y = 0.25F, .z = 0.25F}};
constexpr imaging_measures colors{.x = imaging_measure_red, .y = imaging_measure_green, .z = imaging_measure_blue, .w = imaging_measure_light};

constexpr metal_packed_float4x4 vectorscope{.rows = {{0.5F, -0.115F, 0, 0}, {-0.454F, -0.386F, 0, 0}, {-0.046F, 0.501F, 0, 0}, {0.5F, 0.5F, 0, 1}}};

auto tally(const Image& image, const imaging_scope& scope, id<MTLTexture> picture, id<MTLBuffer> bins, id<MTLTexture> _Nullable selection = nil) -> Step {
    std::vector<test::metal::Texture_binding> textures{{.index = 0, .texture = picture}, {.index = 1, .texture = selection}};
    std::erase_if(textures, [](const auto& binding) static { return binding.texture == nil; });
    return test::metal::Dispatch{
        .entry = "imaging_scope_tally",
        .grid = MTLSizeMake(picture.width, picture.height, 1),
        .buffers = {{.index = 0, .buffer = image.uniform(scope)}, {.index = 2, .buffer = bins}},
        .textures = std::move(textures)
    };
}

auto emptied(const Image& image, const imaging_scope& scope) -> id<MTLBuffer> { return checked(image.gpu.upload(std::vector<std::byte>(imaging_scope_bytes(scope)))); }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Tallies keep odd whole numbers past what a float holds", "[gpu][analysis]") {
    constexpr std::uint32_t boundary = 1U << static_cast<unsigned>(std::numeric_limits<float>::digits);
    constexpr std::array source{std::array{1.0F, 2.0F, 4.0F, 0.5F}, std::array{4.0F, 1.0F, 2.0F, 0.75F}, std::array{1.0F, 4.0F, 1.0F, 0.0F}, std::array{2.0F, 1.0F, 2.0F, 1.0F}};
    constexpr std::array initial{boundary, 2U, 6U, 11U, boundary, 17U, 23U, 25U, boundary, 31U, boundary + 1U, 37U};
    constexpr std::array expected{std::array{boundary + 1U, 13U, 23U, 32U}, std::array{3U, boundary + 1U, 27U, boundary + 3U}, std::array{7U, 17U, boundary + 1U, 37U}};
    const imaging_scope scope{
        .kind = imaging_scope_kind_histogram,
        .alpha = metal_pixel_alpha_straight,
        .columns = expected.size(),
        .rows = 1,
        .planes = 4,
        .measures = colors,
        .light = even_light,
        .levels = {.stops = 1, .start = 1, .bins = 1, .toe = 0},
        .to_plane = {},
        .seed = 0
    };
    with_image(expected.size(), 1, [&](const Image& image) {
        const auto output = checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Uint, MTLTextureUsageShaderWrite));
        const auto bins = checked(image.gpu.upload(initial));
        const std::array steps{
            tally(image, scope, image.plane(source, source.size()), bins),
            Step{test::metal::Dispatch{
                .entry = "imaging_scope_integer_tallies",
                .grid = image.extent,
                .buffers = {{.index = 0, .buffer = image.uniform(scope)}, {.index = 2, .buffer = bins}},
                .textures = {{.index = 0, .texture = output}}
            }}
        };
        CHECK_THAT((image.read<std::array<std::uint32_t, 4>>(output, steps)), Catch::Matchers::RangeEquals(expected));
    });
}

TEST_CASE("A soft selection counts its share of the pixels in whole numbers", "[gpu][analysis]") {
    constexpr NSUInteger side = 96;
    const auto share = GENERATE(0.0F, 0.25F, 1.0F);
    CAPTURE(share);
    const imaging_scope scope{
        .kind = imaging_scope_kind_waveform,
        .alpha = metal_pixel_alpha_straight,
        .columns = side,
        .rows = 16,
        .planes = 1,
        .measures = colors,
        .light = even_light,
        .levels = {.stops = 0, .start = 0, .bins = 16, .toe = 0},
        .to_plane = {},
        .seed = 7
    };
    with_image(side, scope.rows, [&](const Image& image) {
        const auto bins = emptied(image, scope);
        const auto counted = tally(image, scope, image.solid({0.5F, 0.5F, 0.5F, 1.0F}, side, side), bins, image.solid({share, 0, 0, 1}));
        const auto tallies = image.pass({.entry = "imaging_scope_tallies", .buffers = {{.index = 0, .buffer = image.uniform(scope)}, {.index = 2, .buffer = bins}}}, {counted});
        const auto total = std::ranges::fold_left(tallies | std::views::transform([](const auto& texel) static { return double(texel[0]); }), 0.0, std::plus{});
        constexpr double pixels = side * side;
        CHECK_THAT(total, Catch::Matchers::WithinAbs(double(share) * pixels, share == 0.25F ? 5 * 41.6 : 0.0));
    });
}

TEST_CASE("A mark of the graticule lies where pixels of its color land on every scope", "[gpu][analysis]") {
    struct Plot {
        imaging_scope scope;
        std::array<float, 4> color;
        imaging_scope_mark mark;
    };

    constexpr std::array ink{1.0F, 1.0F, 1.0F, 1.0F};
    constexpr NSUInteger side = 120;
    const packed_float4 white{ink[0], ink[1], ink[2], ink[3]};
    const auto scope = [](imaging_scope_kind kind, std::uint32_t columns, std::uint32_t rows, imaging_scope_levels levels) {
        return imaging_scope{
            .kind = kind,
            .alpha = metal_pixel_alpha_straight,
            .columns = columns,
            .rows = rows,
            .planes = 1,
            .measures = {.x = imaging_measure_light},
            .light = even_light,
            .levels = levels,
            .to_plane = vectorscope,
            .seed = 0
        };
    };
    const auto plot = GENERATE_COPY(
        Plot{.scope = scope(imaging_scope_kind_waveform, 40, 60, {.stops = 0, .start = 0, .bins = 60, .toe = 0}), .color = {0.31F, 0.31F, 0.31F, 1}, .mark = imaging_scope_level(0.31F, 2, white)},
        Plot{.scope = scope(imaging_scope_kind_waveform, 40, 60, {.stops = 1, .start = 0.0625F, .bins = 10, .toe = 0}), .color = {1, 1, 1, 1}, .mark = imaging_scope_level(1, 2, white)},
        Plot{.scope = scope(imaging_scope_kind_histogram, 64, 1, {.stops = 1, .start = 1, .bins = 16, .toe = 1}), .color = {2, 2, 2, 1}, .mark = imaging_scope_level(2, 2, white)},
        Plot{
            .scope = scope(imaging_scope_kind_plane, 60, 60, {.stops = 0, .start = 0, .bins = 60, .toe = 0}),
            .color = {0.75F, 0, 0, 1},
            .mark = {.from = imaging_scope_corner(0, 0.75F), .to = imaging_scope_corner(0, 0.75F), .from_place = {0, 0}, .to_place = {0, 0}, .width = 3, .ink = white}
        });
    CAPTURE(plot.scope.kind, plot.scope.levels.stops);
    with_image(side, side, [&](const Image& image) {
        const auto middle = [&](float gain, std::uint32_t marks) {
            const auto bins = emptied(image, plot.scope);
            const imaging_scope_drawing drawn{.scope = plot.scope, .pixels = side * side, .gain = gain, .fill = 1, .width = 0, .apart = 0, .marks = marks, .inks = {white}, .ground = {}};
            const auto pixels =
                image.pass({.entry = "imaging_scope_drawn", .buffers = {{.index = 0, .buffer = image.uniform(drawn)}, {.index = 1, .buffer = image.uniform(plot.mark)}, {.index = 2, .buffer = bins}}},
                    {tally(image, plot.scope, image.solid(plot.color, side, side), bins)});
            std::array<double, 3> sums{};
            image.each_pixel(pixels, [&](NSUInteger x, NSUInteger y, const auto& pixel) {
                sums[0] += double(pixel[3]);
                sums[1] += double(pixel[3]) * double(x);
                sums[2] += double(pixel[3]) * double(y);
            });
            REQUIRE(sums[0] > 0);
            return std::array{sums[1] / sums[0], sums[2] / sums[0]};
        };
        const auto traced = middle(1000, 0);
        const auto marked = middle(0, 1);
        const double bin = 1.5 * double(side) / double(std::max(plot.scope.kind == imaging_scope_kind_histogram ? plot.scope.columns : plot.scope.rows, 1U));
        CHECK_THAT(marked[0], Catch::Matchers::WithinAbs(traced[0], bin));
        CHECK_THAT(marked[1], Catch::Matchers::WithinAbs(traced[1], bin));
    });
}

TEST_CASE("A histogram counts any measure over a region alone, and leaves out a pixel that lacks it", "[gpu][analysis]") {
    constexpr std::uint32_t width = 12U;
    constexpr std::uint32_t height = 5U;
    const imaging_scope_view view{
        .drawing =
            {.scope =
                    {.kind = imaging_scope_kind_histogram,
                        .alpha = metal_pixel_alpha_straight,
                        .columns = 6,
                        .rows = 1,
                        .planes = 1,
                        .measures = {.x = imaging_measure_hue},
                        .light = even_light,
                        .levels = {.stops = 0, .start = -1.0F / 12.0F, .bins = 6, .toe = 0},
                        .to_plane = {},
                        .seed = 0}},
        .marks = nullptr,
        .mark_count = 0,
        .region = {.left = 2, .top = 1, .right = 9, .bottom = 4}
    };
    @autoreleasepool {
        const test::metal::Operation_stage stage{width, height};
        const auto picture = stage.plane([](std::uint32_t x, std::uint32_t) static {
            constexpr std::array inks{std::array{1.0F, 0.0F, 0.0F, 1.0F}, std::array{0.0F, 1.0F, 0.0F, 1.0F}, std::array{0.0F, 0.0F, 1.0F, 1.0F}, std::array{0.5F, 0.5F, 0.5F, 1.0F}};
            return inks[x % inks.size()];
        });
        const auto tallies = stage.items<std::uint32_t>(imaging_scope_plan, view, imaging_scope_role_tallies, view.drawing.scope.columns, {{.role = imaging_scope_role_picture, .object = picture}});
        CHECK_THAT(tallies, Catch::Matchers::RangeEquals(std::array{0U, 6U, 0U, 3U, 0U, 6U}));
    }
}

}
