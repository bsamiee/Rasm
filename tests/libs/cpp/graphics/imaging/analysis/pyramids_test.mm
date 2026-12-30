#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <ranges>
#include <vector>

#include "graphics/imaging/analysis/pyramids.h"
#include "metal/bindings.hxx"
#include "metal/buffer.hxx"
#include "metal/operation.hxx"

namespace imaging {

using Catch::Matchers::WithinRel;
using test::metal::Operation_stage;
using test::metal::Supplied;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Every level of a picture keeps the light of a single texel, and every level of a depth buffer its nearest and farthest", "[gpu][analysis]") {
    const auto [width, height] = GENERATE(table<std::uint32_t, std::uint32_t>({{64U, 64U}, {333U, 129U}, {130U, 1027U}, {1U, 77U}, {16'384U, 3U}}));
    const auto corner = GENERATE(0U, 1U, 2U);
    CAPTURE(width, height, corner);
    const auto count = width * height;
    const auto marked = corner * (count - 1U) / 2U;
    test::metal::with_stage(width, height, [&](const Operation_stage& stage) {
        const auto each_level = [&](imaging_pyramid_reduction reduction, id<MTLTexture> source, auto visit) {
            const auto targets = std::views::indices(static_cast<std::uint32_t>(std::bit_width(std::max(width, height))))
                                 | std::views::transform([&](std::uint32_t level) { return stage.target({.width = std::max(width >> level, 1U), .height = std::max(height >> level, 1U)}); })
                                 | std::ranges::to<std::vector>();
            stage.run(imaging_pyramid_plan,
                imaging_pyramid{.reduction = reduction},
                test::metal::supplied(imaging_pyramid_role_level, targets),
                std::array{Supplied{.role = imaging_pyramid_role_picture, .object = source}});
            std::ranges::for_each(targets, [&](id<MTLTexture> level) { visit(test::metal::texels(level)); });
        };
        const auto lamp = stage.plane([&](std::uint32_t x, std::uint32_t y) { return std::array{y * width + x == marked ? 1.0F : 0.0F, 0.0F, 0.0F, 1.0F}; });
        each_level(imaging_pyramid_reduction_mean, lamp, [&](const auto& level) {
            const auto sum = std::ranges::fold_left(level | std::views::elements<0>, 0.0, [](double total, float value) static { return total + double{value}; });
            CHECK_THAT(sum / static_cast<double>(level.size()), WithinRel(1.0 / static_cast<double>(count), 1e-4));
        });
        const auto depth = stage.plane(
            stage.size,
            [&](std::uint32_t x, std::uint32_t y) {
                const auto at = y * width + x;
                return at == marked ? 0.125F : at == (marked + 1U) % count ? 0.875F : 0.5F;
            },
            MTLPixelFormatDepth32Float);
        each_level(imaging_pyramid_reduction_range, depth, [](const auto& level) static {
            CHECK(std::ranges::min(level | std::views::elements<0>) == 0.125F);
            CHECK(std::ranges::max(level | std::views::elements<1>) == 0.875F);
        });
    });
}

}
