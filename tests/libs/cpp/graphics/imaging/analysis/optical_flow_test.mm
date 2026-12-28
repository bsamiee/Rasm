#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <ranges>

#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/analysis/optical_flow.h"
#include "graphics/shading/motion.h"
}

namespace {

using Catch::Matchers::WithinAbs;
using test::metal::Operation_stage;
using test::metal::Picture_size;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr std::uint32_t side = 96U;
constexpr float interval = 1.0F / 24.0F;

auto wall(double x, double y, double light = 1.0) -> std::array<float, 4> {
    return {
        static_cast<float>(light * (0.5 + 0.3 * std::sin(0.45 * x + 0.2 * y))),
        static_cast<float>(light * (0.5 + 0.3 * std::sin(0.4 * y - 0.15 * x))),
        static_cast<float>(light * (0.5 + 0.2 * std::cos(0.3 * (x + y)))),
        1.0F
    };
}

auto shot(std::uint32_t x, std::uint32_t y, std::uint32_t scene) -> std::array<float, 4> {
    const auto light = static_cast<float>((((x / 3U) * 7919U + (y / 3U) * 104729U + scene * 1299709U) * 2654435761U) >> 8U & 255U) / 255.0F;
    return {light, light, light, 1.0F};
}

struct Source {
    motion_field field;
    std::array<float, 4> stored;
    bool leads_back;
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Flow finds a shift below a pixel, in changed light and at half the size as well, and trusts it where both directions agree", "[gpu][analysis]") {
    const auto [across, down, gain] = GENERATE(table<double, double, double>({{0.0, 0.0, 1.0}, {1.25, -0.75, 1.0}, {-0.5, 1.5, 1.0}, {0.5, -0.25, 1.3}}));
    const auto halvings = GENERATE(0U, 1U);
    CAPTURE(across, down, gain, halvings);
    @autoreleasepool {
        const Operation_stage stage{side, side};
        auto flow = imaging_flow_footage;
        flow.steps = 6U;
        flow.halvings = halvings;
        const Picture_size found{.width = side >> halvings, .height = side >> halvings};
        const auto vectors = stage.picture(imaging_flow_plan,
            flow,
            imaging_flow_role_forward,
            {{.role = imaging_flow_role_first, .object = stage.plane([](std::uint32_t x, std::uint32_t y) static { return wall(x, y); })},
                {.role = imaging_flow_role_second, .object = stage.plane([&](std::uint32_t x, std::uint32_t y) { return wall(x - across, y - down, gain); })}},
            found);
        const auto margin = 12U >> halvings;
        const auto inner = std::views::iota(margin, found.width - margin);
        std::ranges::for_each(std::views::cartesian_product(inner, inner), [&](const auto& place) {
            const auto [y, x] = place;
            const auto& vector = vectors[std::size_t{y} * found.width + x];
            CAPTURE(x, y, vector);
            CHECK_THAT(double{vector[0]}, WithinAbs(across / (1U << halvings), 0.1));
            CHECK_THAT(double{vector[1]}, WithinAbs(down / (1U << halvings), 0.1));
            CHECK(vector[2] == 1.0F);
        });
    }
}

TEST_CASE("A new shot leaves no confidence anywhere, and the same shot keeps it", "[gpu][analysis]") {
    const auto next = GENERATE(0U, 1U);
    CAPTURE(next);
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto vectors = stage.picture(imaging_flow_plan,
            imaging_flow_footage,
            imaging_flow_role_backward,
            {{.role = imaging_flow_role_first, .object = stage.plane([](std::uint32_t x, std::uint32_t y) static { return shot(x, y, 0U); })},
                {.role = imaging_flow_role_second, .object = stage.plane([&](std::uint32_t x, std::uint32_t y) { return shot(x, y, next); })}});
        CHECK(std::ranges::all_of(vectors, [next](const auto& vector) { return (vector[2] < 0.0F) == (next != 0U); }));
    }
}

TEST_CASE("A frame between two pictures stands where its things stand then, whichever way and unit their motion is held in", "[gpu][analysis]") {
    constexpr double across = 6.0;
    constexpr double down = -4.0;
    constexpr double moment = 0.4;
    constexpr double spacing = 0.1;
    constexpr double pixel = spacing / 2.0;
    const auto source = GENERATE(values<Source>(
        {{.field = motion_field_displacement(interval), .stored = {6.0F, -4.0F, 1.0F, 0.0F}, .leads_back = false},
            {.field = motion_field_displacement(-interval), .stored = {-6.0F, 4.0F, 1.0F, 0.0F}, .leads_back = true},
            {.field = motion_field_velocity(static_cast<float>(spacing)),
                .stored = {static_cast<float>(across * pixel * 24.0), static_cast<float>(-down * pixel * 24.0), 0.0F, 0.0F},
                .leads_back = false},
            {.field = motion_field_clip_space({side, side}, interval), .stored = {12.0F / side, 8.0F / side, 0.0F, 0.0F}, .leads_back = false}}));
    const auto held_size = source.field.span == 1.0F ? side / 2U : side;
    CAPTURE(source.stored, source.leads_back);
    @autoreleasepool {
        const Operation_stage stage{side, side};
        Imaging_frame_between between{.flow = imaging_flow_footage, .forward = {}, .backward = {}, .interval = interval, .moment = static_cast<float>(moment)};
        (source.leads_back ? between.backward : between.forward) = source.field;
        const auto actual = stage.picture(imaging_frame_between_plan,
            between,
            imaging_flow_role_picture,
            {{.role = imaging_flow_role_first, .object = stage.plane([](std::uint32_t x, std::uint32_t y) static { return wall(x, y); })},
                {.role = imaging_flow_role_second, .object = stage.plane([](std::uint32_t x, std::uint32_t y) static { return wall(x - across, y - down); })},
                {.role = static_cast<std::uint32_t>(source.leads_back ? imaging_flow_role_backward : imaging_flow_role_forward),
                    .object = stage.plane(Picture_size{.width = held_size, .height = held_size}, [&](std::uint32_t, std::uint32_t) { return source.stored; })}});
        const auto inner = std::views::iota(8U, side - 8U);
        std::ranges::for_each(std::views::cartesian_product(inner, inner), [&](const auto& place) {
            const auto [y, x] = place;
            CAPTURE(x, y);
            CHECK_THAT(double{actual[std::size_t{y} * side + x][0]}, WithinAbs(double{wall(x - moment * across, y - moment * down)[0]}, 0.02));
        });
    }
}

TEST_CASE("A frame between two shots shows the nearer one and mixes neither", "[gpu][analysis]") {
    const auto moment = GENERATE(0.4F, 0.6F);
    CAPTURE(moment);
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const Imaging_frame_between between{.flow = imaging_flow_footage, .forward = {}, .backward = {}, .interval = interval, .moment = moment};
        const auto actual = stage.picture(imaging_frame_between_plan,
            between,
            imaging_flow_role_picture,
            {{.role = imaging_flow_role_first, .object = stage.plane([](std::uint32_t x, std::uint32_t y) static { return shot(x, y, 0U); })},
                {.role = imaging_flow_role_second, .object = stage.plane([](std::uint32_t x, std::uint32_t y) static { return shot(x, y, 1U); })}});
        std::ranges::for_each(std::views::indices(side * side), [&](std::uint32_t at) {
            CAPTURE(at % side, at / side);
            CHECK(actual[at] == shot(at % side, at / side, moment < 0.5F ? 0U : 1U));
        });
    }
}
