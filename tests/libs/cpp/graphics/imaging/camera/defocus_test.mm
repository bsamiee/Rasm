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
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/shading/fields/lowering.h"
#include "metal/chains.hpp"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/camera/defocus.h"
}

namespace imaging {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;
using test::metal::Operation_stage;

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Spot {
    double light;
    double radius;
};

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr std::uint32_t frame = 256U;
constexpr std::uint32_t middle = frame / 2U;
constexpr Lens_focus portrait{.focal_length = 0.085F, .f_number = 1.4F, .sensor_height = 0.024F, .distance = 2.0F, .tilt = {}, .curvature = 0.0F};

auto round_lens() -> imaging_defocus {
    return {
        .lens = {.focus = portrait, .pupil = {.iris = {.blades = 6, .roundness = 1.0F, .squeeze = 1.0F}}},
        .strength = {1.0F, 1.0F},
        .channel_scale = {1.0F, 1.0F, 1.0F, 1.0F},
        .limit = 0.15F,
        .detail = 16.0F,
        .border = metal_wrap_mode_code_clamp
    };
}

auto thin_lens_radius(double distance) -> double {
    const double focal = portrait.focal_length;
    const double sharp = portrait.distance;
    const auto across = focal * focal / (double{portrait.f_number} * (sharp - focal)) * std::abs(distance - sharp) / distance;
    return 0.5 * across / double{portrait.sensor_height} * double{frame};
}

auto spot(std::span<const std::array<float, 4>> pixels, std::uint32_t column, std::size_t lane) -> Spot {
    constexpr auto reach = frame / 4.0;
    const auto total = [&](auto term) {
        return std::ranges::fold_left(std::views::indices(pixels.size()), 0.0, [&](double sum, std::size_t at) {
            const auto across = static_cast<double>(at % frame) - column;
            const auto down = static_cast<double>(at / frame) - middle;
            return across >= -reach && across < reach ? sum + double{pixels[at][lane]} * term(across * across + down * down) : sum;
        });
    };
    const auto light = total([](double) static { return 1.0; });
    return {.light = light, .radius = std::sqrt(2.0 * total([](double squared) static { return squared; }) / light)};
}

auto lamps(const Operation_stage& stage, std::initializer_list<std::uint32_t> places, float light) -> id<MTLTexture> {
    return stage.plane([places, light](std::uint32_t x, std::uint32_t y) {
        const auto lit = y == middle && std::ranges::contains(places, x) ? light : 0.0F;
        return std::array{lit, lit, lit, 1.0F};
    });
}

auto drawn(const Operation_stage& stage, const imaging_defocus& defocus, std::initializer_list<test::metal::Supplied> supplied) -> std::vector<std::array<float, 4>> {
    return stage.picture(imaging_defocus_plan, imaging_defocus_shot{.defocus = defocus}, imaging_defocus_role_picture, supplied);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A point widens evenly to a disk of its radius in each color as the focus is pulled, and loses no light", "[gpu][optics]") {
    const auto side = GENERATE(-1.0F, 1.0F);
    CAPTURE(side);
    @autoreleasepool {
        constexpr std::array scales{1.0F, 0.5F, 0.0F};
        const Operation_stage stage{frame, frame};
        auto defocus = round_lens();
        defocus.channel_scale = {scales[0], scales[1], scales[2], 1.0F};
        std::ranges::for_each(std::views::iota(10U, 39U) | std::views::stride(2), [&](std::uint32_t radius) {
            const auto column = 100U + radius;
            defocus.radius = side * static_cast<float>(radius) / float{frame};
            const auto actual = drawn(stage, defocus, {{.role = imaging_defocus_role_scene, .object = lamps(stage, {column}, 64.0F)}});
            std::ranges::for_each(std::views::enumerate(scales), [&](const auto& row) {
                const auto& [lane, scale] = row;
                CAPTURE(radius, lane);
                const auto found = spot(actual, column, static_cast<std::size_t>(lane));
                CHECK_THAT(found.light, WithinRel(64.0, 0.01));
                CHECK_THAT(found.radius, WithinRel(double{scale} * radius, 0.04) || WithinAbs(0.0, 0.1));
            });
        });
    }
}

TEST_CASE("A dark wall hides the bright one behind it by the share of the opening it fills, in focus as before it", "[gpu][optics]") {
    const auto [nearer, farther, allowed] = GENERATE(table<float, float, test::Tolerance>({{1.0F, portrait.distance, {.absolute = 0.5}}, {portrait.distance, 100.0F, {.relative = 0.01}}}));
    CAPTURE(nearer, farther);
    @autoreleasepool {
        const Operation_stage stage{frame, frame};
        const auto walls = [&](float left, float right) { return stage.plane([=](std::uint32_t x, std::uint32_t) { return std::array{x < middle ? left : right, 0.0F, 0.0F, 1.0F}; }); };
        const auto actual = drawn(stage, round_lens(), {{.role = imaging_defocus_role_scene, .object = walls(0.1F, 10.0F)}, {.role = imaging_defocus_role_depth, .object = walls(nearer, farther)}});
        std::ranges::for_each(std::views::indices(frame), [&](std::uint32_t x) {
            CAPTURE(x);
            const auto apart = std::clamp((x + 0.5 - middle) / thin_lens_radius(double{nearer}), -1.0, 1.0);
            const auto covered = 0.5 - (std::asin(apart) + apart * std::sqrt(1.0 - apart * apart)) / std::numbers::pi;
            const auto expected = std::lerp(10.0, 0.1, covered);
            CHECK_THAT(double{actual[std::size_t{middle} * frame + x][0]}, WithinAbs(expected, allowed.absolute) || WithinRel(expected, allowed.relative));
        });
    }
}

TEST_CASE("A share of the blur holds it back where the light leaves, whether a number, a radius, a depth or a field states it", "[gpu][optics]") {
    constexpr float share = 0.5F;
    constexpr float measured = 12.0F;
    const auto source = GENERATE(imaging_defocus_role_grain, imaging_defocus_role_radius, imaging_defocus_role_depth, imaging_defocus_role_followed);
    const auto side = GENERATE(-1.0F, 1.0F);
    CAPTURE(int(source), side);
    @autoreleasepool {
        const Operation_stage stage{frame, frame};
        const bool measures = source == imaging_defocus_role_radius;
        const bool follows = source == imaging_defocus_role_followed;
        const float distance = side < 0.0F ? 1.0F : 100.0F;
        const float radius = side * measured / float{frame};
        const float stated = source == imaging_defocus_role_depth ? distance : measures ? side * measured : follows ? radius : 0.0F;
        const auto even = stage.plane([stated](std::uint32_t, std::uint32_t) { return std::array{stated, 0.0F, 0.0F, 1.0F}; });
        const auto shares = stage.plane([](std::uint32_t x, std::uint32_t) static { return std::array{x < middle ? 0.0F : share, 0.0F, 0.0F, 1.0F}; });
        auto defocus = round_lens();
        defocus.radius = source == imaging_defocus_role_grain ? radius : 0.0F;
        defocus.strength = measures ? packed_float2{} : packed_float2{1.0F, 1.0F};
        const field_picture picture{
            .picture = {.texture = (__bridge void*)even, .content = field_picture_content_data},
            .sides = {metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp},
            .fit = picture_fit_stretched,
            .sampling = field_sampling_nearest
        };
        const field_node node{.type = field_kind_picture, .record = &picture};
        const field_control followed{.field = 1U, .lane = field_lane_x, .reach = field_reach_texel, .offset = offsetof(imaging_defocus, radius), .lanes = 1U, .scalar = parameter_scalar_float32};
        const field_graph graph{.fields = &node, .field_count = 1U, .controls = &followed, .control_count = 1U, .extent = {float{frame}, float{frame}}};
        const auto chain = test::metal::lowered(graph, &defocus);
        const auto actual = stage.picture(imaging_defocus_plan,
            imaging_defocus_shot{.fields = follows ? chain.data() : nullptr, .defocus = defocus},
            imaging_defocus_role_picture,
            {{.role = imaging_defocus_role_scene, .object = lamps(stage, {64U, 192U}, 64.0F)}, {.role = imaging_defocus_role_share, .object = shares}, {.role = source, .object = even}});
        const auto sharp = spot(actual, 64U, 0U);
        const auto blurred = spot(actual, 192U, 0U);
        CHECK_THAT(sharp.light, WithinRel(64.0, 0.01));
        CHECK_THAT(sharp.radius, WithinAbs(0.0, 0.1));
        CHECK_THAT(blurred.light, WithinRel(64.0, 0.01));
        CHECK_THAT(blurred.radius, WithinRel(double{share} * (source == imaging_defocus_role_depth ? thin_lens_radius(double{distance}) : double{measured}), 0.03));
    }
}

TEST_CASE("A lamp far over white shows the opening of its lens, turned by half a turn on the other side of the focus", "[gpu][optics]") {
    constexpr float lamp = 4096.0F;
    constexpr float radius = 0.15F;
    @autoreleasepool {
        const Operation_stage stage{frame, frame};
        const auto scene = lamps(stage, {middle}, lamp);
        const auto shown = [&](float blur) {
            auto defocus = round_lens();
            defocus.radius = blur;
            defocus.detail = 8.0F;
            defocus.highlight_detail = 64.0F;
            defocus.lens.pupil.iris = {.blades = 5, .squeeze = 1.0F};
            return drawn(stage, defocus, {{.role = imaging_defocus_role_scene, .object = scene}});
        };
        const auto before = shown(-radius);
        const auto behind = shown(radius);
        const auto around_lamp = std::views::drop(frame + 1U) | std::views::transform([](const std::array<float, 4>& texel) static { return texel[1]; });
        const test::Tolerance close{.absolute = 0.02 * double{lamp} / (std::numbers::pi * std::pow(double{radius} * frame, 2.0))};
        CHECK_THAT(spot(behind, middle, 1U).light, WithinRel(double{lamp}, 0.02));
        CHECK_THAT(before | around_lamp | std::views::reverse, Catch::Matchers::RangeEquals(behind | around_lamp, close));
        CHECK_FALSE(std::ranges::equal(before | around_lamp, behind | around_lamp, close));
    }
}

TEST_CASE("A solid thing out of focus before a dusty lens lets no lamp through", "[gpu][optics]") {
    constexpr float thing = 0.2F;
    @autoreleasepool {
        const Operation_stage stage{frame, frame};
        auto defocus = round_lens();
        defocus.detail = 8.0F;
        defocus.highlight_detail = 64.0F;
        defocus.lens.glass = {.dust = 0.1F, .speck = 0.1F};
        const auto lit = [](std::uint32_t x, std::uint32_t y) static {
            const auto light = x < middle ? thing : x == middle + 8U && y == middle ? 4096.0F : 0.0F;
            return std::array{light, light, light, 1.0F};
        };
        const auto radii = [](std::uint32_t x, std::uint32_t) static { return std::array{x < middle ? -12.0F : 36.0F, 0.0F, 0.0F, 1.0F}; };
        const auto actual = drawn(stage, defocus, {{.role = imaging_defocus_role_scene, .object = stage.plane(lit)}, {.role = imaging_defocus_role_radius, .object = stage.plane(radii)}});
        std::ranges::for_each(std::views::iota(104U, 114U), [&](std::uint32_t x) {
            CAPTURE(x);
            CHECK_THAT(double{actual[std::size_t{middle} * frame + x][1]}, WithinAbs(double{thing}, 0.01));
        });
    }
}

TEST_CASE("A hair that fills half a pixel lets the other half show what lies behind it", "[gpu][optics]") {
    @autoreleasepool {
        const Operation_stage stage{frame, frame};
        const auto hair = [](std::uint32_t x, std::uint32_t) static { return x == middle ? std::array{0.5F, 0.0F, 0.0F, 0.5F} : std::array<float, 4>{}; };
        const auto depths = [](std::uint32_t x, std::uint32_t) static { return std::array{x == middle ? portrait.distance : 100.0F, 0.0F, 0.0F, 1.0F}; };
        const auto actual = drawn(stage,
            round_lens(),
            {{.role = imaging_defocus_role_scene, .object = stage.plane(hair)},
                {.role = imaging_defocus_role_depth, .object = stage.plane(depths)},
                {.role = imaging_defocus_role_behind, .object = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{0.0F, 1.0F, 0.0F, 1.0F}; })}});
        std::ranges::for_each(std::views::iota(middle - 4U, middle + 5U), [&](std::uint32_t x) {
            CAPTURE(x);
            const auto expected = x == middle ? std::array{0.5F, 0.5F, 0.0F, 1.0F} : std::array{0.0F, 1.0F, 0.0F, 1.0F};
            CHECK_THAT(actual[std::size_t{middle} * frame + x], Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = 0.02}));
        });
    }
}

}
