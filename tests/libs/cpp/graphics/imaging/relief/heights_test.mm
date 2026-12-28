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
#include <span>
#include <vector>

#include "metal/operation.hpp"
#include "passes.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/relief/measurement.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

auto level_of(const Image& image, const imaging_relief& relief, imaging_relief_role role, id<MTLTexture> heights, NSUInteger level) -> std::vector<std::array<float, 4>> {
    MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:heights.width height:heights.height mipmapped:YES];
    descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    const id<MTLTexture> levels = [image.gpu.device() newTextureWithDescriptor:descriptor];
    const test::metal::Operation_stage stage{static_cast<std::uint32_t>(heights.width), static_cast<std::uint32_t>(heights.height)};
    stage.run(imaging_relief_plan, relief, {.role = role, .object = levels}, {{.role = imaging_relief_role_heights, .object = heights}});
    return checked(image.gpu.read_texture<std::array<float, 4>>(levels, MTLRegionMake2D(0U, 0U, heights.width >> level, heights.height >> level), level));
}

}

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
        const test::metal::Operation_stage stage{static_cast<std::uint32_t>(width), static_cast<std::uint32_t>(height)};
        const imaging_relief relief{
            .domain = {.texel_size = {pitch, pitch}, .across = metal_wrap_mode_code_periodic, .down = metal_wrap_mode_code_periodic}, .relaxation = {.relaxation = 0.8F, .passes = 8U}
        };
        const auto normals = passes.target();
        const auto heights = image.plane(width, height, [&](std::size_t x, std::size_t y) { return std::array{static_cast<float>(signal(x, y)), 0.0F, 0.0F, 1.0F}; });
        stage.run(imaging_relief_plan, relief, {.role = imaging_relief_role_normals, .object = normals}, {{.role = imaging_relief_role_heights, .object = heights}});
        const auto observed = stage.picture(imaging_relief_plan, relief, imaging_relief_role_heights, {{.role = imaging_relief_role_normals, .object = normals}});
        const auto mean = std::ranges::fold_left(observed, 0.0, [](double sum, const auto& texel) static { return sum + double{texel[0]}; }) / static_cast<double>(observed.size());
        const auto missed = std::views::transform([&](std::size_t at) { return std::abs(double{observed[at][0]} - mean - signal(at % width, at / width)); });
        const auto worst = std::ranges::max(std::views::indices(observed.size()) | missed);
        CAPTURE(width, height, worst);
        CHECK(worst < 0.04 * 0.003);
    });
}

TEST_CASE("A mip level of normals keeps the mean slope and states the variance its texels hide", "[gpu][relief]") {
    with_image(16U, 16U, [](const Image& image) static {
        constexpr double lean = 0.5;
        const auto ridged = image.plane(
            16U, 16U, [](std::size_t x, std::size_t y) static { return std::array{0.0F, ((x / 2U) % 2U == 0U ? 0.0F : 0.5F) + (static_cast<float>(lean) * static_cast<float>(y)), 0.0F, 1.0F}; });
        const imaging_relief relief{.domain = {.texel_size = {1.0F, 1.0F}, .across = metal_wrap_mode_code_periodic, .down = metal_wrap_mode_code_clamp}, .channel = 1U};
        const double length = std::hypot(lean, 1.0);
        const auto holds = [&](imaging_relief_role role, const std::array<double, 4>& expected) {
            const auto found = level_of(image, relief, role, ridged, 2U);
            REQUIRE(found.size() == 16UZ);
            std::ranges::for_each(found, [&](const auto& texel) { CHECK_THAT(texel, Catch::Matchers::RangeEquals(expected, test::Tolerance{1e-3})); });
        };
        holds(imaging_relief_role_spread_levels, {0.0625, 0.0, 0.0, 1.0});
        holds(imaging_relief_role_normal_levels, {0.0, lean / length, 1.0 / length, 1.0});
    });
}

