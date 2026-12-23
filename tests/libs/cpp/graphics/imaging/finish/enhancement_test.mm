#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <bit>
#include <cstddef>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "catch2/tolerance.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/finish/enhancement.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("The detail pyramid adds each level's band at its own gain down the deepest pyramid", "[gpu][finish]") {
    constexpr std::size_t depth = 14;
    constexpr float input_gray = 0.8F;
    constexpr float band = 0.05F;

    struct Pyramid {
        Detail_pyramid tone;
        std::array<Instruction<Detail_level>, depth> levels;
    };

    static_assert(offsetof(Pyramid, levels) == 32);
    with_image(4, 4, [](const Image& image) static {
        const auto pictures = std::views::iota(1UZ, depth + 1) | std::views::transform([&](std::size_t level) {
            const float gray = input_gray - (band * static_cast<float>(level));
            return image.solid({gray, gray, gray, 1.0F});
        }) | std::ranges::to<std::vector>();
        const auto level = [&](std::size_t at) {
            return Instruction<Detail_level>{
                .parameters = {.picture = std::bit_cast<metal_table_texture>(pictures[at].gpuResourceID), .gain = 1 + (static_cast<float>(at + 1) / static_cast<float>(depth))}
            };
        };
        const Pyramid pyramid{
            .tone = {.luminance = {.x = 0.25F, .y = 0.5F, .z = 0.25F}, .edge = 1000, .shadows = 1, .highlights = 1, .levels = depth},
            .levels = [&]<std::size_t... At>(std::index_sequence<At...>) { return std::array{level(At)...}; }(std::make_index_sequence<depth>{})
        };
        const auto actual = image.pass("detail_pyramid",
            {image.solid({input_gray, input_gray, input_gray, 1.0F}, image.extent.width, image.extent.height)},
            {image.uniform(pyramid), image.uniform(metal_grid_origin{})},
            {pictures.begin(), pictures.end()});
        image.each_pixel(actual, [](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) static {
            CAPTURE(x, y);
            constexpr float sharpened = input_gray + band * static_cast<float>(depth + 1) / 2;
            CHECK_THAT(std::span{texel}.first<3>(), Catch::Matchers::RangeEquals(std::views::repeat(sharpened, 3), test::Tolerance{1e-5}));
            CHECK(texel[3] == 1.0F);
        });
    });
}

}
