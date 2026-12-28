#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <initializer_list>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include "metal/image.hpp"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/filters/blur.h"
}

namespace imaging {

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;
using test::metal::Operation_stage;
using test::metal::Supplied;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr float gaussian_softness = 0.42F;
constexpr float flat_softness = 16.0F;

auto framed(std::uint32_t reads = 256U) -> imaging_blur_frame { return {.pixel = 1.0F, .reads = reads, .primaries = shading_color_primaries_rec709, .exact = 1U}; }

auto even(packed_float2 radius, float angle, imaging_blur_edge edge, float softness = gaussian_softness) -> imaging_blur {
    return {.radius = radius, .angle = angle, .opening = imaging_blur_opening_even, .softness = softness, .edge = edge};
}

auto trailing(packed_float2 travel) -> imaging_path_blur {
    return {
        .travel = travel,
        .center = {0.5F, 0.5F},
        .order = 1.0F,
        .roundness = 1.0F,
        .shutter = {.phase = -0.5F},
        .reach = std::numeric_limits<float>::infinity(),
        .softness = flat_softness,
        .edge = imaging_blur_edge_transparent
    };
}

auto white(double light) -> std::array<float, 4> {
    const auto lane = static_cast<float>(light);
    return {lane, lane, lane, lane};
}

auto point_at(const Operation_stage& stage, std::uint32_t column, std::uint32_t row) -> id<MTLTexture> {
    return stage.plane([=](std::uint32_t x, std::uint32_t y) { return white(x == column && y == row ? 1.0 : 0.0); });
}

auto blurred(const Operation_stage& stage, const imaging_blur& blur, std::initializer_list<Supplied> supplied) -> std::vector<std::array<float, 4>> {
    return stage.picture(imaging_blur_plan, imaging_blur_work{.blur = blur, .frame = framed()}, imaging_blur_role_picture, supplied);
}

auto smeared(const Operation_stage& stage, const imaging_path_blur& blur, std::uint32_t reads, std::initializer_list<Supplied> supplied) -> std::vector<std::array<float, 4>> {
    const motion_field turns{.across = {1.0F, 0.0F}, .down = {0.0F, 1.0F}, .span = 1.0F, .moment = 0.0F, .confident = 0U, .fit = picture_fit_stretched};
    return stage.picture(imaging_path_blur_plan, imaging_path_blur_work{.blur = blur, .motion = turns, .frame = framed(reads)}, imaging_blur_role_picture, supplied);
}

auto cut_normal_variance(double softness) -> double {
    constexpr int steps = 4096;
    const auto integral = [&](auto term) {
        return std::ranges::fold_left(std::views::indices(steps), 0.0, [&](double sum, int step) {
            const double place = (step + 0.5) / steps;
            return sum + term(place) * std::exp(-0.5 * place * place / (softness * softness));
        });
    };
    return integral([](double place) static { return place * place; }) / integral([](double) static { return 1.0; });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [REACH]

TEST_CASE("A blur spreads a point by its reach along and across its axis, whole and in place, by the deviation its softness states", "[gpu][blur]") {
    constexpr std::uint32_t side = 256;
    const auto [radius, angle, softness] = GENERATE(
        table<packed_float2, float, float>({{{28.0F, 16.0F}, 0.5F, gaussian_softness}, {{3.0F, 60.0F}, 1.0F, gaussian_softness}, {{50.0F, 0.0F}, 1.0F, flat_softness}, {{0.0F, 30.0F}, 0.4F, 1.0F}}));
    CAPTURE(radius.x, radius.y, angle, softness);
    const double variance = cut_normal_variance(double{softness});
    CHECK_THAT(double{imaging_blur_deviation(softness)}, WithinRel(std::sqrt(variance), 1e-4));
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto spread = Light_moments::of(blurred(stage, even(radius, angle, imaging_blur_edge_transparent, softness), {{imaging_blur_role_scene, point_at(stage, 131U, 128U)}}), side);
        const double along = variance * double{radius.x} * double{radius.x};
        const double across = variance * double{radius.y} * double{radius.y};
        const double cosine = std::cos(double{angle});
        const double sine = std::sin(double{angle});
        constexpr double interpolated = 0.7;
        CHECK_THAT(spread.light, WithinAbs(1.0, 0.01));
        CHECK_THAT(spread.across, WithinAbs(131.0, 0.1));
        CHECK_THAT(spread.down, WithinAbs(128.0, 0.1));
        CHECK_THAT(spread.wide, WithinRel(along * cosine * cosine + across * sine * sine, 0.04) || WithinAbs(along * cosine * cosine + across * sine * sine, interpolated));
        CHECK_THAT(spread.high, WithinRel(along * sine * sine + across * cosine * cosine, 0.04) || WithinAbs(along * sine * sine + across * cosine * cosine, interpolated));
        CHECK_THAT(spread.lean, WithinAbs((along - across) * cosine * sine, 0.04 * std::max(along, across)));
    }
}

TEST_CASE("A bright line blurs by the share of each place, from sharp at none to the full reach at 1 and above", "[gpu][blur]") {
    constexpr std::uint32_t side = 256;
    constexpr double light = 50.0;
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto share = [](std::uint32_t x) static { return x / 200.0; };
        const auto found = blurred(stage,
            even({100.0F, 100.0F}, 0.0F, imaging_blur_edge_clamp),
            {{imaging_blur_role_scene, stage.plane([](std::uint32_t, std::uint32_t y) static { return white(y == 128U || y == 129U ? light : 0.0); })},
                {imaging_blur_role_share, stage.plane([&](std::uint32_t x, std::uint32_t) { return white(share(x)); })}});
        CHECK_THAT(double{found[128U * side][0]}, WithinRel(light, 1e-5));
        CHECK_THAT(double{found[127U * side][0]}, WithinAbs(0.0, 1e-6));
        const double whole = 100.0 * std::sqrt(cut_normal_variance(double{gaussian_softness}));
        std::ranges::for_each(std::views::indices(side) | std::views::drop(12U), [&](std::uint32_t x) {
            const double width = whole * std::min(share(x), 1.0) * std::numbers::sqrt2;
            const auto expected = [&](double y) { return 0.5 * light * (std::erf((130.0 - y) / width) - std::erf((128.0 - y) / width)); };
            std::ranges::for_each(std::array{129U, 134U, 149U}, [&](std::uint32_t y) {
                CAPTURE(x, y);
                CHECK_THAT(double{found[y * side + x][0]}, WithinAbs(expected(y + 0.5), 0.02 * expected(129.0)));
            });
        });
    }
}

