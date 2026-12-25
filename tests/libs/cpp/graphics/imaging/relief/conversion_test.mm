#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <numbers>
#include <ranges>
#include <vector>

#include "catch2/tolerance.hpp"
#include "passes.hpp"

extern "C" {
#include "graphics/imaging/relief/conversion.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Heights return from the normals they shaded on a tile of any size, and relaxation holds them", "[gpu][relief]") {
    const auto [width, height] = GENERATE(table<std::size_t, std::size_t>({{64U, 64U}, {61U, 45U}}));
    with_image(width, height, [&](const Image& image) {
        constexpr float pitch = 0.002F;
        const auto signal = [&](std::size_t x, std::size_t y) {
            const double u = 2.0 * std::numbers::pi * static_cast<double>(x) / static_cast<double>(width);
            const double v = 2.0 * std::numbers::pi * static_cast<double>(y) / static_cast<double>(height);
            return 0.003 * (std::sin(u + v) + (0.5 * std::cos((2.0 * u) - v)) + (0.25 * std::sin(3.0 * v)));
        };
        const Relief_passes passes{image};
        const Relief_domain domain{.texel_size = {pitch, pitch}, .across = metal_wrap_mode_code_periodic, .down = metal_wrap_mode_code_periodic};
        const std::vector<test::metal::Buffer_binding> metric{{.index = 0U, .buffer = image.uniform(domain)}};
        const auto normals = passes.target();
        const auto heights = image.plane(width, height, [&](std::size_t x, std::size_t y) { return std::array{static_cast<float>(signal(x, y)), 0.0F, 0.0F, 1.0F}; });
        std::vector rises{passes.target()};
        std::vector steps{step("height_normals", image.extent, {{.index = 0U, .texture = normals}, {.index = 1U, .texture = heights}, {.index = 2U, .texture = passes.target()}}, metric),
            step("relief_rises", image.extent, {{.index = 0U, .texture = rises.front()}, {.index = 1U, .texture = normals}}, metric)};
        while (rises.back().width * rises.back().height > 1U) {
            const auto extent = MTLSizeMake((rises.back().width + 1U) / 2U, (rises.back().height + 1U) / 2U, 1U);
            const auto reduced = passes.target(extent);
            steps.push_back(step("relief_rises_reduced", extent, {{.index = 0U, .texture = reduced}, {.index = 1U, .texture = rises.back()}}));
            rises.push_back(reduced);
        }
        const auto solved = std::ranges::fold_left(rises | std::views::reverse, image.solid({}), [&](id<MTLTexture> coarse, id<MTLTexture> rise) {
            const auto extent = MTLSizeMake(rise.width, rise.height, 1U);
            const auto made = passes.target(extent);
            steps.push_back(step("relief_heights", extent, {{.index = 0U, .texture = made}, {.index = 1U, .texture = rise}, {.index = 2U, .texture = coarse}}));
            return made;
        });
        const auto relaxation = image.uniform(Relief_relaxation{.domain = domain, .relaxation = 0.8F});
        const auto relaxed = std::ranges::fold_left(std::views::iota(0, 8), solved, [&](id<MTLTexture> held, int) {
            const auto made = passes.target();
            steps.push_back(step("relief_relaxation",
                image.extent,
                {{.index = 0U, .texture = made}, {.index = 1U, .texture = rises.front()}, {.index = 2U, .texture = held}},
                {{.index = 0U, .buffer = relaxation}}));
            return made;
        });
        const auto observed = image.read(relaxed, steps);
        const auto mean = std::ranges::fold_left(observed, 0.0, [](double sum, const auto& texel) static { return sum + double{texel[0]}; }) / static_cast<double>(observed.size());
        const auto missed = std::views::transform([&](std::size_t at) { return std::abs(double{observed[at][0]} - mean - signal(at % width, at / width)); });
        const auto worst = std::ranges::max(std::views::indices(observed.size()) | missed);
        CAPTURE(width, height, worst);
        CHECK(worst < 0.04 * 0.003);
    });
}

TEST_CASE("Normals report the slope variance a coarser texel hides", "[gpu][relief]") {
    with_image(4U, 4U, [](const Image& image) static {
        constexpr auto side = 16UZ;
        const Relief_passes passes{image};
        const auto ridged = image.plane(side, side, [](std::size_t x, std::size_t) static { return std::array{(x / 2U) % 2U == 0U ? 0.0F : 0.5F, 0.0F, 0.0F, 1.0F}; });
        const Relief_domain settings{.texel_size = {1.0F, 1.0F}, .across = metal_wrap_mode_code_periodic, .down = metal_wrap_mode_code_periodic};
        const auto normals = passes.target();
        const auto moments = passes.target();
        const std::array steps{step("height_normals",
            image.extent,
            {{.index = 0U, .texture = normals}, {.index = 1U, .texture = ridged}, {.index = 2U, .texture = moments}},
            {{.index = 0U, .buffer = image.uniform(settings)}})};
        const auto variance = image.read(moments, steps);
        const auto facing = checked(image.gpu.read_texture<std::array<float, 4>>(normals));
        image.each_pixel(variance, [&](std::size_t x, std::size_t y, const auto& observed) {
            CAPTURE(x, y);
            CHECK_THAT(observed, Catch::Matchers::RangeEquals(std::array{0.0625, 0.0, 0.0, 1.0}, test::Tolerance{1e-6}));
            CHECK_THAT(facing[(y * 4U) + x], Catch::Matchers::RangeEquals(std::array{0.0, 0.0, 1.0, 1.0}, test::Tolerance{1e-6}));
        });
    });
}

