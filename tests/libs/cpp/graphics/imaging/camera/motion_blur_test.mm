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
#include <ranges>
#include <vector>

#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/camera/motion_blur.h"
}

namespace {

using Catch::Matchers::WithinAbs;
using test::metal::Operation_stage;

// --- [TYPES] ---------------------------------------------------------------------------

struct Walker {
    double place;
    double speed;
    double distance;
    double light;
};

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr std::uint32_t frame_width = 256;
constexpr std::uint32_t frame_height = 48;
constexpr std::array walkers{Walker{.place = 90.0, .speed = 120.0, .distance = 3.0, .light = 0.2}, Walker{.place = 150.0, .speed = -100.0, .distance = 5.0, .light = 0.5}};

auto street(double x, double moment) -> Walker {
    const auto found = std::ranges::find_if(walkers, [&](const Walker& walker) { return std::abs(x - walker.place - walker.speed * moment) < 8.0; });
    return found != walkers.end() ? *found : Walker{.place = x, .speed = 0.0, .distance = 12.0, .light = 1.0};
}

auto exposing(const imaging_shutter& shutter) -> imaging_motion_blur {
    return {
        .shutter = shutter,
        .motion = {.across = {1.0F, 0.0F}, .down = {0.0F, 1.0F}, .span = 1.0F, .moment = 0.0F, .confident = 0U, .fit = picture_fit_stretched},
        .depth = {.scale = 1.0F, .offset = 0.0F, .empty = std::numeric_limits<float>::infinity(), .reciprocal = 0U},
        .light = {0.0F, 1.0F},
        .discontinuity = 0.5F,
        .reach = 4.0F,
        .taps = imaging_motion_blur_tap_limit
    };
}

auto exposed(const imaging_shutter& shutter, double delay, auto sample) -> double {
    constexpr auto moments = 4096UZ;
    const auto sum = std::ranges::fold_left(std::views::indices(moments), std::array{0.0, 0.0}, [&](const std::array<double, 2>& held, std::size_t index) {
        const auto passed = (static_cast<double>(index) + 0.5) / moments;
        const auto open = std::min({passed / double{shutter.opening}, (1.0 - passed) / double{shutter.closing}, 1.0});
        return std::array{held[0] + open * std::invoke(sample, delay + double{shutter.seconds} * (passed - 0.5 + double{shutter.phase})), held[1] + open};
    });
    return sum[0] / sum[1];
}

auto gray(double light) -> std::array<float, 4> {
    const auto lane = static_cast<float>(light);
    return {lane, lane, lane, 1.0F};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("People who cross each cover the wall for as long as they stand before it, through any shutter, in one picture or out of twelve", "[gpu][camera]") {
    const auto [shutter, pictures] =
        GENERATE(table<imaging_shutter, std::size_t>({{{.seconds = 0.5F}, 1UZ}, {{.seconds = 0.5F}, 12UZ}, {{.seconds = 0.5F, .opening = 0.4F, .closing = 0.3F, .readout = {0.1F, 0.0F}}, 1UZ}}));
    CAPTURE(shutter.opening, shutter.readout.x, pictures);
    @autoreleasepool {
        const Operation_stage stage{frame_width, frame_height};
        const auto wall = stage.plane([](std::uint32_t, std::uint32_t) static { return gray(1.0); });
        const std::vector nothing(std::size_t{frame_width} * frame_height, std::array<float, 4>{});
        const auto actual = std::ranges::fold_left(std::views::indices(pictures), nothing, [&](const std::vector<std::array<float, 4>>& before, std::size_t index) {
            const auto share = [&](double place) { return static_cast<float>(place / static_cast<double>(pictures)); };
            const auto phase = 0.5F - share(static_cast<double>(index) + 0.5);
            const auto seen = [&](auto lane) {
                return stage.plane([=](std::uint32_t x, std::uint32_t) { return gray(std::invoke(lane, street(x + 0.5, -double{phase} * double{shutter.seconds}))); });
            };
            auto blur = exposing(shutter);
            blur.shutter.phase = phase;
            blur.light = {share(static_cast<double>(index)), share(static_cast<double>(index) + 1.0)};
            return stage.picture(imaging_motion_blur_plan,
                imaging_motion_blur_scene{.blur = blur},
                imaging_motion_blur_role_picture,
                {{.role = imaging_motion_blur_role_scene, .object = seen(&Walker::light)},
                    {.role = imaging_motion_blur_role_motion, .object = stage.plane([=](std::uint32_t x, std::uint32_t) {
                         return std::array{static_cast<float>(street(x + 0.5, -double{phase} * double{shutter.seconds}).speed), 0.0F, 0.0F, 0.0F};
                     })},
                    {.role = imaging_motion_blur_role_depth, .object = seen(&Walker::distance)},
                    {.role = imaging_motion_blur_role_behind, .object = wall},
                    {.role = imaging_motion_blur_role_exposed, .object = stage.plane([&](std::uint32_t x, std::uint32_t y) { return before[std::size_t{y} * frame_width + x]; })}});
        });
        std::ranges::for_each(std::views::indices(frame_width), [&](std::uint32_t x) {
            CAPTURE(x);
            const auto delay = double{shutter.readout.x} * ((x + 0.5) / frame_width - 0.5);
            const auto expected = exposed(shutter, delay, [&](double moment) { return street(x + 0.5, moment).light; });
            CHECK_THAT(double{actual[std::size_t{frame_height / 2U} * frame_width + x][0]}, WithinAbs(expected, 0.04));
        });
    }
}

TEST_CASE("An approaching wall blurs by the motion found where its light came from", "[gpu][camera]") {
    constexpr double growth = 1.2;
    constexpr double middle = frame_width / 2.0;
    constexpr imaging_shutter shutter{.seconds = 0.5F, .phase = 0.5F};
    constexpr auto wall = [](double x) static { return 0.5 + 0.4 * std::sin(0.35 * x); };
    @autoreleasepool {
        const Operation_stage stage{frame_width, frame_height};
        const auto motion = [](std::uint32_t x, std::uint32_t y) static {
            return std::array{static_cast<float>(growth * (x + 0.5 - middle)), static_cast<float>(growth * (y + 0.5 - frame_height / 2.0)), 0.0F, 0.0F};
        };
        const auto actual = stage.picture(imaging_motion_blur_plan,
            imaging_motion_blur_scene{.blur = exposing(shutter)},
            imaging_motion_blur_role_picture,
            {{.role = imaging_motion_blur_role_scene, .object = stage.plane([&](std::uint32_t x, std::uint32_t) { return gray(wall(x + 0.5)); })},
                {.role = imaging_motion_blur_role_motion, .object = stage.plane(motion)}});
        std::ranges::for_each(std::views::iota(8U, frame_width - 8U), [&](std::uint32_t x) {
            CAPTURE(x);
            const auto expected = exposed(shutter, 0.0, [&](double moment) { return wall(middle + (x + 0.5 - middle) / (1.0 + growth * moment)); });
            CHECK_THAT(double{actual[std::size_t{frame_height / 2U} * frame_width + x][0]}, WithinAbs(expected, 0.02));
        });
    }
}

TEST_CASE("A turned camera sees each direction where a pinhole draws it, through a shifted lens too", "[camera]") {
    const auto rise = GENERATE(0.0F, 0.3F);
    const auto [column, row] = GENERATE(table<double, double>({{0.0, 0.0}, {300.0, 200.0}, {77.0, 150.0}}));
    CAPTURE(rise, column, row);
    constexpr double angle = 0.3;
    const shading_camera_lens lens{.width = 300U, .height = 200U, .center = {0.1F, rise}, .size = {1.2F, 0.8F}};
    const auto pose = imaging_camera_turned(lens, {0.0F, static_cast<float>(std::sin(angle / 2.0)), 0.0F, static_cast<float>(std::cos(angle / 2.0))});
    const auto across = 0.1 + (column / 300.0 - 0.5) * 1.2;
    const auto up = double{rise} - (row / 200.0 - 0.5) * 0.8;
    const auto forward = std::cos(angle) + across * std::sin(angle);
    const auto seen_across = (across * std::cos(angle) - std::sin(angle)) / forward;
    const auto seen_up = up / forward;
    const auto carried = [&](auto lane) { return column * double{pose.rows[0].*lane} + row * double{pose.rows[1].*lane} + double{pose.rows[3].*lane}; };
    const auto depth = carried(&packed_float4::w);
    CHECK_THAT(carried(&packed_float4::x) / depth, WithinAbs(((seen_across - 0.1) / 1.2 + 0.5) * 300.0, 1e-2));
    CHECK_THAT(carried(&packed_float4::y) / depth, WithinAbs((0.5 - (seen_up - double{rise}) / 0.8) * 200.0, 1e-2));
}
