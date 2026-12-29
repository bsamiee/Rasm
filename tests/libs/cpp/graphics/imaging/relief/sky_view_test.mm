#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>

#include "graphics/imaging/relief/heights.h"
#include "metal/image.hxx"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A spherical pit sees the sky through its opening alone, equally from every point inside", "[gpu][relief]") {
    constexpr auto side = 96UZ;
    constexpr double rim = 24.0;
    const auto [depth, texel] = GENERATE(table<double, double>({{8.0, 1.0}, {16.0, 1e-4}, {24.0, 1.0}}));
    with_image(side, side, [&](const Image& image) {
        const double radius = ((rim * rim) + (depth * depth)) / (2.0 * depth);
        const auto reach = [](std::size_t x, std::size_t y) static { return std::hypot(static_cast<double>(x) + 0.5 - (0.5 * side), static_cast<double>(y) + 0.5 - (0.5 * side)); };
        const auto heights = image.plane(side, side, [&](std::size_t x, std::size_t y) {
            const double at = std::min(reach(x, y), rim);
            return std::array{static_cast<float>(texel * (radius - depth - std::sqrt((radius * radius) - (at * at)))), 0.0F, 0.0F, 1.0F};
        });
        const auto pitch = static_cast<float>(texel);
        const imaging_relief_domain domain{.texel_size = {pitch, pitch}, .across = shading_texture_wrap_clamp, .down = shading_texture_wrap_clamp};
        const imaging_relief_sky_view settings{.radius = 64.0F * pitch, .slices = 16U, .steps = 24U};
        image.each_pixel(image.pass("imaging_relief_sky_view", {heights, nil, nil}, {image.uniform(settings), image.uniform(domain)}), [&](std::size_t x, std::size_t y, const auto& observed) {
            const double at = reach(x, y);
            const double inward = ((double{observed[0]} * ((0.5 * side) - 0.5 - static_cast<double>(x))) - (double{observed[1]} * ((0.5 * side) - 0.5 - static_cast<double>(y)))) / at;
            CAPTURE(depth, texel, x, y);
            CHECK(((at > 0.7 * rim && at < 1.7 * rim) || std::abs(double{observed[3]} - (at < rim ? 1.0 - (depth / (2.0 * radius)) : 1.0)) < 0.045));
            CHECK((at > 2.0 || observed[2] > 0.999F));
            CHECK((at < 0.4 * rim || at > 0.7 * rim || inward > 0.95 * double{std::hypot(observed[0], observed[1])}));
        });
    });
}

TEST_CASE("Sheets with nothing to hide the sky, no size or no height at a texel see all of it", "[gpu][relief]") {
    const auto [texel, radius, slices] = GENERATE(table<float, float, std::uint32_t>({{1.0F, 8.0F, 4U}, {1.0F, 0.0F, 4U}, {0.0F, 8.0F, 4U}, {1.0F, 8.0F, 0U}}));
    with_image(8U, 8U, [&](const Image& image) {
        const auto sheet = image.plane(8U, 8U, [](std::size_t x, std::size_t y) static { return std::array{x == 3U && y == 4U ? std::numeric_limits<float>::quiet_NaN() : 0.25F, 0.0F, 0.0F, 1.0F}; });
        const imaging_relief_domain domain{.texel_size = {texel, texel}, .across = shading_texture_wrap_clamp, .down = shading_texture_wrap_periodic};
        const imaging_relief_sky_view settings{.radius = radius, .slices = slices, .steps = 8U};
        const auto sky = image.pass("imaging_relief_sky_view", {sheet, nil, nil}, {image.uniform(settings), image.uniform(domain)});
        image.each_pixel(sky, [&](std::size_t x, std::size_t y, const auto& observed) {
            CAPTURE(texel, radius, slices, x, y);
            CHECK_THAT(observed, Catch::Matchers::RangeEquals(std::array{0.0, 0.0, 1.0, 1.0}, test::Tolerance{1e-5}));
        });
    });
}

TEST_CASE("Walls hide the sky through a periodic or mirrored edge and none stand past a clamped or empty one", "[gpu][relief]") {
    const auto [wrap, hidden] = GENERATE(table<shading_texture_wrap, bool>(
        {{shading_texture_wrap_transparent_black, false}, {shading_texture_wrap_clamp, false}, {shading_texture_wrap_periodic, true}, {shading_texture_wrap_mirror, true}}));
    const bool turned = GENERATE(false, true);
    constexpr auto side = 16U;
    test::metal::with_stage(side, side, [&](const test::metal::Operation_stage& stage) {
        const auto walls = stage.plane([&](std::uint32_t x, std::uint32_t y) {
            const auto at = turned ? y : x;
            return std::array{at == 1U || at == 13U ? 1000.0F : 0.0F, 0.0F, 0.0F, 1.0F};
        });
        const imaging_relief relief{
            .domain = {.texel_size = {1.0F, 1.0F}, .across = turned ? shading_texture_wrap_clamp : wrap, .down = turned ? wrap : shading_texture_wrap_clamp}, .sky_view = {.radius = 4.0F}
        };
        const auto sky = stage.picture(imaging_relief_plan, relief, imaging_relief_role_sky, {{.role = imaging_relief_role_heights, .object = walls}});
        const auto seen = sky[turned ? (side - 1U) * side + side / 2U : side / 2U * side + side - 1U][3];
        CAPTURE(wrap, turned, seen);
        CHECK((seen < 0.4F) == hidden);
    });
}

}
