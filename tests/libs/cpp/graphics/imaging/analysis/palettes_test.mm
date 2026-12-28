#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <vector>

#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/analysis/palettes.h"
#include "graphics/shading/color/spaces.h"
}

namespace imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr std::uint32_t width = 10U;
constexpr std::uint32_t height = 4U;
constexpr std::array inks{std::array{0.125F, 0.0625F, 0.25F, 1.0F}, std::array{0.5F, 0.125F, 0.0F, 1.0F}, std::array{0.25F, 0.875F, 0.375F, 1.0F}};

constexpr auto ink_at = [](std::uint32_t x) static { return x < 4U ? 0UZ : x < 7U ? 1UZ : 2UZ; };

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A palette holds each flat color with its share, the middle of its area and the pixels it took", "[gpu][analysis]") {
    const auto perceived = GENERATE(0U, 1U);
    CAPTURE(perceived);
    const imaging_palette palette{.count = 3U, .turns = 4U, .samples = 0U, .perceived = perceived, .gamut = rec709_gamut};
    const auto painted = [](std::uint32_t x, std::uint32_t y) static { return y == 0U ? std::array{9.0F, 9.0F, 9.0F, 0.0F} : inks[ink_at(x)]; };
    @autoreleasepool {
        const test::metal::Operation_stage stage{width, height};
        const test::metal::Supplied quantities{.role = imaging_palette_role_quantities, .object = stage.plane(painted)};
        const auto found = stage.picture(imaging_palette_plan, palette, imaging_palette_role_palette, {quantities}, {.width = 3U, .height = 2U});
        const std::vector expected{
            std::array{0.125F, 0.0625F, 0.25F, 0.4F},
            std::array{0.5F, 0.125F, 0.0F, 0.3F},
            std::array{0.25F, 0.875F, 0.375F, 0.3F},
            std::array{0.2F, 0.625F, 0.0F, 12.0F},
            std::array{0.55F, 0.625F, 0.0F, 9.0F},
            std::array{0.85F, 0.625F, 0.0F, 9.0F}
        };
        std::ranges::for_each(std::views::zip(found, expected), [](const auto& row) static {
            const auto& [texel, wanted] = row;
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(wanted, test::Tolerance{4e-6}));
        });
        const auto labels = stage.picture(imaging_palette_plan, palette, imaging_palette_role_labels, {quantities});
        std::ranges::for_each(std::views::indices(labels.size()), [&](std::size_t at) {
            const auto x = static_cast<std::uint32_t>(at) % width;
            CAPTURE(at);
            CHECK(labels[at][0] == (at < width ? -1.0F : static_cast<float>(ink_at(x))));
        });
    }
}

TEST_CASE("Entries no pixel took are painted in the color most pixels took", "[gpu][analysis]") {
    const auto samples = GENERATE(0U, 5U);
    CAPTURE(samples);
    @autoreleasepool {
        const test::metal::Operation_stage stage{width, height};
        const imaging_palette palette{.count = 6U, .turns = 2U, .samples = samples, .perceived = 0U, .gamut = rec709_gamut};
        const auto entries = stage.picture(imaging_palette_plan,
            palette,
            imaging_palette_role_entries,
            {{.role = imaging_palette_role_quantities, .object = stage.plane([](std::uint32_t, std::uint32_t) static { return inks[1]; })}},
            {.width = 6U, .height = 1U});
        CHECK_THAT(entries, Catch::Matchers::RangeEquals(std::vector(6UZ, inks[1])));
    }
}

}
