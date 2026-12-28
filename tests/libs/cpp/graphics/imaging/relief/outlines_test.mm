#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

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

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Distances reach a disc's edge through the nearest tile seam, inside and out, on square and long texels", "[gpu][relief]") {
    constexpr auto width = 80UZ;
    constexpr auto height = 40UZ;
    const auto [x0, y0, across] = GENERATE(table<double, double, double>({{40.2, 19.6, 1.0}, {4.3, 38.1, 1.0}, {4.3, 38.1, 0.5}, {40.2, 1.6, 2.0}}));
    const auto level = GENERATE(0.5F, 0.8F);
    with_image(width, height, [&](const Image& image) {
        constexpr double down = 0.01;
        const std::array texel{across * down, down};
        const double radius = 9.3 * std::max(texel[0], texel[1]);
        const auto offset = [](std::size_t at, double center, std::size_t size, double pitch) static {
            return std::remainder(static_cast<double>(at) + 0.5 - center, static_cast<double>(size)) * pitch;
        };
        const auto from = [&](std::size_t x, std::size_t y) { return std::array{offset(x, x0, width, texel[0]), offset(y, y0, height, texel[1])}; };
        const auto covered = [&](std::size_t x, std::size_t y) {
            const auto [u, v] = from(x, y);
            const double reach = std::hypot(u, v);
            const double share = std::clamp(0.5 - ((reach - radius) * reach / std::hypot(u * texel[0], v * texel[1])), 0.0, 1.0);
            return static_cast<float>(share < 0.5 ? 2.0 * share * double{level} : double{level} + ((2.0 * share - 1.0) * (1.0 - double{level})));
        };
        const Relief_passes passes{image};
        const auto mask = image.plane(width, height, [&](std::size_t x, std::size_t y) { return std::array{0.0F, covered(x, y), 0.0F, 1.0F}; });
        const auto distances = passes.target();
        test::metal::Operation_stage{width, height}.run(imaging_outline_plan,
            imaging_outline{
                .domain = {.texel_size = {static_cast<float>(texel[0]), static_cast<float>(texel[1])}, .across = metal_wrap_mode_code_periodic, .down = metal_wrap_mode_code_periodic},
                .boundary = {.level = level, .channel = 1U}
            },
            {.role = imaging_outline_role_distance, .object = distances},
            {{.role = imaging_outline_role_mask, .object = mask}});
        const auto observed = checked(image.gpu.read_texture<std::array<float, 4>>(distances));
        const auto coarse = std::max(texel[0], texel[1]);
        const auto expected = [&](std::size_t x, std::size_t y) {
            const auto [u, v] = from(x, y);
            return std::hypot(u, v) - radius;
        };
        image.each_pixel(observed, [&](std::size_t x, std::size_t y, const auto& found) {
            const auto [u, v] = from(x, y);
            const bool seam = (0.5 * width * texel[0]) - std::abs(u) < 2.0 * coarse || (0.5 * height * texel[1]) - std::abs(v) < 2.0 * coarse;
            CAPTURE(x, y, across, level, expected(x, y));
            CHECK(std::abs(double{found[0]} - expected(x, y)) < 0.5 * coarse);
            CHECK((seam || std::abs(std::hypot(u - (double{found[0]} * double{found[1]}), v - (double{found[0]} * double{found[2]})) - radius) < 0.25 * coarse));
        });
        const auto errors = std::views::indices(observed.size()) | std::views::transform([&](std::size_t at) { return std::abs(double{observed[at][0]} - expected(at % width, at / width)); });
        CHECK(std::ranges::fold_left(errors, 0.0, std::plus{}) < 0.05 * coarse * static_cast<double>(observed.size()));
    });
}

