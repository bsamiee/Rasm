#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <functional>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>

#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include "graphics/imaging/relief/heights.h"
#include "graphics/shading/textures.h"
#include "metal/bindings.hxx"
#include "metal/buffer.hxx"
#include "metal/image.hxx"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace imaging {

namespace {

using test::metal::Operation_stage;
using test::metal::Supplied;

// --- [VALUES] --------------------------------------------------------------------------

constexpr imaging_relief_domain unit_clamped{.texel_size = {1.0F, 1.0F}, .across = shading_texture_wrap_clamp, .down = shading_texture_wrap_clamp};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A normal map gives back the heights it was made from, on a tile of any size with long texels", "[gpu][relief]") {
    const auto [width, height] = GENERATE(table<std::uint32_t, std::uint32_t>({{64U, 64U}, {61U, 45U}}));
    CAPTURE(width, height);
    constexpr double turn = 2.0 * std::numbers::pi;
    constexpr double amplitude = 0.003;
    constexpr std::array pitch{0.002, 0.003};
    test::metal::with_stage(width, height, [&](const Operation_stage& stage) {
        const auto normals = stage.plane([&](std::uint32_t x, std::uint32_t y) {
            const double u = turn * x / width;
            const double v = turn * y / height;
            const double right = amplitude * (std::cos(u + v) - std::sin(2.0 * u - v)) * turn / (width * pitch[0]);
            const double down = amplitude * (std::cos(u + v) + 0.5 * std::sin(2.0 * u - v) + 0.75 * std::cos(3.0 * v)) * turn / (height * pitch[1]);
            const double length = std::hypot(right, down, 1.0);
            return std::array{static_cast<float>(-right / length), static_cast<float>(down / length), static_cast<float>(1.0 / length), 1.0F};
        });
        const imaging_relief relief{
            .domain = {.texel_size = {static_cast<float>(pitch[0]), static_cast<float>(pitch[1])}, .across = shading_texture_wrap_periodic, .down = shading_texture_wrap_periodic}, .cycles = 2U
        };
        const auto found = stage.picture<float>(imaging_relief_plan, relief, imaging_relief_role_heights, {{.role = imaging_relief_role_normals, .object = normals}});
        const auto mean = std::ranges::fold_left(found, 0.0, [](double sum, float value) static { return sum + double{value}; }) / (width * height);
        stage.each_pixel(found, [&](std::uint32_t x, std::uint32_t y, float pixel) {
            const double u = turn * x / width;
            const double v = turn * y / height;
            CAPTURE(x, y);
            CHECK(std::abs(double{pixel} - mean - amplitude * (std::sin(u + v) + 0.5 * std::cos(2.0 * u - v) + 0.25 * std::sin(3.0 * v))) < 0.02 * amplitude);
        });
    });
}

TEST_CASE("A mip level of normals keeps the mean slope, and states how the slopes it hides vary on each axis and together", "[gpu][relief]") {
    constexpr auto side = 16U;
    test::metal::with_stage(side, side, [](const Operation_stage& stage) static {
        const auto ridged = stage.plane([](std::uint32_t x, std::uint32_t y) static { return std::array{0.0F, ((x + y) % 4U == 0U ? 0.5F : 0.0F) + 0.125F * static_cast<float>(y), 0.0F, 1.0F}; });
        const auto normals = stage.target(MTLPixelFormatRGBA32Float, true);
        const auto spreads = stage.target(MTLPixelFormatRGBA32Float, true);
        stage.run(imaging_relief_plan,
            imaging_relief{.domain = {.texel_size = {0.5F, 0.25F}, .across = shading_texture_wrap_periodic, .down = shading_texture_wrap_clamp}, .channel = 1U},
            std::array{Supplied{.role = imaging_relief_role_normal_levels, .object = normals}, Supplied{.role = imaging_relief_role_spread_levels, .object = spreads}},
            std::array{Supplied{.role = imaging_relief_role_heights, .object = ridged}});
        const auto holds = [&](id<MTLTexture> levels, const std::array<double, 4>& expected) {
            std::ranges::for_each(test::metal::texels(levels, 2U) | std::views::drop(4) | std::views::take(8),
                [&](const auto& texel) { CHECK_THAT(texel, Catch::Matchers::RangeEquals(expected, test::Tolerance{1e-3})); });
        };
        holds(normals, {0.0, 0.5 / std::hypot(0.5, 1.0), 1.0 / std::hypot(0.5, 1.0), 1.0});
        holds(spreads, {0.125, -0.25, 0.5, 1.0});
    });
}

TEST_CASE("A hole in a slope counts for nothing far off, and beside it normals and the way downhill stay those of the slope", "[gpu][relief]") {
    constexpr auto side = 16U;
    test::metal::with_stage(side, side, [](const Operation_stage& stage) static {
        constexpr double rise = 0.3;
        constexpr imaging_relief relief{.domain = unit_clamped};
        const auto missing = [](std::uint32_t x, std::uint32_t y) static { return x > 5U && x < 10U && y > 5U && y < 10U; };
        const auto sloped =
            stage.plane([&](std::uint32_t x, std::uint32_t y) { return std::array{missing(x, y) ? std::numeric_limits<float>::quiet_NaN() : static_cast<float>(rise * x), 0.0F, 0.0F, 1.0F}; });
        const Supplied heights{.role = imaging_relief_role_heights, .object = sloped};
        const auto levels = stage.target(MTLPixelFormatR32Float, true);
        stage.run(imaging_relief_plan, relief, {.role = imaging_relief_role_levels, .object = levels}, {heights});
        const auto normals = stage.picture(imaging_relief_plan, relief, imaging_relief_role_normals, {heights});
        const auto downhill = stage.picture(imaging_relief_plan, relief, imaging_relief_role_flow, {heights});
        const double length = std::hypot(rise, 1.0);
        CHECK_THAT(test::metal::texels<float>(levels, 3U), Catch::Matchers::RangeEquals(std::array{3.3 * rise, 11.7 * rise, 3.3 * rise, 11.7 * rise}, test::Tolerance{1e-3}));
        stage.each_pixel(normals, [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& normal) {
            const auto& flow = downhill[y * side + x];
            const bool beside = x > 3U && x < 12U && (y == 4U || y == 5U || y == 10U || y == 11U);
            CAPTURE(x, y, flow);
            CHECK_THAT(normal, Catch::Matchers::RangeEquals(missing(x, y) ? std::array{0.0, 0.0, 1.0, 0.0} : std::array{-rise / length, 0.0, 1.0 / length, 1.0}, test::Tolerance{1e-5}));
            CHECK((!beside || flow[0] < -0.8F));
        });
    });
}

