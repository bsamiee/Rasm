#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <bit>
#include <ranges>
#include <vector>

#include "graphics/shading/primitives.h"
#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/color/channels.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A matte shows the table entry of each whole index and clears every other pixel", "[gpu][color]") {
    constexpr auto table = std::to_array<std::array<float, 4>>({{0.125F, 0.25F, 0.375F, 0.5F}, {0.625F, 0.75F, 0.875F, 1}, {0.0625F, 0.1875F, 0.3125F, 0.4375F}});
    constexpr std::array indices{0.0F, 2.0F, 1.0F, 3.0F, 1.5F, -1.0F, 0x1p32F};
    constexpr std::array<std::array<float, 4>, indices.size()> expected{table[0], table[2], table[1]};
    with_image(indices.size(), 1, [&](const Image& image) {
        const auto entries = image.plane(table, table.size());
        const auto input = indices | std::views::transform([](float index) static { return std::array{index, 1.0F, 1.0F, 1.0F}; }) | std::ranges::to<std::vector>();
        const auto actual = image.color_program("imaging_matte", Matte_parameters{.table = std::bit_cast<metal_table_texture>(entries.gpuResourceID)}, input, {entries});
        CHECK_THAT(actual, Catch::Matchers::RangeEquals(expected));
    });
}

}