TEST_CASE("Reductions in one step or two hold the range, mean, variance and histogram of an uneven field, holes left out", "[gpu][relief]") {
    constexpr auto width = 13UZ;
    constexpr auto height = 7UZ;
    const auto [split, hole] = GENERATE(table<std::size_t, std::size_t>({{1U, 45U}, {3U, width * height}}));
    with_image(1U, 1U, [&](const Image& image) {
        constexpr double base = 1000.0;
        const auto signal = [&](std::size_t at) { return at == hole ? std::numeric_limits<double>::quiet_NaN() : base + (0.125 * static_cast<double>((at * 37U) % 91U)); };
        const Relief_passes passes{image};
        const auto field = image.plane(width, height, [&](std::size_t x, std::size_t y) { return std::array{0.0F, static_cast<float>(signal((y * width) + x)), 0.0F, 1.0F}; });
        const auto middle = passes.target(MTLSizeMake(split, split, 1U));
        const auto whole = passes.target();
        constexpr std::uint32_t count = 7U;
        const auto bins = checked(image.gpu.upload(std::array<std::uint32_t, count>{}));
        const auto level = image.uniform(Relief_level{.reduced = 0U, .channel = 1U});
        const std::array steps{step("relief_statistics", MTLSizeMake(split, split, 1U), {{.index = 0U, .texture = middle}, {.index = 1U, .texture = field}}, {{.index = 0U, .buffer = level}}),
            step("relief_statistics",
                image.extent,
                {{.index = 0U, .texture = whole}, {.index = 1U, .texture = middle}},
                {{.index = 0U, .buffer = image.uniform(Relief_level{.reduced = 1U, .channel = 0U})}}),
            step("relief_histogram",
                MTLSizeMake(width, height, 1U),
                {{.index = 0U, .texture = field}, {.index = 1U, .texture = whole}},
                {{.index = 0U, .buffer = level}, {.index = 2U, .buffer = bins}, {.index = 3U, .buffer = image.uniform(count)}})};
        const auto observed = image.read(whole, steps).front();
        const auto samples = std::views::indices(width * height) | std::views::filter([&](std::size_t at) { return at != hole; }) | std::views::transform(signal) | std::ranges::to<std::vector>();
        const auto size = static_cast<double>(samples.size());
        const double mean = std::ranges::fold_left(samples, 0.0, std::plus{}) / size;
        const double variance = std::ranges::fold_left(samples, 0.0, [&](double sum, double sample) { return sum + ((sample - mean) * (sample - mean)); }) / size;
        const auto [low, high] = std::ranges::minmax(samples);
        CAPTURE(split, hole);
        CHECK_THAT(observed, Catch::Matchers::RangeEquals(std::array{mean, low, high, variance}, test::Tolerance{.absolute = 2e-3}));
        const auto expected = std::ranges::fold_left(samples, std::array<std::uint32_t, count>{}, [&](auto held, double sample) {
            ++held[std::min(static_cast<std::size_t>((sample - low) / (high - low) * count), std::size_t{count - 1U})];
            return held;
        });
        CHECK(std::ranges::equal(checked(image.gpu.read<std::uint32_t>(bins)), expected));
    });
}

TEST_CASE("Padding copies every plane from the donor texel and leaves texels without one", "[gpu][relief]") {
    with_image(3U, 2U, [](const Image& image) static {
        const Relief_passes passes{image};
        const auto plane = [&](float scale) { return image.plane(3U, 2U, [=](std::size_t x, std::size_t y) { return std::array{scale * static_cast<float>((y * 3U) + x), 0.0F, 0.0F, 1.0F}; }); };
        constexpr std::array donors{4U, ~0U, 0U, 5U, ~0U, 2U};
        const auto first = passes.target();
        const auto second = passes.target();
        const std::array steps{step("chart_padding",
            image.extent,
            {{.index = 0U, .texture = first}, {.index = 1U, .texture = second}, {.index = 8U, .texture = plane(1.0F)}, {.index = 9U, .texture = plane(-2.0F)}},
            {{.index = 2U, .buffer = checked(image.gpu.upload(donors))}})};
        const auto copied = image.read(first, steps);
        const auto scaled = checked(image.gpu.read_texture<std::array<float, 4>>(second));
        std::ranges::for_each(std::views::indices(donors.size()), [&](std::size_t at) {
            const auto from = donors[at] == ~0U ? at : std::size_t{donors[at]};
            CAPTURE(at);
            CHECK(static_cast<std::size_t>(copied[at][0]) == from);
            CHECK(static_cast<std::size_t>(-0.5F * scaled[at][0]) == from);
        });
    });
}

}