TEST_CASE("A missing height takes the coarser heights there are around it, and stays missing where there are none", "[gpu][relief]") {
    with_image(8U, 1U, [](const Image& image) static {
        constexpr float none = std::numeric_limits<float>::quiet_NaN();
        const auto row = [&](const auto& heights) {
            return checked(image.gpu.texture(MTLSizeMake(heights.size(), 1U, 1U), MTLPixelFormatR32Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, std::as_bytes(std::span{heights})));
        };
        const auto fine = row(std::array{1.0F, 2.0F, 3.0F, 4.0F, none, none, none, none});
        const auto coarse = row(std::array{1.5F, 3.5F, none, none});
        const auto filled = image.read<float>(fine,
            std::array{Step{test::metal::Dispatch{
                .entry = "imaging_height_fill",
                .grid = image.extent,
                .buffers = {{.index = 1U, .buffer = image.uniform(unit_clamped)}},
                .textures = {{.index = 0U, .texture = fine}, {.index = 1U, .texture = coarse}}
            }}});
        CHECK_THAT(std::span{filled}.first(5U), Catch::Matchers::RangeEquals(std::array{1.0, 2.0, 3.0, 4.0, 3.5}, test::Tolerance{1e-6}));
        CHECK(std::ranges::all_of(filled | std::views::drop(5), [](float height) static { return std::isnan(height); }));
    });
}

TEST_CASE("Levels of an uneven field are the mean of the heights under them, a hole left out", "[gpu][relief]") {
    constexpr auto width = 13U;
    constexpr auto height = 7U;
    static constexpr auto count = width * height;
    const auto hole = GENERATE(count / 2U, count);
    const auto signal = [](std::uint32_t at) static { return 1000.0 + 0.125 * (at * 37U % count); };
    test::metal::with_stage(width, height, [&](const Operation_stage& stage) {
        const auto field = stage.plane([&](std::uint32_t x, std::uint32_t y) {
            const auto at = y * width + x;
            return std::array{0.0F, at == hole ? std::numeric_limits<float>::quiet_NaN() : static_cast<float>(signal(at)), 0.0F, 1.0F};
        });
        const auto levels = stage.target(MTLPixelFormatR32Float, true);
        stage.run(imaging_relief_plan,
            imaging_relief{.domain = unit_clamped, .channel = 1U},
            {.role = imaging_relief_role_levels, .object = levels},
            {{.role = imaging_relief_role_heights, .object = field}});
        const auto sum = std::ranges::fold_left(std::views::indices(count) | std::views::filter([&](std::uint32_t at) { return at != hole; }) | std::views::transform(signal), 0.0, std::plus{});
        const auto kept = count - (hole < count ? 1U : 0U);
        CAPTURE(hole);
        CHECK_THAT(double{test::metal::texels<float>(levels, levels.mipmapLevelCount - 1U).front()}, Catch::Matchers::WithinAbs(sum / static_cast<double>(kept), 2e-3));
    });
}

TEST_CASE("Principal curvatures of a quadric come back in order and point along the most convex", "[gpu][relief]") {
    constexpr auto side = 17U;
    const double angle = GENERATE(0.0, 0.6);
    const auto [most, least] = GENERATE(table<double, double>({{0.02, 0.0}, {0.02, 0.02}, {0.0, -0.02}, {-0.02, -0.02}, {0.02, -0.01}}));
    test::metal::with_stage(side, side, [&](const Operation_stage& stage) {
        const auto quadric = stage.plane([&](std::uint32_t x, std::uint32_t y) {
            constexpr double center = 0.5 * (side - 1U);
            const double u = x - center;
            const double v = y - center;
            const double along = u * std::cos(angle) + v * std::sin(angle);
            const double aside = v * std::cos(angle) - u * std::sin(angle);
            return std::array{static_cast<float>(-0.5 * (most * along * along + least * aside * aside)), 0.0F, 0.0F, 1.0F};
        });
        constexpr imaging_relief relief{.domain = unit_clamped, .curvature = {.radius = 1.0F}};
        const auto found = stage.picture(imaging_relief_plan, relief, imaging_relief_role_curvature, {{.role = imaging_relief_role_heights, .object = quadric}})[side * side / 2U];
        CAPTURE(most, least, angle, found);
        CHECK_THAT(std::span{found}.first(2U), Catch::Matchers::RangeEquals(std::array{most, least}, test::Tolerance{1e-5}));
        CHECK((most <= least || std::abs(double{found[2]} * std::cos(angle) + double{found[3]} * std::sin(angle)) > 0.999));
    });
}

}
