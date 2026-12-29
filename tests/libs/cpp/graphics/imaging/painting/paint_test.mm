#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <limits>
#include <numbers>

#include "graphics/imaging/painting/paint.h"
#include "graphics/shading/surfaces/substances.h"
#include "metal/operation.hxx"

namespace imaging {

constexpr float forever = std::numeric_limits<float>::infinity();

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Paint loses its water by the clock and none of its pigment, lying level or running down the sheet", "[gpu][painting]") {
    const auto [seconds, tilt, depth] = GENERATE(table<float, float, double>({{150.0F, 0.0F, 75.0e-6}, {forever, 0.0F, 10.0e-6}, {forever, 0.3F, 10.0e-6}}));
    const auto kind = GENERATE(imaging_paint_step_kind_wash, imaging_paint_step_kind_brush);
    CAPTURE(seconds, tilt, kind);
    constexpr std::uint32_t side = 256U;
    constexpr double sheet = 0.05;
    constexpr double radius = 0.0175;
    const imaging_paint_medium medium{
        .palette = {.pigments = {{.body = shading_pigment_ultramarine, .share = 0.45F, .grain = 4.0F, .density = 2350.0F, .staining = 0.15F}}, .count = 1U, .binder = 1.4F, .roughness = 0.9F},
        .water = {.viscosity = 1.0e-3F, .drying = 600.0F, .spreading = 1.0e-3F, .straying = 0.5F, .tilt = tilt}
    };
    const imaging_paint_step step{
        .kind = kind,
        .drawing = 1U,
        .seconds = seconds,
        .wash = {.mix = {1.0F}, .strength = 1.0F, .water = 1.0e-4F},
        .brush = {.mix = {1.0F}, .width = 0.01F, .film = 1.0e-4F, .pigment = 0.045F, .spending = 100.0F, .bristle = 1.0e-3F, .carrying = 0.01F, .length = 4.0F}
    };
    const imaging_paint_work work{
        .sheet = {.color = {.x = 0.9F, .y = 0.9F, .z = 0.85F}, .pixel = static_cast<float>(sheet / side), .sizing = 1.0F}, .media = &medium, .medium_count = 1U, .steps = &step, .step_count = 1U
    };
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        const auto covered = [](std::uint32_t x, std::uint32_t y) static {
            const auto away = [](std::uint32_t at) static { return ((at + 0.5) / side - 0.5) * sheet; };
            return std::hypot(away(x), away(y)) < radius;
        };
        const auto deposit = stage.plane([&](std::uint32_t x, std::uint32_t y) { return covered(x, y) ? std::array{4.5F, 100.0F, 1.0F, 1.0F} : std::array<float, 4>{}; });
        const auto contact = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{0.02F, 0.0F, 1.0F, 0.0F}; });
        const auto surface = stage.picture(
            imaging_paint_plan, work, imaging_paint_role_surface, {{.role = imaging_paint_role_drawings, .object = deposit}, {.role = imaging_paint_role_drawings + 1U, .object = contact}});
        const auto held = std::ranges::fold_left(surface, 0.0, [](double sum, const auto& texel) static { return sum + double{texel[0]}; }) * (sheet * sheet / (side * side));
        CHECK_THAT(held / (std::numbers::pi * radius * radius), Catch::Matchers::WithinRel(depth, 0.03));
    }
}

}