TEST_CASE("A wide disc gives one point an even face and nothing past its rim", "[gpu][blur]") {
    constexpr std::uint32_t side = 256;
    constexpr double radius = 60.0;
    const bool shared = GENERATE(false, true);
    CAPTURE(shared);
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto disc = even({static_cast<float>(radius), static_cast<float>(radius)}, 0.0F, imaging_blur_edge_transparent, flat_softness);
        const auto point = point_at(stage, 131U, 128U);
        const auto everywhere = stage.plane([](std::uint32_t, std::uint32_t) static { return white(1.0); });
        const auto found = shared ? blurred(stage, disc, {{imaging_blur_role_scene, point}, {imaging_blur_role_share, everywhere}}) : blurred(stage, disc, {{imaging_blur_role_scene, point}});
        CHECK_THAT(Light_moments::of(found, side).light, WithinAbs(1.0, 0.01));
        std::ranges::for_each(std::views::indices(side * side), [&](std::uint32_t at) {
            CAPTURE(at % side, at / side);
            const double distance = std::hypot(at % side - 131.0, at / side - 128.0) / radius;
            const double share = double{found[at][0]} * std::numbers::pi * radius * radius;
            CHECK((distance > 0.7 || std::abs(share - 1.0) < 0.05));
            CHECK((distance < 1.3 || share < 0.01));
        });
    }
}

// --- [EDGES]

TEST_CASE("An even height keeps its level up to the border and within a layer, and fades where nothing lies beyond", "[gpu][blur]") {
    constexpr std::uint32_t side = 128;
    constexpr std::uint32_t margin = 28;
    const auto [edge, radius, softness, border] = GENERATE(table<imaging_blur_edge, packed_float2, float, double>(
        {{imaging_blur_edge_clamp, {20.0F, 20.0F}, gaussian_softness, 1.0},
            {imaging_blur_edge_normalize, {20.0F, 0.0F}, gaussian_softness, 1.0},
            {imaging_blur_edge_normalize, {40.0F, 40.0F}, flat_softness, 1.0},
            {imaging_blur_edge_layer, {20.0F, 20.0F}, gaussian_softness, 1.0},
            {imaging_blur_edge_layer, {40.0F, 40.0F}, flat_softness, 1.0},
            {imaging_blur_edge_transparent, {20.0F, 20.0F}, gaussian_softness, 0.5}}));
    CAPTURE(edge, radius.x, radius.y, softness);
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto shown = [edge](std::uint32_t x, std::uint32_t) {
            const float coverage = edge != imaging_blur_edge_layer || x < 48U ? 1.0F : x < 80U ? 0.5F : 0.0F;
            const float meters = 1250.3F * coverage;
            return std::array{meters, meters, meters, coverage};
        };
        const auto found = blurred(stage, even(radius, 0.0F, edge, softness), {{imaging_blur_role_scene, stage.plane(shown)}});
        CHECK_THAT(double{found[side / 2U * side][3]}, WithinAbs(border, 0.06));
        const auto held = [border](std::uint32_t at) {
            const auto [x, y] = std::array{at % side, at / side};
            return border == 1.0 || std::min(std::min(x, y), side - 1U - std::max(x, y)) >= margin;
        };
        std::ranges::for_each(std::views::indices(side * side) | std::views::filter(held), [&](std::uint32_t at) {
            CAPTURE(at % side, at / side);
            CHECK_THAT(found[at], Catch::Matchers::RangeEquals(shown(at % side, at / side), test::Tolerance{.absolute = 1e-6, .relative = 5e-5}));
        });
    }
}

