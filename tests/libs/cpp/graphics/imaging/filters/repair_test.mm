#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <functional>
#include <random>
#include <ranges>
#include <string>
#include <utility>
#include <vector>

#include "metal/image.hpp"

extern "C" {
#include "graphics/imaging/filters/repair.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr NSUInteger side = 64;
constexpr NSUInteger first = 20;
constexpr NSUInteger last = 32;
constexpr float shift = 28.0F;

constexpr Imaging_repair from_the_right{
    .stage = repair_stage_density,
    .black = 0.0001F,
    .sampling = metal_sampling_code_nearest,
    .donors = 1,
    .donor = {{.motion = {}, .seconds = 1, .offset = {shift, 0}, .evidence = repair_evidence_copied}, {}}
};

constexpr auto in_hole(NSUInteger x, NSUInteger y) -> bool { return x >= first && x < last && y >= first && y < last; }

auto repaired(const Image& image, id<MTLTexture> source, id<MTLTexture> holes, const Imaging_repair& repair) -> std::vector<std::array<float, 4>> {
    const auto settings = image.uniform(repair);
    const auto size = [](std::size_t level) static { return MTLSizeMake(side >> level, side >> level, 1); };
    const auto planes = [&] {
        return std::views::indices(7UZ)
               | std::views::transform([&](std::size_t level) { return checked(image.gpu.texture(size(level), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)); })
               | std::ranges::to<std::vector>();
    };
    const auto known = planes();
    auto joined = planes();
    joined.back() = known.back();
    const auto pass = [&](std::string entry, std::size_t level, std::vector<test::metal::Texture_binding> textures) {
        return test::metal::Dispatch{.entry = std::move(entry), .grid = size(level), .buffers = {{.buffer = settings}}, .textures = std::move(textures)};
    };
    auto passes = std::vector<Step>{pass("imaging_repair_differences", 0, {{.texture = known[0]}, {.index = 1, .texture = source}, {.index = 2, .texture = holes}, {.index = 3, .texture = source}})};
    passes.append_range(std::views::iota(1UZ, known.size())
                        | std::views::transform([&](std::size_t level) { return pass("imaging_spread_reduced", level, {{.texture = known[level]}, {.index = 1, .texture = known[level - 1]}}); }));
    passes.append_range(std::views::indices(known.size() - 1) | std::views::reverse | std::views::transform([&](std::size_t level) {
        return pass("imaging_spread_joined", level, {{.texture = joined[level]}, {.index = 1, .texture = known[level]}, {.index = 2, .texture = joined[level + 1]}});
    }));
    return image.pass(pass("imaging_repaired", 0, {{.index = 2, .texture = source}, {.index = 3, .texture = holes}, {.index = 4, .texture = source}, {.index = 8, .texture = joined[0]}}), passes);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A hole filled from a darker area takes the light around it and keeps the grain", "[gpu][filters]") {
    constexpr float grain = 0.15F;
    std::mt19937 draws{1};
    std::normal_distribution<float> clumps{0.0F, grain};
    with_image(side, side, [&](const Image& image) {
        const auto stops = [&](NSUInteger x) { return (x < 38U ? -1.0F : -3.0F) + clumps(draws); };
        const auto source = image.plane(side, side, [&](NSUInteger x, NSUInteger y) {
            const float level = in_hole(x, y) ? 8.0F : std::exp2(stops(x));
            return std::array{level, level, level, 1.0F};
        });
        const auto holes = image.plane(side, side, [](NSUInteger x, NSUInteger y) static { return std::array{0.0F, 0.0F, 0.0F, in_hole(x, y) ? 1.0F : 0.0F}; });
        const auto actual = repaired(image, source, holes, from_the_right);
        const auto filled = std::views::indices(side * side) | std::views::filter([](NSUInteger at) static { return in_hole(at % side, at / side); }) | std::views::transform([&](NSUInteger at) {
            return static_cast<double>(std::log2(actual[at][1]));
        }) | std::ranges::to<std::vector>();
        const auto mean = std::ranges::fold_left(filled, 0.0, std::plus{}) / static_cast<double>(filled.size());
        const auto spread = std::sqrt(std::ranges::fold_left(filled, 0.0, [&](double sum, double level) { return sum + ((level - mean) * (level - mean)); }) / static_cast<double>(filled.size()));
        CHECK_THAT(mean, Catch::Matchers::WithinAbs(-1.0, 0.1));
        CHECK_THAT(spread, Catch::Matchers::WithinRel(static_cast<double>(grain), 0.25));
    });
}

}
