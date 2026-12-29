#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <tuple>

#include "graphics/imaging/film/damage.h"
#include "graphics/imaging/film/frame.h"
#include "graphics/imaging/film/photograph.h"
#include "graphics/imaging/presets.h"
#include "metal/operation.hxx"

namespace imaging {

namespace {

using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

auto slide_on(const imaging_film_gauge& gauge) -> imaging_film_photograph {
    imaging_film_photograph photograph{
        .process =
            {.camera = imaging_film_stage_metered,
                .print = imaging_film_stage_metered,
                .printing = imaging_film_printing_timed,
                .projection = imaging_film_projection_xenon,
                .working = shading_color_gamut_rec709},
        .gauge = gauge
    };
    photograph.process.camera.stock = imaging_film_stock_ektachrome_100d;
    return photograph;
}

auto gray(const Operation_stage& stage) -> id<MTLTexture> {
    return stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{0.18F, 0.18F, 0.18F, 1.0F}; });
}

auto deviation(std::span<const std::array<float, 4>> pixels) -> double {
    const auto count = static_cast<double>(pixels.size());
    const auto mean = std::ranges::fold_left(pixels, 0.0, [](double sum, const auto& pixel) static { return sum + double{pixel[1]}; }) / count;
    return std::sqrt(std::ranges::fold_left(pixels, 0.0, [mean](double sum, const auto& pixel) { return sum + (double{pixel[1]} - mean) * (double{pixel[1]} - mean); }) / count) / mean;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Grain is as strong wherever the gate holds the film, and a negative given back makes the picture it led to", "[gpu][film]") {
    @autoreleasepool {
        constexpr std::uint32_t across = 1920U;
        const Operation_stage stage{256U, 256U};
        const auto scene = gray(stage);
        const auto negative = stage.plane(stage.size);
        auto photograph = slide_on(imaging_film_gauge_super16);
        photograph.whole = {.x = across, .y = 1080U};
        photograph.camera.grain = {.x = 1.0F, .y = 1.0F, .z = 1.0F};
        imaging_film_gate gate{.opening = {2.0F, 2.0F}};
        photograph.showing.gate = &gate;
        const auto still = stage.picture(imaging_film_plan, photograph, imaging_film_role_projected, {{.role = imaging_film_role_scene, .object = scene}});
        const auto half_pixel = 0.5F * photograph.gauge.picture.x / static_cast<float>(across);
        gate.shift = {half_pixel, half_pixel};
        const auto moved = stage.picture(imaging_film_plan, photograph, imaging_film_role_projected, {{.role = imaging_film_role_scene, .object = scene}});
        stage.run(imaging_film_plan, photograph, {.role = imaging_film_role_negative, .object = negative}, {{.role = imaging_film_role_scene, .object = scene}});
        const auto held = stage.picture(imaging_film_plan, photograph, imaging_film_role_projected, {{.role = imaging_film_role_negative, .object = negative}});
        CHECK(deviation(still) > 0.01);
        CHECK_THAT(deviation(moved), Catch::Matchers::WithinRel(deviation(still), 0.05));
        CHECK(std::ranges::all_of(std::views::zip(moved, held), [](const auto& pair) static { return std::abs(std::get<0>(pair)[1] - std::get<1>(pair)[1]) < 2e-3F; }));
    }
}

TEST_CASE("A gate crops each axis about its own center and casts a wider shadow farther from the film", "[gpu][film]") {
    @autoreleasepool {
        constexpr std::uint32_t side = 32U;
        const Operation_stage stage{side, side};
        const auto scene = gray(stage);
        auto photograph = slide_on({.picture = {3200.0F, 3200.0F}, .pitch = 4000.0F, .rate = 24.0F});
        imaging_film_gate gate{.marking = {.defocus = 0.5F}, .opening = {0.5F, 0.75F}, .center = {400.0F, 0.0F}};
        photograph.showing.gate = &gate;
        const auto shown = [&] { return stage.picture(imaging_film_plan, photograph, imaging_film_role_projected, {{.role = imaging_film_role_scene, .object = scene}}); };
        const auto sharp = shown();
        gate.clearance = 800.0F;
        const auto soft = shown();
        constexpr auto outside = side * (side / 2U) + 11U;
        CHECK(sharp[outside][1] < soft[outside][1]);
        CHECK(soft[outside + 1U][1] < sharp[outside + 1U][1]);
        CHECK(sharp[side * 5U + 16U][1] > sharp[side * 3U + 16U][1]);
    }
}

TEST_CASE("A scratch runs on over the line between two frames of a strip that slipped", "[gpu][film]") {
    @autoreleasepool {
        constexpr std::size_t width = 64U;
        constexpr std::size_t line = 24U * width;
        const Operation_stage stage{width, 48U};
        const imaging_film_marks scratch{.shape = imaging_film_mark_stroke, .span = {.first = -2, .count = 10U}, .width = 1000.0F, .depth = 1.0e+4F};
        const imaging_film_damage damage{.marking = {.amount = 1.0F}};
        const imaging_film_gate gate{.opening = {2.0F, 2.0F}, .slip = {.frame = 0, .distance = 0.5F}};
        auto photograph = slide_on({.picture = {6400.0F, 4800.0F}, .pitch = 6400.0F, .travel = 0.0F, .rate = 24.0F});
        photograph.camera.damage = &damage;
        photograph.camera.wear = {.marks = &scratch, .mark_count = 1U};
        photograph.showing.gate = &gate;
        const auto seen = stage.picture(imaging_film_plan, photograph, imaging_film_role_projected, {{.role = imaging_film_role_scene, .object = gray(stage)}});
        CHECK(seen[line + 32U][1] > 0.5F);
        CHECK(seen[line + 8U][1] < 0.03F);
        CHECK(seen[8U][1] > 2.0F * seen[line + 8U][1]);
    }
}

}
