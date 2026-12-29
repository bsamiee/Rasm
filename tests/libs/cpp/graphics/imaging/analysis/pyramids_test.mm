#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <functional>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/imaging/analysis/pyramids.h"
#include "metal/operation.hxx"

namespace imaging {

namespace {

using Catch::Matchers::WithinRel;
using test::metal::Operation_stage;
using test::metal::Supplied;

// --- [FIXTURES] ------------------------------------------------------------------------

auto reduced(const Operation_stage& stage, const imaging_pyramid& settings, id<MTLTexture> source, std::uint32_t levels) -> std::vector<std::vector<std::array<float, 4>>> {
    const auto [width, height] = stage.size;
    const auto targets = std::views::indices(levels + 1U) | std::views::transform([&](std::uint32_t level) {
        return Supplied{.role = imaging_pyramid_role_level + level, .object = stage.plane({.width = std::max(width >> level, 1U), .height = std::max(height >> level, 1U)})};
    }) | std::ranges::to<std::vector>();
    const Supplied picture{.role = imaging_pyramid_role_picture, .object = source};
    stage.run(imaging_pyramid_plan, settings, targets, std::span{&picture, 1UZ});
    return targets | std::views::transform([](const Supplied& target) static { return Operation_stage::texels(static_cast<id<MTLTexture>>(target.object)); }) | std::ranges::to<std::vector>();
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Every level of a picture keeps the light of a single texel, and every level of a depth buffer its nearest and farthest", "[gpu][analysis]") {
    const auto [width, height] = GENERATE(table<std::uint32_t, std::uint32_t>({{64U, 64U}, {333U, 129U}, {130U, 1027U}, {1U, 77U}, {16'384U, 3U}}));
    const auto corner = GENERATE(0U, 1U, 2U);
    CAPTURE(width, height, corner);
    const auto count = width * height;
    const auto marked = corner * (count - 1U) / 2U;
    const auto levels = static_cast<std::uint32_t>(std::bit_width(std::max(width, height))) - 1U;
    @autoreleasepool {
        const Operation_stage stage{width, height};
        const auto lamp = stage.plane([&](std::uint32_t x, std::uint32_t y) { return std::array{y * width + x == marked ? 1.0F : 0.0F, 0.0F, 0.0F, 1.0F}; });
        std::ranges::for_each(reduced(stage, {.reduction = imaging_pyramid_reduction_mean}, lamp, levels), [&](const auto& level) {
            const auto sum = std::ranges::fold_left(level | std::views::transform([](const auto& texel) static { return double{texel[0]}; }), 0.0, std::plus{});
            CHECK_THAT(sum / static_cast<double>(level.size()), WithinRel(1.0 / static_cast<double>(count), 1e-4));
        });
        const auto depth = stage.filled(stage.size, MTLPixelFormatDepth32Float, [&](std::uint32_t x, std::uint32_t y) {
            const auto at = y * width + x;
            return at == marked ? 0.125F : at == (marked + 1U) % count ? 0.875F : 0.5F;
        });
        std::ranges::for_each(reduced(stage, {.reduction = imaging_pyramid_reduction_range}, depth, levels), [](const auto& level) static {
            CHECK(std::ranges::min(level | std::views::transform([](const auto& texel) static { return texel[0]; })) == 0.125F);
            CHECK(std::ranges::max(level | std::views::transform([](const auto& texel) static { return texel[1]; })) == 0.875F);
        });
    }
}

}