TEST_CASE("The border of a chart is no edge, and an edge in the next chart is none of this one", "[gpu][relief]") {
    constexpr auto length = 24UZ;
    constexpr auto breadth = 3UZ;
    const bool upright = GENERATE(false, true);
    const auto width = upright ? breadth : length;
    const auto height = upright ? length : breadth;
    with_image(width, height, [&](const Image& image) {
        constexpr double texel = 0.5;
        constexpr std::array borders{8UZ, 12UZ};
        constexpr std::array edges{3.0, 18.0};
        const auto along = [&](std::size_t x, std::size_t y) { return upright ? y : x; };
        const auto covered = [&](std::size_t at) { return at < borders[0] || at >= borders[1]; };
        const auto drawn = [&](std::size_t at) { return covered(at) && static_cast<double>(at) >= edges[at < borders[0] ? 0U : 1U]; };
        const auto channel = [&](auto value) {
            return image.plane(width, height, [&, value](std::size_t x, std::size_t y) { return std::array{value(along(x, y)) ? 1.0F : 0.0F, 0.0F, 0.0F, value(along(x, y)) ? 1.0F : 0.0F}; });
        };
        const auto charts = std::views::indices(width * height) | std::views::transform([&](std::size_t at) {
            const auto place = along(at % width, at / width);
            return place < borders[0] ? 1U : place >= borders[1] ? 2U : 0U;
        }) | std::ranges::to<std::vector<std::uint32_t>>();
        const auto distances = Relief_passes{image}.target();
        test::metal::Operation_stage{static_cast<std::uint32_t>(width), static_cast<std::uint32_t>(height)}.run(imaging_outline_plan,
            imaging_outline{.domain = {.texel_size = {float{texel}, float{texel}}, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp}, .boundary = {.level = 0.5F}},
            {.role = imaging_outline_role_distance, .object = distances},
            {{.role = imaging_outline_role_mask, .object = channel(drawn)},
                {.role = imaging_outline_role_coverage, .object = channel(covered)},
                {.role = imaging_outline_role_charts, .object = checked(image.gpu.texture(image.extent, MTLPixelFormatR32Uint, MTLTextureUsageShaderRead, std::as_bytes(std::span{charts})))}});
        image.each_pixel(checked(image.gpu.read_texture<std::array<float, 4>>(distances)), [&](std::size_t x, std::size_t y, const auto& found) {
            const auto place = along(x, y);
            const auto edge = edges[2U * place < borders[0] + borders[1] ? 0U : 1U];
            CAPTURE(upright, x, y);
            CHECK(std::abs(double{found[0]} - texel * (edge - static_cast<double>(place) - 0.5)) < 0.01 * texel);
        });
    });
}

TEST_CASE("Padding copies every plane from the nearest texel within its reach and leaves the rest", "[gpu][relief]") {
    with_image(3U, 2U, [](const Image& image) static {
        const Relief_passes passes{image};
        const auto plane = [&](float scale) { return image.plane(3U, 2U, [=](std::size_t x, std::size_t y) { return std::array{scale * static_cast<float>((y * 3U) + x), 0.0F, 0.0F, 1.0F}; }); };
        constexpr std::uint16_t none = 0xFFFFU;
        constexpr std::array<std::array<std::uint16_t, 2>, 6> sites{{{1U, 1U}, {none, none}, {0U, 0U}, {2U, 1U}, {none, none}, {2U, 0U}}};
        constexpr std::array<std::size_t, 6> expected{4U, 1U, 2U, 3U, 4U, 2U};
        const auto first = passes.target();
        const auto second = passes.target();
        const std::array steps{step("chart_padding",
            image.extent,
            {{.index = 0U, .texture = first}, {.index = 1U, .texture = second}, {.index = 8U, .texture = plane(1.0F)}, {.index = 9U, .texture = plane(-2.0F)}},
            {{.index = 0U, .buffer = checked(image.gpu.upload(sites))}, {.index = 1U, .buffer = image.uniform(Chart_padding{.squared_radius = 3U})}})};
        const auto copied = image.read(first, steps);
        const auto scaled = checked(image.gpu.read_texture<std::array<float, 4>>(second));
        std::ranges::for_each(std::views::indices(expected.size()), [&](std::size_t at) {
            const auto from = expected[at];
            CAPTURE(at);
            CHECK(static_cast<std::size_t>(copied[at][0]) == from);
            CHECK(static_cast<std::size_t>(-0.5F * scaled[at][0]) == from);
        });
    });
}

