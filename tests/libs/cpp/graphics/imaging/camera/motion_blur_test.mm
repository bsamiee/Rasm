#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/camera/motion_blur.h"
}

namespace {

using Catch::Matchers::WithinAbs;
using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr std::uint32_t frame_width = 256;
constexpr std::uint32_t frame_height = 48;
constexpr float half_second = 0.5F;

struct Walker {
    double place;
    double speed;
    double distance;
    float light;

    auto covers(double x, double moment) const -> bool { return std::abs(x - place - speed * moment) < 8.0; }
};

constexpr Walker nearer{.place = 90.0, .speed = 120.0, .distance = 3.0, .light = 0.2F};
constexpr Walker farther{.place = 150.0, .speed = -100.0, .distance = 5.0, .light = 0.5F};

auto exposing(imaging_shutter shutter) -> imaging_motion_blur {
    return {
        .shutter = shutter,
        .motion = {.across = {1.0F, 0.0F}, .down = {0.0F, 1.0F}, .span = 1.0F, .moment = 0.0F, .confident = 0U, .fit = picture_fit_stretched},
        .depth = {.scale = 1.0F, .offset = 0.0F, .empty = std::numeric_limits<float>::infinity(), .reciprocal = 0U},
        .light = {0.0F, 1.0F},
        .discontinuity = 0.5F,
        .reach = 4.0F,
        .taps = imaging_motion_blur_tap_limit,
        .poses = 0U,
        .seed = {}
    };
}

auto street(double x, double moment, std::span<const Walker> walkers) -> std::array<double, 3> {
    const auto found = std::ranges::find_if(walkers, [&](const Walker& walker) { return walker.covers(x, moment); });
    return found != walkers.end() ? std::array{double{found->light}, found->speed, found->distance} : std::array{1.0, 0.0, 12.0};
}

auto averaged(double first, double last, auto sample) -> double {
    constexpr auto moments = 4096UZ;
    return std::ranges::fold_left(std::views::indices(moments), 0.0, [&](double sum, std::size_t index) { return sum + sample(std::lerp(first, last, (static_cast<double>(index) + 0.5) / moments)); })
           / static_cast<double>(moments);
}

auto gray(double light) -> std::array<float, 4> {
    const auto lane = static_cast<float>(light);
    return {lane, lane, lane, 1.0F};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Two people crossing in opposite directions each cover the wall for as long as they stand before it", "[gpu][camera]") {
    constexpr std::array walkers{nearer, farther};
    @autoreleasepool {
        const Operation_stage stage{frame_width, frame_height};
        const auto seen = [&](std::uint32_t x) { return street(x + 0.5, 0.0, walkers); };
        const imaging_motion_blur_scene scene{.blur = exposing({.seconds = half_second}), .poses = nullptr};
        const auto actual = stage.picture(imaging_motion_blur_plan,
            scene,
            imaging_motion_blur_role_picture,
            {{.role = imaging_motion_blur_role_scene, .object = stage.plane([&](std::uint32_t x, std::uint32_t) { return gray(seen(x)[0]); })},
                {.role = imaging_motion_blur_role_motion, .object = stage.plane([&](std::uint32_t x, std::uint32_t) { return std::array{static_cast<float>(seen(x)[1]), 0.0F, 0.0F, 0.0F}; })},
                {.role = imaging_motion_blur_role_depth, .object = stage.plane([&](std::uint32_t x, std::uint32_t) { return gray(seen(x)[2]); })},
                {.role = imaging_motion_blur_role_behind, .object = stage.plane([](std::uint32_t, std::uint32_t) static { return gray(1.0); })}});
        std::ranges::for_each(std::views::indices(frame_width), [&](std::uint32_t x) {
            CAPTURE(x);
            const auto expected = averaged(-0.25, 0.25, [&](double moment) { return street(x + 0.5, moment, walkers)[0]; });
            CHECK_THAT(double{actual[std::size_t{frame_height / 2U} * frame_width + x][0]}, WithinAbs(expected, 0.04));
        });
    }
}

TEST_CASE("Half a second out of the pictures of a clip follows someone who turns around, as one picture cannot", "[gpu][camera]") {
    constexpr auto pictures = 12UZ;
    constexpr auto along = [](double moment) static { return 128.0 + 60.0 * std::sin(std::numbers::pi * moment / 0.4); };
    constexpr auto pace = [](double moment) static { return 60.0 * std::numbers::pi / 0.4 * std::cos(std::numbers::pi * moment / 0.4); };
    constexpr auto lit = [](double x, double moment) static { return std::abs(x - along(moment)) < 8.0; };
    @autoreleasepool {
        const Operation_stage stage{frame_width, frame_height};
        const auto dark = stage.plane([](std::uint32_t, std::uint32_t) static { return gray(0.0); });
        const auto exposed = std::ranges::fold_left(std::views::indices(pictures), dark, [&](id<MTLTexture> before, std::size_t index) {
            const auto moment = double{half_second} * ((static_cast<double>(index) + 0.5) / pictures - 0.5);
            auto blur = exposing({.seconds = half_second, .phase = static_cast<float>(-moment / double{half_second})});
            blur.light = {static_cast<float>(index) / pictures, static_cast<float>(index + 1UZ) / pictures};
            const auto texels = stage.picture(imaging_motion_blur_plan,
                imaging_motion_blur_scene{.blur = blur, .poses = nullptr},
                imaging_motion_blur_role_picture,
                {{.role = imaging_motion_blur_role_scene, .object = stage.plane([&](std::uint32_t x, std::uint32_t) { return gray(lit(x + 0.5, moment) ? 1.0 : 0.0); })},
                    {.role = imaging_motion_blur_role_motion,
                        .object = stage.plane([&](std::uint32_t x, std::uint32_t) { return std::array{lit(x + 0.5, moment) ? static_cast<float>(pace(moment)) : 0.0F, 0.0F, 0.0F, 0.0F}; })},
                    {.role = imaging_motion_blur_role_depth, .object = stage.plane([&](std::uint32_t x, std::uint32_t) { return gray(lit(x + 0.5, moment) ? 2.0 : 9.0); })},
                    {.role = imaging_motion_blur_role_behind, .object = dark},
                    {.role = imaging_motion_blur_role_exposed, .object = before}});
            return stage.plane([&](std::uint32_t x, std::uint32_t y) { return texels[std::size_t{y} * frame_width + x]; });
        });
        std::vector<std::array<float, 4>> actual(std::size_t{frame_width} * frame_height);
        [exposed getBytes:actual.data() bytesPerRow:frame_width * sizeof(actual.front()) fromRegion:MTLRegionMake2D(0U, 0U, frame_width, frame_height) mipmapLevel:0U];
        std::ranges::for_each(std::views::indices(frame_width), [&](std::uint32_t x) {
            CAPTURE(x);
            const auto expected = averaged(-0.25, 0.25, [&](double moment) { return lit(x + 0.5, moment) ? 1.0 : 0.0; });
            CHECK_THAT(double{actual[std::size_t{frame_height / 2U} * frame_width + x][0]}, WithinAbs(expected, 0.05));
        });
    }
}

TEST_CASE("An approaching wall blurs by the motion found where its light came from", "[gpu][camera]") {
    constexpr double growth = 1.2;
    constexpr double middle = frame_width / 2.0;
    constexpr auto wall = [](double x) static { return 0.5 + 0.4 * std::sin(0.35 * x); };
    @autoreleasepool {
        const Operation_stage stage{frame_width, frame_height};
        const auto actual = stage.picture(imaging_motion_blur_plan,
            imaging_motion_blur_scene{.blur = exposing({.seconds = half_second, .phase = 0.5F}), .poses = nullptr},
            imaging_motion_blur_role_picture,
            {{.role = imaging_motion_blur_role_scene, .object = stage.plane([&](std::uint32_t x, std::uint32_t) { return gray(wall(x + 0.5)); })},
                {.role = imaging_motion_blur_role_motion, .object = stage.plane([&](std::uint32_t x, std::uint32_t y) {
                     return std::array{static_cast<float>(growth * (x + 0.5 - middle)), static_cast<float>(growth * (y + 0.5 - frame_height / 2.0)), 0.0F, 0.0F};
                 })}});
        std::ranges::for_each(std::views::iota(8U, frame_width - 8U), [&](std::uint32_t x) {
            CAPTURE(x);
            const auto expected = averaged(0.0, 0.5, [&](double moment) { return wall(middle + (x + 0.5 - middle) / (1.0 + growth * moment)); });
            CHECK_THAT(double{actual[std::size_t{frame_height / 2U} * frame_width + x][0]}, WithinAbs(expected, 0.02));
        });
    }
}

TEST_CASE("A turned camera sees each direction where a pinhole draws it, through a shifted lens too", "[camera]") {
    const auto rise = GENERATE(0.0F, 0.3F);
    const auto [column, row] = GENERATE(table<double, double>({{0.0, 0.0}, {300.0, 200.0}, {77.0, 150.0}}));
    CAPTURE(rise, column, row);
    constexpr double angle = 0.3;
    shading_camera_lens lens{};
    lens.width = 300U;
    lens.height = 200U;
    lens.center = {0.1F, rise};
    lens.size = {1.2F, 0.8F};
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

TEST_CASE("The share of light let in by a moment undoes the moment of a share, for any blades and place", "[camera]") {
    const auto shutter = GENERATE(imaging_shutter{.seconds = 0.004F, .readout = {0.0F, 0.0035F}},
        imaging_shutter{.seconds = 0.004F, .opening = 0.25F, .closing = 0.25F},
        imaging_shutter{.seconds = 2.0F, .opening = 0.8F, .closing = 0.7F, .phase = -0.5F, .readout = {0.1F, -0.3F}});
    const auto light = GENERATE(0.0F, 0.1F, 0.5F, 0.93F, 1.0F);
    const packed_float2 place = GENERATE(packed_float2{0.0F, 0.0F}, packed_float2{0.5F, 0.5F}, packed_float2{1.0F, 0.2F});
    CAPTURE(shutter.seconds, shutter.opening, light, place.x, place.y);
    const auto moment = imaging_shutter_moment(shutter, light, place);
    const auto span = imaging_shutter_span(shutter, {0.0F, 1.0F});
    CHECK_THAT(imaging_shutter_share(shutter, moment, place), WithinAbs(double{light}, 1e-3));
    CHECK(moment >= span.x - 1e-5F);
    CHECK(moment <= span.y + 1e-5F);
}