TEST_CASE("The last mip level of heights with holes is the mean of the heights there are", "[gpu][relief]") {
    with_image(4U, 4U, [](const Image& image) static {
        const auto patchy = image.plane(4U, 4U, [](std::size_t x, std::size_t y) static {
            const bool dense = x < 2U && y < 2U;
            return std::array{dense ? 1.0F : x == 3U && y == 0U ? 6.0F : std::numeric_limits<float>::quiet_NaN(), 0.0F, 0.0F, 1.0F};
        });
        const imaging_relief relief{.domain = {.texel_size = {1.0F, 1.0F}, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp}};
        const auto whole = level_of(image, relief, imaging_relief_role_levels, patchy, 2U);
        CHECK(std::abs(double{whole.front()[0]} - 2.0) < 1e-3);
    });
}

TEST_CASE("A missing height takes the coarser heights there are around it, and stays missing where there are none", "[gpu][relief]") {
    with_image(8U, 1U, [](const Image& image) static {
        constexpr float none = std::numeric_limits<float>::quiet_NaN();
        const auto row = [&](MTLTextureUsage usage, const auto& heights) {
            return checked(image.gpu.texture(MTLSizeMake(heights.size(), 1U, 1U), MTLPixelFormatR32Float, usage, std::as_bytes(std::span{heights})));
        };
        const auto fine = row(MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, std::array{1.0F, 2.0F, 3.0F, 4.0F, none, none, none, none});
        const auto coarse = row(MTLTextureUsageShaderRead, std::array{1.5F, 3.5F, none, none});
        const Relief_domain domain{.texel_size = {1.0F, 1.0F}, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp};
        const std::array steps{step("imaging_height_fill", image.extent, {{.index = 0U, .texture = fine}, {.index = 1U, .texture = coarse}}, {{.index = 1U, .buffer = image.uniform(domain)}})};
        const auto filled = image.read<float>(fine, steps);
        CHECK_THAT(std::span{filled}.first(5U), Catch::Matchers::RangeEquals(std::array{1.0, 2.0, 3.0, 4.0, 3.5}, test::Tolerance{1e-6}));
        CHECK(std::ranges::all_of(filled | std::views::drop(5), [](float height) static { return std::isnan(height); }));
    });
}

TEST_CASE("The way downhill beside a hole follows the slope around it", "[gpu][relief]") {
    with_image(16U, 16U, [](const Image& image) static {
        const auto sloped = image.plane(16U, 16U, [](std::size_t x, std::size_t y) static {
            const bool missing = x > 5U && x < 10U && y > 5U && y < 10U;
            return std::array{missing ? std::numeric_limits<float>::quiet_NaN() : 0.3F * static_cast<float>(x), 0.0F, 0.0F, 1.0F};
        });
        const imaging_relief relief{.domain = {.texel_size = {1.0F, 1.0F}, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp}};
        const test::metal::Operation_stage stage{16U, 16U};
        const auto downhill = stage.picture(imaging_relief_plan, relief, imaging_relief_role_flow, {{.role = imaging_relief_role_heights, .object = sloped}});
        const auto beside = std::views::cartesian_product(std::views::iota(4UZ, 12UZ), std::array{4UZ, 5UZ, 10UZ, 11UZ});
        std::ranges::for_each(beside, [&](const auto& at) {
            const auto& [x, y] = at;
            const auto& flow = downhill[(y * 16U) + x];
            CAPTURE(x, y, flow[0], flow[1]);
            CHECK(flow[0] < -0.8F);
        });
    });
}