TEST_CASE("Values go on past a chart as the surface does, in this tile or the next, turned or mirrored with it and joined from both sides of the seam", "[gpu][relief]") {
    constexpr auto width = 7UZ;
    constexpr auto height = 2UZ;
    const float tiles = GENERATE(0.0F, -32.0F);
    with_image(width, height, [&](const Image& image) {
        struct Planes {
            std::array<std::array<double, 4>, 3> each;
        };

        struct Expected {
            std::size_t x;
            std::size_t y;
            Planes planes;
        };

        constexpr test::Tolerance close{.absolute = 1.0e-4};
        constexpr double half_turn = std::numbers::pi;
        constexpr double poison = 1000.0;
        constexpr metal_grid_origin first{.x = 16U, .y = 8U};
        constexpr double left = 30.0;
        constexpr double right = 150.0;
        const auto strength = [](std::size_t x, std::size_t y) static { return 0.2 + 0.1 * static_cast<double>(x) + 0.05 * static_cast<double>(y); };
        const auto name = [](std::size_t x, std::size_t y) static { return static_cast<double>(1U + x + width * y); };
        const auto facing = [](double degrees, double length, double named) static -> Planes {
            const double angle = degrees * half_turn / 180.0;
            const double across = length * std::cos(angle);
            const double down = length * std::sin(angle);
            return {
                .each = {
                    {{across, down, length, 0.0},
                        {0.5 + 0.5 * across, 0.5 - 0.5 * down, length * std::cos(2.0 * angle), length * std::sin(2.0 * angle)},
                        {std::remainder(-angle, half_turn), named, down, 0.0}}
                }
            };
        };
        const auto covered = [](std::size_t x, std::size_t y) static { return x < 2U || x == 4U || x == 5U || (x == 6U && y == 0U); };
        const auto stored = [&](std::size_t x, std::size_t y) { return facing(x < 2U ? left : right, strength(x, y), name(x, y)); };
        const auto source = [&](std::size_t index, bool far = false) {
            return image.plane(width, height, [&, index, far](std::size_t x, std::size_t y) {
                const auto held = stored(x, y).each[index];
                const bool elsewhere = !far && tiles != 0.0F && x == 0U;
                const auto lane = [&](std::size_t channel) { return static_cast<float>(index == 0U && channel == 3U ? static_cast<double>(x) : covered(x, y) && !elsewhere ? held[channel] : poison); };
                return std::array{lane(0U), lane(1U), lane(2U), lane(3U)};
            });
        };
        const auto coverage = image.plane(width, height, [&](std::size_t x, std::size_t y) { return std::array{x == 6U && covered(x, y) ? 0.25F : covered(x, y) ? 1.0F : 0.0F, 0.0F, 0.0F, 0.0F}; });
        const auto site = [&](std::size_t at) {
            const auto x = at % width;
            const auto y = at / width;
            return std::array{static_cast<std::uint16_t>(covered(x, y) ? x : x == 3U ? 4U : x - 1U), static_cast<std::uint16_t>(y)};
        };
        const auto sites = std::views::indices(width * height) | std::views::transform(site) | std::ranges::to<std::vector>();

        // --- [REQUEST]

        imaging_carried_planes carried{.source = first, .output = first, .beyond = {static_cast<float>(first.x) + tiles, static_cast<float>(first.y)}};
        std::ranges::fill(std::span{carried.lanes}.first(2U), imaging_carried_lane{.turn = imaging_turn_vector_down, .lanes = {0U, 1U}, .scale = 1.0F});
        carried.lanes[3] = {.turn = imaging_turn_kept};
        std::ranges::fill(std::span{carried.lanes}.subspan(4U, 2U), imaging_carried_lane{.turn = imaging_turn_vector_up, .lanes = {0U, 1U}, .scale = 0.5F, .bias = 0.5F});
        std::ranges::fill(std::span{carried.lanes}.subspan(6U, 2U), imaging_carried_lane{.turn = imaging_turn_moment, .lanes = {2U, 3U}, .scale = 1.0F});
        carried.lanes[8] = {.turn = imaging_turn_axis, .scale = 1.0F};
        carried.lanes[9] = {.turn = imaging_turn_name};
        carried.lanes[10] = {.turn = imaging_turn_vector_down, .lanes = {4U, 2U}, .scale = 1.0F};
        const auto continued = [&](std::uint32_t x, std::uint32_t y, packed_float2 texel, packed_float2 across, packed_float2 below) {
            return imaging_continuation{
                .at = {first.x + x, first.y + y}, .texel = {static_cast<float>(first.x) + tiles + texel.x, static_cast<float>(first.y) + texel.y}, .right = across, .down = below
            };
        };
        const std::array reached{
            continued(2U, 0U, {0.75F, 0.5F}, {0.0F, 1.0F}, {-1.0F, 0.0F}),
            continued(3U, 1U, {0.1F, 1.5F}, {-2.0F, 0.0F}, {0.0F, 2.0F}),
            continued(6U, 0U, {1.5F, 0.5F}, {0.0F, -1.0F}, {1.0F, 0.0F}),
            continued(3U, 0U, {1.5F, 0.5F}, {0.0F, 1.0F}, {1.0F, 0.0F})
        };
        constexpr float nowhere = std::numeric_limits<float>::max();
        const std::array ended{continued(2U, 0U, {nowhere, nowhere}, {}, {}), continued(3U, 1U, {-30.0F, 0.5F}, {1.0F, 0.0F}, {0.0F, 1.0F})};

        // --- [EXPECTATIONS]

        const auto blended = [](const Planes& a, const Planes& b, double share) static {
            Planes result = a;
            std::ranges::for_each(std::views::cartesian_product(std::views::indices(a.each.size()), std::views::indices(4UZ)), [&](const auto& at) {
                const auto [plane, lane] = at;
                result.each[plane][lane] = std::lerp(a.each[plane][lane], b.each[plane][lane], share);
            });
            return result;
        };
        const auto at_place = [&](std::size_t x, std::size_t y, Planes planes, double degrees, double named, double nearest) {
            planes.each[0][3] = static_cast<double>(x);
            planes.each[2] = {std::remainder(-degrees * half_turn / 180.0, half_turn), named, nearest, 0.0};
            return Expected{.x = x, .y = y, .planes = planes};
        };
        const std::array expected{
            at_place(2U, 0U, facing(left - 90.0, std::lerp(strength(0U, 0U), strength(1U, 0U), 0.25), 0.0), left - 90.0, name(0U, 0U), stored(1U, 0U).each[2][2]),
            at_place(3U, 1U, facing(180.0 - left, std::lerp(strength(0U, 1U), strength(4U, 1U), 0.4), 0.0), 180.0 - left, name(0U, 1U), stored(4U, 1U).each[2][2]),
            at_place(6U, 0U, blended(facing(left + 90.0, strength(1U, 0U), 0.0), stored(6U, 0U), 0.25), left + 90.0, name(1U, 0U), stored(6U, 0U).each[2][2]),
            at_place(3U, 0U, facing(90.0 - left, strength(1U, 0U), 0.0), 90.0 - left, name(1U, 0U), stored(4U, 0U).each[2][2])
        };

        const Relief_passes passes{image};
        const std::array outputs{passes.target(), passes.target(), passes.target()};
        const auto pass = [&](const auto& rows) {
            return step("imaging_chart_continuation",
                MTLSizeMake(rows.size(), 1U, 1U),
                {{.index = 0U, .texture = outputs[0]},
                    {.index = 1U, .texture = outputs[1]},
                    {.index = 2U, .texture = outputs[2]},
                    {.index = 8U, .texture = source(0U)},
                    {.index = 9U, .texture = source(1U)},
                    {.index = 10U, .texture = source(2U)},
                    {.index = 16U, .texture = coverage},
                    {.index = 17U, .texture = source(0U, true)},
                    {.index = 18U, .texture = source(1U, true)},
                    {.index = 19U, .texture = source(2U, true)}},
                {{.index = 0U, .buffer = checked(image.gpu.upload(sites))},
                    {.index = 1U, .buffer = image.uniform(carried)},
                    {.index = 2U, .buffer = checked(image.gpu.upload(rows))},
                    {.index = 3U, .buffer = checked(image.gpu.upload(sites))}});
        };
        const std::array steps{pass(reached), pass(ended)};
        const std::array observed{image.read(outputs[0], steps), checked(image.gpu.read_texture<std::array<float, 4>>(outputs[1])), checked(image.gpu.read_texture<std::array<float, 4>>(outputs[2]))};
        std::ranges::for_each(std::views::cartesian_product(expected, std::views::indices(outputs.size()), std::views::indices(4UZ)), [&](const auto& at) {
            const auto& [place, plane, lane] = at;
            const auto found = observed[plane][place.y * width + place.x][lane];
            CAPTURE(tiles, place.x, place.y, plane, lane, found, place.planes.each[plane][lane]);
            CHECK(close(found, place.planes.each[plane][lane]));
        });
    });
}

}