TEST_CASE("A tile stays a tile: shifting it around its seam shifts its blur and nothing else", "[gpu][blur]") {
    constexpr std::uint32_t side = 64;
    const auto [narrow, softness] = GENERATE(table<float, float>({{24.0F, gaussian_softness}, {40.0F, flat_softness}}));
    CAPTURE(narrow, softness);
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto tile = [](std::uint32_t x, std::uint32_t y) static { return white(static_cast<double>((x * 37U + y * 53U + x * y) % 101U) / 101.0 + (x < 8U ? 3.0 : 0.0)); };
        const auto blur = even({40.0F, narrow}, 0.4F, imaging_blur_edge_periodic, softness);
        const auto still = blurred(stage, blur, {{imaging_blur_role_scene, stage.plane(tile)}});
        const auto shifted = blurred(stage, blur, {{imaging_blur_role_scene, stage.plane([&](std::uint32_t x, std::uint32_t y) { return tile((x + 24U) % side, (y + 40U) % side); })}});
        std::ranges::for_each(std::views::indices(side * side), [&](std::uint32_t at) {
            CAPTURE(at % side, at / side);
            CHECK_THAT(double{shifted[at][0]}, WithinAbs(double{still[(at / side + 40U) % side * side + (at % side + 24U) % side][0]}, 2e-3));
        });
    }
}

// --- [WEIGHTS]

TEST_CASE("Steadiness weighs each light by one over itself and 1, so a hot pixel leaves its neighbors dark", "[gpu][blur]") {
    constexpr std::uint32_t side = 32;
    constexpr double hot = 10'000.0;
    constexpr double rest = 3.0;
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto scene = stage.plane([](std::uint32_t x, std::uint32_t y) static { return white(x == 16U && y == 16U ? hot : rest); });
        const auto beside = [&](float steadiness) {
            auto blur = even({6.0F, 6.0F}, 0.0F, imaging_blur_edge_clamp);
            blur.steadiness = steadiness;
            return double{blurred(stage, blur, {{imaging_blur_role_scene, scene}})[16U * side + 17U][0]};
        };
        const double share = (beside(0.0F) - rest) / (hot - rest);
        const double lamp = share / (1.0 + hot);
        const double others = (1.0 - share) / (1.0 + rest);
        CHECK(share > 0.01);
        CHECK_THAT(beside(1.0F), WithinRel((lamp * hot + others * rest) / (lamp + others), 1e-3));
    }
}

TEST_CASE("A picture that draws the opening gives each point its shape the right way round", "[gpu][blur]") {
    constexpr std::uint32_t side = 128;
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto scene = stage.plane([](std::uint32_t x, std::uint32_t y) static { return white(x >= 62U && x < 67U && y >= 62U && y < 67U ? 1.0 : 0.0); });
        const auto corner = stage.plane({.width = 32U, .height = 32U}, [](std::uint32_t x, std::uint32_t y) static { return std::array{0.0F, 0.0F, 0.0F, x < 16U && y >= 16U ? 1.0F : 0.0F}; });
        auto blur = even({24.0F, 24.0F}, 0.0F, imaging_blur_edge_transparent);
        blur.opening = imaging_blur_opening_picture;
        const auto found = Light_moments::of(blurred(stage, blur, {{imaging_blur_role_scene, scene}, {imaging_blur_role_opening, corner}}), side);
        CHECK_THAT(found.across, WithinAbs(64.0 - 12.0, 0.5));
        CHECK_THAT(found.down, WithinAbs(64.0 + 12.0, 0.5));
        CHECK_THAT(found.wide, WithinRel(24.0 * 24.0 / 12.0 + 2.0, 0.15));
    }
}

