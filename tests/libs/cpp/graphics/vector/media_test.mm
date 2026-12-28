#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#import <Metal/MTLTypes.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <functional>
#include <numbers>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/vector/media.h"
#include "metal/image.hpp"

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [VALUES] --------------------------------------------------------------------------

constexpr vector_page copy_paper{
    .origin = {.x = 0, .y = 0, .z = 0},
    .across = {.x = 1, .y = 0, .z = 0},
    .down = {.x = 0, .y = 1, .z = 0},
    .unit = 1,
    .space = vector_page_space_drawing,
    .tooth = 3.0e-6F,
    .felt = {4.0e-4F, 4.0e-4F},
    .detail = 5,
    .roughness = 0.71F,
    .laid = 0,
    .chain = 0,
    .mark = 0,
    .picture = {0, 0},
    .seed = 0
};

constexpr vector_medium graphite{
    .compliance = 0.0484F,
    .response = 1,
    .softness = 2.0e-7F,
    .tilt_loss = 0,
    .tilt_reach = 0,
    .grain = 0,
    .grain_size = {1, 1},
    .grain_detail = 0,
    .pigment = 0.3F,
    .hiding = 0,
    .water = 0,
    .spending = 0,
    .speed = 0,
    .pooling = {0, 0},
    .pool_reach = 0,
    .rim = 0,
    .rim_reach = 1,
    .seed = 0
};

// --- [FIXTURES] ------------------------------------------------------------------------

struct Sheet {
    std::size_t side;
    float pixel;
    vector_page page = copy_paper;
    vector_medium medium = graphite;
    id<MTLTexture> _Nullable places{};

    auto laid(const imaging::Image& image, id<MTLTexture> _Nullable deposits, id<MTLTexture> _Nullable earlier) const -> test::metal::Dispatch {
        const vector_deposit_request request{.frame = {.rows = {{pixel, 0}, {0, pixel}, {0, 0}}}, .color = {0, 0, 0, 1}, .length = static_cast<float>(side) * pixel, .stroke = 0};
        return {
            .entry = "vector_deposit",
            .grid = image.extent,
            .buffers = {{.index = 0U, .buffer = image.uniform(medium)}, {.index = 1U, .buffer = image.uniform(page)}, {.index = 2U, .buffer = image.uniform(request)}},
            .textures = {
                {.index = 1U, .texture = deposits},
                {.index = 2U, .texture = nil},
                {.index = 3U, .texture = image.solid({1, 1, 0, 0})},
                {.index = 4U, .texture = places},
                {.index = 5U, .texture = earlier},
                {.index = 6U, .texture = nil}
            }
        };
    }

    auto shade(const imaging::Image& image, int passes) const -> std::vector<double> {
        const auto opacity = [&](const test::metal::Dispatch& dispatch, std::vector<test::metal::Step> leading = {}) {
            return image.pass(dispatch, std::move(leading)) | std::views::transform([](const auto& texel) static { return static_cast<double>(texel[3]); }) | std::ranges::to<std::vector>();
        };
        const auto first = opacity(laid(image, nil, nil));
        const auto doubled = [&] {
            const auto held = imaging::checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite));
            auto below = laid(image, held, nil);
            below.textures.push_back({.index = 0U, .texture = nil});
            const auto second = opacity(laid(image, nil, held), {test::metal::Step{std::move(below)}});
            return std::views::zip_transform([](double under, double over) static { return under + (1 - under) * over; }, first, second) | std::ranges::to<std::vector>();
        };
        return passes > 1 ? doubled() : first;
    }

    auto shade(int passes = 1) const -> std::vector<double> {
        return imaging::with_image(side, side, [&](const imaging::Image& image) { return shade(image, passes); });
    }
};

auto mean(const std::vector<double>& values) -> double { return std::ranges::fold_left(values, 0.0, std::plus{}) / static_cast<double>(values.size()); }

auto reduced(const std::vector<double>& values, std::size_t side, std::size_t factor) -> std::vector<double> {
    const auto small = side / factor;
    std::vector<double> sums(small * small);
    std::ranges::for_each(std::views::indices(values.size()), [&](std::size_t at) { sums[at / side / factor * small + at % side / factor] += values[at] / static_cast<double>(factor * factor); });
    return sums;
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Graphite covers copy paper in proportion to load over hardness", "[gpu][vector][media]") {
    const auto [hardness, compliance] = GENERATE(table<double, float>({{1.1e9, 0.0264F}, {8.84e8, 0.0328F}, {6.0e8, 0.0484F}}));
    constexpr double newtons = 0.25 * 9.81;
    constexpr double radius = 0.15e-3;
    constexpr double spread = 6.6;
    auto medium = graphite;
    medium.compliance = compliance;
    const auto covered = mean(Sheet{.side = 512, .pixel = 5.0e-5F, .medium = medium}.shade());
    CAPTURE(hardness, covered);
    CHECK_THAT(covered, WithinRel(spread * newtons / (hardness * std::numbers::pi * radius * radius), 0.1));
}

TEST_CASE("Pencil drawn large and reduced has the tone and the grain of pencil drawn small", "[gpu][vector][media]") {
    constexpr std::size_t side = 256;
    constexpr std::size_t factor = 4;
    constexpr float pixel = 4.0e-5F;
    const int passes = GENERATE(1, 2);
    auto medium = graphite;
    medium.hiding = 0.3F;
    const auto small = Sheet{.side = side, .pixel = pixel, .medium = medium}.shade(passes);
    const auto large = reduced(Sheet{.side = side * factor, .pixel = pixel / factor, .medium = medium}.shade(passes), side * factor, factor);
    const auto level = mean(small);
    const auto expected = mean(large);
    const auto product = [&](const std::vector<double>& a, double middle, const std::vector<double>& b, double other) {
        return std::ranges::fold_left(std::views::zip_transform([=](double x, double y) { return (x - middle) * (y - other); }, a, b), 0.0, std::plus{});
    };
    CAPTURE(passes, level, expected);
    CHECK_THAT(level, WithinAbs(expected, 0.02));
    CHECK(product(small, level, large, expected) > 0.7 * std::sqrt(product(small, level, small, level) * product(large, expected, large, expected)));
}

TEST_CASE("Drying water carries pigment to the rim of a stroke and loses none", "[gpu][vector][media]") {
    constexpr std::size_t side = 128;
    constexpr float pixel = 2.0e-5F;
    constexpr float half_width = 0.5F * side * pixel;
    auto page = copy_paper;
    page.tooth = 0;
    auto medium = graphite;
    medium.softness = 0;
    medium.pigment = 1.0e-3F;
    medium.hiding = 1;
    medium.rim_reach = 2.0e-4F;
    const auto drawn = [&](float rim) {
        medium.rim = rim;
        return imaging::with_image(side, side, [&](const imaging::Image& image) {
            const auto places = image.plane(side, side, [](std::size_t x, std::size_t y) static {
                return std::array{(static_cast<float>(x) + 0.5F) * pixel, (static_cast<float>(y) + 0.5F) * pixel - half_width, half_width, 0.0F};
            });
            return Sheet{.side = side, .pixel = pixel, .page = page, .medium = medium, .places = places}.shade(image, 1);
        });
    };
    const auto even = drawn(0);
    const auto rimmed = drawn(0.8F);
    CHECK_THAT(mean(rimmed), WithinRel(mean(even), 0.005));
    CHECK(rimmed.front() > 3 * even.front());
    CHECK(rimmed[side * side / 2] < 0.5 * even[side * side / 2]);
}

}
