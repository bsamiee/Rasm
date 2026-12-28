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
#include <string_view>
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
    return {.radius = radius, .angle = angle, .opening = imaging_blur_opening_even, .softness = softness, .pupil = {}, .highlights = 0.0F, .steadiness = 0.0F, .edge = edge};
}

auto trailing(packed_float2 travel) -> imaging_path_blur {
    return {
        .travel = travel,
        .center = {0.5F, 0.5F},
        .zoom = 0.0F,
        .spin = 0.0F,
        .order = 1.0F,
        .roundness = 1.0F,
        .shutter = {.seconds = 0.0F, .opening = 0.0F, .closing = 0.0F, .phase = -0.5F, .readout = {0.0F, 0.0F}},
        .reach = std::numeric_limits<float>::infinity(),
        .softness = flat_softness,
        .dispersion = 0.0F,
        .steadiness = 0.0F,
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

auto blurred(const Operation_stage& stage, const imaging_blur& blur, id<MTLTexture> scene, id<MTLTexture> share = nil) -> std::vector<std::array<float, 4>> {
    const imaging_blur_work work{.blur = blur, .frame = framed()};
    return share == nil ? stage.picture(imaging_blur_plan, work, imaging_blur_role_picture, {{.role = imaging_blur_role_scene, .object = scene}})
                        : stage.picture(imaging_blur_plan, work, imaging_blur_role_picture, {{.role = imaging_blur_role_scene, .object = scene}, {.role = imaging_blur_role_share, .object = share}});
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

TEST_CASE("A blur spreads a point by its reach along and across its axis, whole and in place", "[gpu][blur]") {
    constexpr std::uint32_t side = 256;
    const auto [wide, narrow, angle] =
        GENERATE(table<float, float, float>({{24.0F, 24.0F, 0.0F}, {28.0F, 16.0F, 0.5F}, {60.0F, 3.0F, std::numbers::pi_v<float> / 6.0F}, {50.0F, 0.0F, 1.0F}, {0.0F, 30.0F, 0.0F}}));
    CAPTURE(wide, narrow, angle);
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto spread = Light_moments::of(blurred(stage, even({wide, narrow}, angle, imaging_blur_edge_transparent), point_at(stage, 131U, 128U)), side);
        const double variance = cut_normal_variance(double{gaussian_softness});
        const double along = variance * wide * wide;
        const double across = variance * narrow * narrow;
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

TEST_CASE("A bright line blurs by the share of each place, with no step from sharp to the full reach", "[gpu][blur]") {
    constexpr std::uint32_t side = 256;
    constexpr double reach = 100.0;
    constexpr double light = 50.0;
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto line = stage.plane([](std::uint32_t, std::uint32_t y) static { return white(y == 128U || y == 129U ? light : 0.0); });
        const auto shares = stage.plane([](std::uint32_t x, std::uint32_t) static { return white(x / 255.0); });
        const auto found = blurred(stage, even({static_cast<float>(reach), static_cast<float>(reach)}, 0.0F, imaging_blur_edge_clamp), line, shares);
        CHECK_THAT(double{found[128U * side][0]}, WithinRel(light, 1e-5));
        CHECK_THAT(found[127U * side][0], WithinAbs(0.0F, 1e-6F));
        const double whole = reach * std::sqrt(cut_normal_variance(double{gaussian_softness}));
        std::ranges::for_each(std::views::indices(side) | std::views::drop(12U), [&](std::uint32_t x) {
            const double deviation = whole * x / 255.0;
            const auto expected = [&](double y) { return 0.5 * light * (std::erf((130.0 - y) / (deviation * std::numbers::sqrt2)) - std::erf((128.0 - y) / (deviation * std::numbers::sqrt2))); };
            std::ranges::for_each(std::array{129U, 134U, 149U}, [&](std::uint32_t y) {
                CAPTURE(x, y);
                CHECK_THAT(double{found[y * side + x][0]}, WithinAbs(expected(y + 0.5), 0.02 * expected(129.0)));
            });
        });
    }
}

TEST_CASE("A picture that is its own share blurs its lights by the whole reach and leaves its dark as it was", "[gpu][blur]") {
    constexpr std::uint32_t side = 128;
    const auto narrow = GENERATE(16.0F, 28.0F);
    CAPTURE(narrow);
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto lit = [](std::uint32_t x, std::uint32_t y) static { return x >= 60U && x < 66U && y >= 60U && y < 66U; };
        const auto scene = stage.plane([&](std::uint32_t x, std::uint32_t y) { return white(lit(x, y) ? 50.0 : 0.0); });
        const auto blur = even({28.0F, narrow}, 0.5F, imaging_blur_edge_clamp);
        const auto found = blurred(stage, blur, scene, scene);
        const auto whole = blurred(stage, blur, scene);
        std::ranges::for_each(std::views::indices(side * side), [&](std::uint32_t at) {
            CAPTURE(at % side, at / side);
            CHECK_THAT(found[at][0], WithinAbs(lit(at % side, at / side) ? whole[at][0] : 0.0F, 1e-3F));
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
        const auto found = blurred(stage,
            even({static_cast<float>(radius), static_cast<float>(radius)}, 0.0F, imaging_blur_edge_transparent, flat_softness),
            point_at(stage, 131U, 128U),
            shared ? stage.plane([](std::uint32_t, std::uint32_t) static { return white(1.0); }) : nil);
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

TEST_CASE("A layer keeps its coverage, and its color neither darkens nor grows at its edge", "[gpu][blur]") {
    constexpr std::uint32_t side = 128;
    const auto [radius, softness] = GENERATE(table<packed_float2, float>({{{20.0F, 20.0F}, gaussian_softness}, {{20.0F, 0.0F}, gaussian_softness}, {{40.0F, 40.0F}, flat_softness}}));
    CAPTURE(radius.x, radius.y, softness);
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto layer = [](std::uint32_t x, std::uint32_t) static { return white(x < 48U ? 1.0 : x < 80U ? 0.5 : 0.0); };
        const auto found = blurred(stage, even(radius, 0.0F, imaging_blur_edge_layer, softness), stage.plane(layer));
        std::ranges::for_each(std::views::indices(side * side), [&](std::uint32_t at) {
            CAPTURE(at % side, at / side);
            CHECK_THAT(found[at], Catch::Matchers::RangeEquals(layer(at % side, at / side), test::Tolerance{.absolute = 1e-3}));
        });
    }
}

TEST_CASE("White stays white to its border where the edge is held or left out, and fades where nothing lies beyond", "[gpu][blur]") {
    constexpr std::uint32_t side = 64;
    const auto [radius, softness] = GENERATE(table<packed_float2, float>({{{16.0F, 0.0F}, gaussian_softness}, {{16.0F, 16.0F}, gaussian_softness}, {{16.0F, 16.0F}, flat_softness}}));
    CAPTURE(radius.x, radius.y, softness);
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto scene = stage.plane([](std::uint32_t, std::uint32_t) static { return white(1.0); });
        const auto lanes = [&](imaging_blur_edge edge) { return blurred(stage, even(radius, 0.0F, edge, softness), scene) | std::views::elements<0> | std::ranges::to<std::vector>(); };
        const std::vector<float> kept(std::size_t{side} * side, 1.0F);
        CHECK_THAT(lanes(imaging_blur_edge_clamp), Catch::Matchers::RangeEquals(kept, test::Tolerance{.absolute = 1e-3}));
        CHECK_THAT(lanes(imaging_blur_edge_normalize), Catch::Matchers::RangeEquals(kept, test::Tolerance{.absolute = 1e-3}));
        const auto faded = lanes(imaging_blur_edge_transparent);
        CHECK_THAT(faded[(side / 2U) * side], WithinAbs(0.5F, 0.06F));
        CHECK_THAT(faded[(side / 2U) * side + side / 2U], WithinAbs(1.0F, 1e-3F));
    }
}

TEST_CASE("A tile stays a tile: shifting it around its seam shifts its blur and nothing else", "[gpu][blur]") {
    constexpr std::uint32_t side = 64;
    const auto [narrow, softness] = GENERATE(table<float, float>({{0.0F, gaussian_softness}, {24.0F, gaussian_softness}, {40.0F, gaussian_softness}, {40.0F, flat_softness}}));
    CAPTURE(narrow, softness);
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto tile = [](std::uint32_t x, std::uint32_t y) static { return white(static_cast<double>((x * 37U + y * 53U + x * y) % 101U) / 101.0 + (x < 8U ? 3.0 : 0.0)); };
        const auto blur = even({40.0F, narrow}, 0.4F, imaging_blur_edge_periodic, softness);
        const auto still = blurred(stage, blur, stage.plane(tile));
        const auto shifted = blurred(stage, blur, stage.plane([&](std::uint32_t x, std::uint32_t y) { return tile((x + 24U) % side, (y + 40U) % side); }));
        std::ranges::for_each(std::views::indices(side * side), [&](std::uint32_t at) {
            CAPTURE(at % side, at / side);
            CHECK_THAT(shifted[at][0], WithinAbs(still[(at / side + 40U) % side * side + (at % side + 24U) % side][0], 2e-3F));
        });
    }
}

// --- [RANGE]

TEST_CASE("A slope of heights keeps its millimeters under a blur", "[gpu][blur]") {
    constexpr std::uint32_t side = 128;
    const auto radius = GENERATE(packed_float2{12.0F, 12.0F}, packed_float2{30.0F, 0.0F});
    CAPTURE(radius.x, radius.y);
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto height = [](std::uint32_t x) static { return 1250.0 + 0.01 * x; };
        const auto found = blurred(stage, even(radius, 0.0F, imaging_blur_edge_clamp), stage.plane([&](std::uint32_t x, std::uint32_t) { return white(height(x)); }));
        std::ranges::for_each(std::views::indices(side) | std::views::drop(40U) | std::views::take(side - 80U), [&](std::uint32_t x) {
            CAPTURE(x);
            CHECK_THAT(double{found[(side / 2U) * side + x][0]}, WithinAbs(height(x), 2e-3));
        });
    }
}

TEST_CASE("Steadiness keeps one hot pixel from lighting its neighbors and leaves an even picture as it was", "[gpu][blur]") {
    constexpr std::uint32_t side = 32;
    const auto across = GENERATE(0.0F, 6.0F);
    CAPTURE(across);
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto beside = [&](double hot, float steadiness) {
            auto blur = even({6.0F, across}, 0.0F, imaging_blur_edge_clamp);
            blur.steadiness = steadiness;
            const auto scene = stage.plane([=](std::uint32_t x, std::uint32_t y) { return white(x == 16U && y == 16U ? hot : 3.0); });
            return blurred(stage, blur, scene)[16U * side + 17U][0];
        };
        CHECK_THAT(beside(3.0, 1.0F), WithinRel(3.0F, 1e-3F));
        CHECK(beside(10'000.0, 1.0F) < 6.0F);
        CHECK(beside(10'000.0, 0.0F) > 100.0F);
    }
}

// --- [OPENINGS]

TEST_CASE("A picture that draws the opening gives each point its shape the right way round", "[gpu][blur]") {
    constexpr std::uint32_t side = 128;
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto scene = stage.plane([](std::uint32_t x, std::uint32_t y) static { return white(x >= 62U && x < 67U && y >= 62U && y < 67U ? 1.0 : 0.0); });
        const auto corner = stage.plane({.width = 32U, .height = 32U}, [](std::uint32_t x, std::uint32_t y) static { return std::array{0.0F, 0.0F, 0.0F, x < 16U && y >= 16U ? 1.0F : 0.0F}; });
        auto blur = even({24.0F, 24.0F}, 0.0F, imaging_blur_edge_transparent);
        blur.opening = imaging_blur_opening_picture;
        const auto found = Light_moments::of(stage.picture(imaging_blur_plan,
                                                 imaging_blur_work{.blur = blur, .frame = framed()},
                                                 imaging_blur_role_picture,
                                                 {{.role = imaging_blur_role_scene, .object = scene}, {.role = imaging_blur_role_opening, .object = corner}}),
            side);
        CHECK_THAT(found.across, WithinAbs(64.0 - 12.0, 0.5));
        CHECK_THAT(found.down, WithinAbs(64.0 + 12.0, 0.5));
        CHECK_THAT(found.wide, WithinRel(24.0 * 24.0 / 12.0 + 2.0, 0.15));
    }
}

// --- [PATHS]

TEST_CASE("A line one pixel wide leaves an even trail behind it, at any length and any number of reads", "[gpu][blur]") {
    constexpr std::uint32_t width = 512;
    constexpr std::uint32_t height = 4;
    const auto length = GENERATE(30.0, 300.0);
    const auto reads = GENERATE(12U, 64U, 256U);
    CAPTURE(length, reads);
    @autoreleasepool {
        const Operation_stage stage{width, height};
        const auto line = stage.plane([](std::uint32_t x, std::uint32_t) static { return white(x == 400U ? 1.0 : 0.0); });
        const auto found = smeared(stage, trailing({static_cast<float>(0.5 * length), 0.0F}), reads, {{.role = imaging_blur_role_scene, .object = line}});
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
    const auto reads = GENERATE(64U, 256U);
    CAPTURE(reads);
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto scene = stage.plane([](std::uint32_t x, std::uint32_t y) static { return white((x == 207U || x == 208U) && (y == 127U || y == 128U) ? 0.25 : 0.0); });
        const auto motion = stage.plane([](std::uint32_t x, std::uint32_t y) static { return std::array{static_cast<float>(turn * (127.5 - y)), static_cast<float>(turn * (x - 127.5)), 0.0F, 0.0F}; });
        auto blur = trailing({0.0F, 0.0F});
        blur.shutter.seconds = 1.0F;
        const auto found = smeared(stage, blur, reads, {{.role = imaging_blur_role_scene, .object = scene}, {.role = imaging_blur_role_motion, .object = motion}});
        const auto mean = [&](auto term) {
            const auto weighed = [&](auto held) {
                return std::ranges::fold_left(
                    std::views::indices(side * side), 0.0, [&](double sum, std::uint32_t at) { return sum + double{found[at][0]} * held(at % side - 127.5, at / side - 127.5); });
            };
            return weighed(term) / weighed([](double, double) static { return 1.0; });
        };
        CHECK_THAT(mean([](double x, double y) static { return std::hypot(x, y); }), WithinAbs(80.0, 0.5));
        CHECK_THAT(mean([](double x, double y) static { return std::abs(std::hypot(x, y) - 80.0); }), WithinAbs(0.0, 1.0));
        CHECK_THAT(mean([](double x, double y) static { return std::atan2(y, x); }), WithinAbs(-0.5 * turn, 0.02));
    }
}

TEST_CASE("Light parts along the path from one end of the spectrum to the other and adds up to white", "[gpu][blur]") {
    constexpr std::uint32_t width = 512;
    constexpr std::uint32_t height = 4;
    const auto reads = GENERATE(32U, 256U);
    CAPTURE(reads);
    @autoreleasepool {
        const Operation_stage stage{width, height};
        const auto line = stage.plane([](std::uint32_t x, std::uint32_t) static { return x == 256U ? std::array{1.0F, 1.0F, 1.0F, 1.0F} : std::array{0.0F, 0.0F, 0.0F, 1.0F}; });
        auto blur = trailing({150.0F, 0.0F});
        blur.shutter.phase = 0.0F;
        blur.dispersion = 1.0F;
        const auto found = smeared(stage, blur, reads, {{.role = imaging_blur_role_scene, .object = line}});
        const auto lane = [&](std::size_t channel, auto place) {
            return std::ranges::fold_left(std::views::indices(width), 0.0, [&](double sum, std::uint32_t x) { return sum + double{found[x][channel]} * place(static_cast<double>(x)); });
        };
        const auto light = [&](std::size_t channel) { return lane(channel, [](double) static { return 1.0; }); };
        const auto middle = [&](std::size_t channel) { return lane(channel, [](double x) static { return x; }) / light(channel); };
        std::ranges::for_each(std::views::indices(3UZ), [&](std::size_t channel) {
            CAPTURE(channel);
            CHECK_THAT(light(channel), WithinAbs(1.0, 0.05));
        });
        CHECK(std::abs(middle(0U) - middle(2U)) > 60.0);
        CHECK((middle(1U) - middle(0U)) * (middle(1U) - middle(2U)) < 0.0);
    }
}

// --- [PLANS]

TEST_CASE("A softness gives the deviation of its falloff cut at the reach", "[blur]") {
    const auto softness = GENERATE(0.2F, gaussian_softness, 1.0F, flat_softness);
    CAPTURE(softness);
    CHECK_THAT(double{imaging_blur_deviation(softness)}, WithinRel(std::sqrt(cut_normal_variance(double{softness})), 1e-4));
}

TEST_CASE("A blur that no pass can carry is refused by the name of its control", "[blur]") {
    const auto [softness, pixel, control] = GENERATE(
        table<float, float, std::string_view>({{0.0F, 1.0F, "blur.softness"}, {gaussian_softness, 0.0F, "frame.pixel"}, {gaussian_softness, std::numeric_limits<float>::quiet_NaN(), "frame.pixel"}}));
    auto frame = framed();
    frame.pixel = pixel;
    const imaging_blur_work work{.blur = even({8.0F, 8.0F}, 0.0F, imaging_blur_edge_clamp, softness), .frame = frame};
    const scheduling_request request{.width = 64U, .height = 64U, .held = 1ULL << imaging_blur_role_scene};
    scheduling_refusal refusal{};
    CHECK(imaging_blur_plan(&work, &request, nullptr, 0U, &refusal) == 0U);
    REQUIRE(refusal.control != nullptr);
    CHECK(std::string_view{refusal.control} == control);
}

}