// --- [PATHS]

TEST_CASE("A line one pixel wide leaves an even trail behind it, at any length and any number of reads", "[gpu][blur]") {
    constexpr std::uint32_t width = 512;
    const auto [length, reads] = GENERATE(table<double, std::uint32_t>({{30.0, 256U}, {300.0, 64U}, {300.0, 12U}}));
    CAPTURE(length, reads);
    @autoreleasepool {
        const Operation_stage stage{width, 4U};
        const auto line = stage.plane([](std::uint32_t x, std::uint32_t) static { return white(x == 400U ? 1.0 : 0.0); });
        const auto found = smeared(stage, trailing({static_cast<float>(0.5 * length), 0.0F}), reads, {{imaging_blur_role_scene, line}});
        const auto trail = Light_moments::of(std::span{found}.first(width), width);
        CHECK_THAT(trail.light, WithinAbs(1.0, 0.01));
        CHECK_THAT(trail.across, WithinAbs(400.0 - 0.5 * length, 0.5));
        const double soft = std::ceil(length / 10.0);
        std::ranges::for_each(std::views::indices(width), [&](std::uint32_t x) {
            CAPTURE(x);
            const bool between = x > 400.0 - length + soft && x < 400.0 - soft;
            CHECK((!between || std::abs(double{found[x][0]} * length - 1.0) < 0.01));
            CHECK((x < 401.0 + soft || found[x][0] < 1e-6F));
        });
    }
}

TEST_CASE("Light follows a turning picture of motion around its circle", "[gpu][blur]") {
    constexpr std::uint32_t side = 256;
    constexpr double turn = 2.4;
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto scene = stage.plane([](std::uint32_t x, std::uint32_t y) static { return white((x == 207U || x == 208U) && (y == 127U || y == 128U) ? 0.25 : 0.0); });
        const auto motion = stage.plane([](std::uint32_t x, std::uint32_t y) static { return std::array{static_cast<float>(turn * (127.5 - y)), static_cast<float>(turn * (x - 127.5)), 0.0F, 0.0F}; });
        auto blur = trailing({0.0F, 0.0F});
        blur.shutter.seconds = 1.0F;
        const auto found = smeared(stage, blur, 64U, {{imaging_blur_role_scene, scene}, {imaging_blur_role_motion, motion}});
        const auto mean = [&](auto term) {
            const auto [sum, light] = std::ranges::fold_left(std::views::indices(side * side), std::array{0.0, 0.0}, [&](const std::array<double, 2>& held, std::uint32_t at) {
                const double share{found[at][0]};
                return std::array{held[0] + share * term(at % side - 127.5, at / side - 127.5), held[1] + share};
            });
            return sum / light;
        };
        CHECK_THAT(mean([](double x, double y) static { return std::abs(std::hypot(x, y) - 80.0); }), WithinAbs(0.0, 1.0));
        CHECK_THAT(mean([](double x, double y) static { return std::atan2(y, x); }), WithinAbs(-0.5 * turn, 0.02));
    }
}

TEST_CASE("Light parts along the path from one end of the spectrum to the other and adds up to white", "[gpu][blur]") {
    constexpr std::uint32_t width = 512;
    @autoreleasepool {
        const Operation_stage stage{width, 4U};
        const auto line = stage.plane([](std::uint32_t x, std::uint32_t) static {
            const float light = x == 256U ? 1.0F : 0.0F;
            return std::array{light, light, light, 1.0F};
        });
        auto blur = trailing({150.0F, 0.0F});
        blur.shutter.phase = 0.0F;
        blur.dispersion = 1.0F;
        const auto found = smeared(stage, blur, 32U, {{imaging_blur_role_scene, line}});
        const auto lane = [&](std::size_t channel) {
            const auto alone = found | std::views::take(width) | std::views::transform([channel](const auto& texel) { return std::array{texel[channel], 0.0F, 0.0F, 0.0F}; });
            return Light_moments::of(alone | std::ranges::to<std::vector>(), width);
        };
        const std::array lanes{lane(0U), lane(1U), lane(2U)};
        std::ranges::for_each(lanes, [](const Light_moments& held) static { CHECK_THAT(held.light, WithinAbs(1.0, 0.05)); });
        CHECK(std::abs(lanes[0].across - lanes[2].across) > 60.0);
        CHECK((lanes[1].across - lanes[0].across) * (lanes[1].across - lanes[2].across) < 0.0);
    }
}

}