TEST_CASE("Normals beside a border or a hole take the side that is there, and a hole covers nothing", "[gpu][relief]") {
    constexpr auto side = 8UZ;
    constexpr auto hole = 27UZ;
    with_image(side, side, [](const Image& image) static {
        constexpr std::array pitch{0.5F, 0.25F};
        const Relief_passes passes{image};
        const auto plane = image.plane(side, side, [&](std::size_t x, std::size_t y) {
            const float height = (0.3F * pitch[0] * static_cast<float>(x)) - (0.2F * pitch[1] * static_cast<float>(y));
            return std::array{(y * side) + x == hole ? std::numeric_limits<float>::quiet_NaN() : height, 0.0F, 0.0F, 1.0F};
        });
        const Relief_domain domain{.texel_size = {pitch[0], pitch[1]}, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp};
        const auto normals = passes.target();
        const std::array steps{step("height_normals",
            image.extent,
            {{.index = 0U, .texture = normals}, {.index = 1U, .texture = plane}, {.index = 2U, .texture = passes.target()}},
            {{.index = 1U, .buffer = image.uniform(domain)}})};
        const double length = std::hypot(0.3, 0.2, 1.0);
        image.each_pixel(image.read(normals, steps), [&](std::size_t x, std::size_t y, const auto& observed) {
            const auto expected = (y * side) + x == hole ? std::array{0.0, 0.0, 1.0, 0.0} : std::array{-0.3 / length, -0.2 / length, 1.0 / length, 1.0};
            CAPTURE(x, y);
            CHECK_THAT(observed, Catch::Matchers::RangeEquals(expected, test::Tolerance{1e-5}));
        });
    });
}

TEST_CASE("Normals reduced level by level hold the slope and hidden variance of one reduction", "[gpu][relief]") {
    with_image(3U, 3U, [](const Image& image) static {
        constexpr auto side = 27UZ;
        const Relief_passes passes{image};
        const auto heights = image.plane(side, side, [](std::size_t x, std::size_t y) static { return std::array{static_cast<float>(((x * 7U) + (y * 11U)) % 13U) / 13.0F, 0.0F, 0.0F, 1.0F}; });
        const std::vector<test::metal::Buffer_binding> metric{
            {.index = 1U, .buffer = image.uniform(Relief_domain{.texel_size = {1.0F, 1.0F}, .across = metal_wrap_mode_code_periodic, .down = metal_wrap_mode_code_periodic})}
        };
        const auto middle = MTLSizeMake(9U, 9U, 1U);
        const std::array normals{passes.target(), passes.target(middle), passes.target()};
        const std::array moments{passes.target(), passes.target(middle), passes.target()};
        const auto reduced = [&](std::size_t level, MTLSize grid, id<MTLTexture> relief, id<MTLTexture> facing, id<MTLTexture> hidden) {
            return step("height_normals",
                grid,
                {{.index = 0U, .texture = normals[level]},
                    {.index = 1U, .texture = relief},
                    {.index = 2U, .texture = moments[level]},
                    {.index = 3U, .texture = facing},
                    {.index = 4U, .texture = hidden}},
                metric);
        };
        const std::array steps{reduced(0U, image.extent, heights, nil, nil), reduced(1U, middle, heights, nil, nil), reduced(2U, image.extent, nil, normals[1], moments[1])};
        const auto chained = image.read(moments[2], steps);
        const auto direct = checked(image.gpu.read_texture<std::array<float, 4>>(moments[0]));
        const auto facing = checked(image.gpu.read_texture<std::array<float, 4>>(normals[0]));
        const auto turned = checked(image.gpu.read_texture<std::array<float, 4>>(normals[2]));
        image.each_pixel(chained, [&](std::size_t x, std::size_t y, const auto& observed) {
            const auto at = (y * 3U) + x;
            CAPTURE(x, y);
            CHECK_THAT(observed, Catch::Matchers::RangeEquals(direct[at], test::Tolerance{1e-5}));
            CHECK_THAT(turned[at], Catch::Matchers::RangeEquals(facing[at], test::Tolerance{1e-5}));
        });
    });
}

