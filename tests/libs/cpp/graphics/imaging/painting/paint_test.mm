#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cmath>
#include <cstdint>
#include <limits>
#include <numbers>
#include <string_view>

#include "metal/image.hpp"
#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/painting/paint.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/surfaces/substances.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr double sheet = 0.05;
constexpr double radius = 0.0175;
constexpr float forever = std::numeric_limits<float>::infinity();

auto ultramarine(float tilt) -> imaging_paint_medium {
    return {
        .palette = {.pigments = {{.body = pigment_ultramarine, .share = 0.45F, .grain = 4.0F, .density = 2350.0F, .staining = 0.15F}}, .count = 1U, .binder = 1.4F, .roughness = 0.9F},
        .water = {.viscosity = 1.0e-3F, .drying = 600.0F, .spreading = 1.0e-3F, .straying = 0.5F, .tilt = tilt}
    };
}

auto studio(std::uint32_t side, const imaging_paint_medium& medium, const imaging_paint_step& step) -> imaging_paint_work {
    return {.sheet = {.color = {.x = 0.9F, .y = 0.9F, .z = 0.85F}, .pixel = static_cast<float>(sheet / side), .sizing = 1.0F}, .media = &medium, .medium_count = 1U, .steps = &step, .step_count = 1U};
}

auto heights(std::uint32_t side, float tilt, imaging_paint_step_kind kind, float seconds) -> Light_moments {
    const imaging_paint_step step{
        .kind = kind,
        .drawing = 1U,
        .seconds = seconds,
        .wash = {.mix = {1.0F}, .strength = 1.0F, .water = 1.0e-4F},
        .brush = {.mix = {1.0F}, .width = 0.01F, .film = 1.0e-4F, .pigment = 0.045F, .spending = 100.0F, .bristle = 1.0e-3F, .carrying = 0.01F, .length = 4.0F}
    };
    const auto medium = ultramarine(tilt);
    const auto work = studio(side, medium, step);
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        const auto covered = [&](std::uint32_t x, std::uint32_t y) {
            const auto away = [&](std::uint32_t at) { return ((at + 0.5) / side - 0.5) * sheet; };
            return std::hypot(away(x), away(y)) < radius;
        };
        const auto deposit = stage.plane([&](std::uint32_t x, std::uint32_t y) { return covered(x, y) ? std::array{4.5F, 100.0F, 1.0F, 1.0F} : std::array<float, 4>{}; });
        const auto contact = stage.plane([&](std::uint32_t x, std::uint32_t y) { return std::array{0.02F, 0.0F, covered(x, y) ? 1.0F : 0.0F, 0.0F}; });
        return Light_moments::of(stage.picture(imaging_paint_plan, work, imaging_paint_role_surface, {{imaging_paint_role_drawings, deposit}, {imaging_paint_role_drawings + 1U, contact}}), side);
    }
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Paint loses its water by the clock and none of its pigment, lying level or running down the sheet", "[gpu][painting]") {
    constexpr std::uint32_t side = 256U;
    const auto [seconds, tilt, depth] = GENERATE(table<float, float, double>({{150.0F, 0.0F, 75.0e-6}, {forever, 0.0F, 10.0e-6}, {forever, 0.3F, 10.0e-6}}));
    const auto kind = GENERATE(imaging_paint_step_kind_wash, imaging_paint_step_kind_brush);
    CAPTURE(seconds, tilt, kind);
    const auto mean = heights(side, tilt, kind, seconds).light * (sheet * sheet / (side * side)) / (std::numbers::pi * radius * radius);
    CHECK_THAT(mean, Catch::Matchers::WithinRel(depth, 0.03));
}

TEST_CASE("A wash runs as far down a tilted sheet at twice the pixels", "[gpu][painting]") {
    const auto travel = [](std::uint32_t side) static { return ((heights(side, 0.3F, imaging_paint_step_kind_wash, forever).across + 0.5) / side - 0.5) * sheet; };
    const auto coarse = travel(128U);
    CHECK(coarse > 0.002);
    CHECK_THAT(travel(256U), Catch::Matchers::WithinRel(coarse, 0.15));
}

TEST_CASE("A brush without a drawing needs a picture to paint", "[painting]") {
    const imaging_paint_step step{.kind = imaging_paint_step_kind_brush, .brush = {.width = 0.01F, .length = 4.0F}};
    const auto medium = ultramarine(0.0F);
    const auto work = studio(64U, medium, step);
    const scheduling_request request{.width = 64U, .height = 64U};
    scheduling_refusal refusal{};
    CHECK(imaging_paint_plan(&work, &request, nullptr, 0U, &refusal) == 0U);
    CHECK(std::string_view{refusal.control} == "steps.drawing");
}

}
