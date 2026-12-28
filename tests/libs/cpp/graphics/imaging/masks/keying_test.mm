#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <bit>
#include <cstddef>
#include <ranges>
#include <span>
#include <vector>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/masks/keying.h"
}

namespace imaging {
namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr imaging_screen_key whole{
    .plate = {},
    .ground = {},
    .core = {},
    .holdout = {},
    .backings = {{.x = 0.1F, .y = 0.7F, .z = 0.2F}},
    .count = 1U,
    .light = {.x = 1, .y = 0.5F, .z = 0.25F},
    .balance = 0.5F,
    .subject = 0,
    .backing = 1,
    .spill = 1
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto keyed(const Image& image, const imaging_screen_key& key, std::span<const std::array<float, 4>> shot, std::vector<id<MTLAllocation>> reads = {}) -> std::vector<std::array<float, 4>> {
    return image.color_program({"imaging_screen_key"}, image.uniform(Instruction<imaging_screen_key>{.parameters = key}), shot, std::move(reads));
}

constexpr auto over(float gray, float coverage, const std::array<float, 4>& backing) -> std::array<float, 4> {
    const auto lit = [&](std::size_t lane) { return coverage * gray + (1 - coverage) * backing[lane]; };
    return {lit(0), lit(1), lit(2), 1};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Hair keyed by a clean plate keeps its coverage and loses the backing, bright or dim", "[gpu][masks]") {
    const auto coverage = GENERATE(0.0F, 0.25F, 1.0F);
    CAPTURE(coverage);
    constexpr std::array plate{std::array{0.1F, 0.7F, 0.2F, 1.0F}, std::array{0.05F, 0.35F, 0.1F, 1.0F}};
    constexpr float gray = 0.5F;
    with_image(plate.size(), 1, [&](const Image& image) {
        const auto clean = image.plane(plate, plate.size());
        auto key = whole;
        key.plate = std::bit_cast<metal_table_texture>(clean.gpuResourceID);
        const auto shot = plate | std::views::transform([&](const auto& backing) { return over(gray, coverage, backing); }) | std::ranges::to<std::vector>();
        const float held = coverage * gray;
        std::ranges::for_each(
            keyed(image, key, shot, {clean}), [&](const auto& pixel) { CHECK_THAT(pixel, Catch::Matchers::RangeEquals(std::array{held, held, held, coverage}, test::Tolerance{1e-6})); });
    });
}

TEST_CASE("Light the backing threw on a subject gives way to as much light of the new ground", "[gpu][masks]") {
    constexpr float thrown = 0.1F;
    constexpr float gray = 0.5F;
    const auto [red, green, blue] = whole.backings[0];
    with_image(1, 1, [&](const Image& image) {
        auto key = whole;
        key.subject = 2 * thrown;
        const auto actual = keyed(image, key, std::array{std::array{gray + thrown * red, gray + thrown * green, gray + thrown * blue, 1.0F}});
        CHECK_THAT(actual.front(), Catch::Matchers::RangeEquals(std::array{gray + thrown * whole.light.x, gray + thrown * whole.light.y, gray + thrown * whole.light.z, 1.0F}, test::Tolerance{1e-6}));
    });
}

}