TEST_CASE("Reductions in one step or two hold the range, mean and variance of an uneven field, holes left out", "[gpu][relief]") {
    constexpr auto width = 13UZ;
    constexpr auto height = 7UZ;
    const auto [split, hole] = GENERATE(table<std::size_t, std::size_t>({{1U, 45U}, {3U, width * height}, {3U, 45U}}));
    with_image(1U, 1U, [&](const Image& image) {
        constexpr double base = 1000.0;
        const auto signal = [&](std::size_t at) { return at == hole ? std::numeric_limits<double>::quiet_NaN() : base + (0.125 * static_cast<double>((at * 37U) % 91U)); };
        const Relief_passes passes{image};
        const auto field = image.plane(width, height, [&](std::size_t x, std::size_t y) { return std::array{0.0F, static_cast<float>(signal((y * width) + x)), 0.0F, 1.0F}; });
        const auto size = MTLSizeMake(split, split, 1U);
        const auto middle = passes.target(size);
        const auto filled = passes.target(size);
        const auto whole = passes.target();
        const std::array steps{
            step("relief_statistics",
                size,
                {{.index = 0U, .texture = middle}, {.index = 1U, .texture = field}, {.index = 2U, .texture = filled}, {.index = 3U, .texture = nil}},
                {{.index = 0U, .buffer = image.uniform(Relief_level{.reduced = 0U, .channel = 1U})}}),
            step("relief_statistics",
                image.extent,
                {{.index = 0U, .texture = whole}, {.index = 1U, .texture = middle}, {.index = 2U, .texture = nil}, {.index = 3U, .texture = filled}},
                {{.index = 0U, .buffer = image.uniform(Relief_level{.reduced = 1U, .channel = 0U})}})
        };
        const auto observed = image.read(whole, steps).front();
        const auto samples = std::views::indices(width * height) | std::views::filter([&](std::size_t at) { return at != hole; }) | std::views::transform(signal) | std::ranges::to<std::vector>();
        const auto count = static_cast<double>(samples.size());
        const double mean = std::ranges::fold_left(samples, 0.0, std::plus{}) / count;
        const double variance = std::ranges::fold_left(samples, 0.0, [&](double sum, double sample) { return sum + ((sample - mean) * (sample - mean)); }) / count;
        const auto [low, high] = std::ranges::minmax(samples);
        CAPTURE(split, hole);
        CHECK_THAT(observed, Catch::Matchers::RangeEquals(std::array{mean, low, high, variance}, test::Tolerance{.absolute = 2e-3}));
    });
}

TEST_CASE("Principal curvatures of a quadric come back in order and point along the most convex", "[gpu][relief]") {
    const auto [first, second] = GENERATE(table<double, double>({{0.02, 0.0}, {0.02, 0.02}, {0.0, -0.02}, {-0.02, -0.02}, {0.02, -0.01}}));
    const double angle = GENERATE(0.0, 0.6);
    constexpr auto middle = 8UZ;
    constexpr auto side = 2UZ * middle + 1UZ;
    with_image(side, side, [&](const Image& image) {
        const auto heights = image.plane(side, side, [&](std::size_t x, std::size_t y) {
            const double u = static_cast<double>(x) - middle;
            const double v = static_cast<double>(y) - middle;
            const double across = (u * std::cos(angle)) + (v * std::sin(angle));
            const double down = (v * std::cos(angle)) - (u * std::sin(angle));
            return std::array{static_cast<float>(-0.5 * ((first * across * across) + (second * down * down))), 0.0F, 0.0F, 1.0F};
        });
        const Relief_domain domain{.texel_size = {1.0F, 1.0F}, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp};
        const Relief_curvature settings{.radius = 1.0F};
        const auto [most, least, x, y] = image.pass("relief_curvature", {heights}, {image.uniform(settings), image.uniform(domain)})[(side * side) / 2];
        CAPTURE(first, second, angle);
        CHECK_THAT((std::array{most, least}), Catch::Matchers::RangeEquals(std::array{first, second}, test::Tolerance{1e-5}));
        CHECK((first - second < 1e-9 || std::abs((double{x} * std::cos(angle)) + (double{y} * std::sin(angle))) > 0.999));
    });
}

}
