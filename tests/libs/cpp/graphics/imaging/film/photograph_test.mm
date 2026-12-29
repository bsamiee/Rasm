#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <ranges>

#include "graphics/imaging/film/damage.h"
#include "graphics/imaging/film/frame.h"
#include "graphics/imaging/film/photograph.h"
#include "graphics/imaging/presets.h"
#include "metal/image.hxx"
#include "metal/operation.hxx"

namespace imaging {

namespace {

using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr std::array gray_card{0.18F, 0.18F, 0.18F, 1.0F};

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

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Grain is as strong wherever the gate holds the film, and a negative given back makes the picture it led to", "[gpu][film]") {
    test::metal::with_stage(256U, 256U, [](const Operation_stage& stage) static {
        constexpr std::uint32_t across = 1920U;
        const auto scene = stage.solid(gray_card);
        const auto negative = stage.target();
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
        const auto [light, grain] = moments(still | std::views::elements<1>);
        const auto [shifted_light, shifted_grain] = moments(moved | std::views::elements<1>);
        CHECK(grain / light > 0.01);
        CHECK_THAT(shifted_grain / shifted_light, Catch::Matchers::WithinRel(grain / light, 0.05));
        CHECK(std::ranges::equal(moved | std::views::elements<1>, held | std::views::elements<1>, [](float left, float right) static { return std::abs(left - right) < 2e-3F; }));
    });
}

TEST_CASE("A gate crops each axis about its own center and casts a wider shadow farther from the film", "[gpu][film]") {
    constexpr std::uint32_t side = 32U;
    test::metal::with_stage(side, side, [](const Operation_stage& stage) static {
        const auto scene = stage.solid(gray_card);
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
    });
}

TEST_CASE("A scratch runs on over the line between two frames of a strip that slipped", "[gpu][film]") {
    constexpr std::uint32_t width = 64U;
    test::metal::with_stage(width, 48U, [](const Operation_stage& stage) static {
        constexpr std::uint32_t line = 24U * width;
        const imaging_film_marks scratch{.shape = imaging_film_mark_stroke, .span = {.first = -2, .count = 10U}, .width = 1000.0F, .depth = 1.0e+4F};
        const imaging_film_damage damage{.marking = {.amount = 1.0F}};
        const imaging_film_gate gate{.opening = {2.0F, 2.0F}, .slip = {.frame = 0, .distance = 0.5F}};
        auto photograph = slide_on({.picture = {6400.0F, 4800.0F}, .pitch = 6400.0F, .travel = 0.0F, .rate = 24.0F});
        photograph.camera.damage = &damage;
        photograph.camera.wear = {.marks = &scratch, .mark_count = 1U};
        photograph.showing.gate = &gate;
        const auto seen = stage.picture(imaging_film_plan, photograph, imaging_film_role_projected, {{.role = imaging_film_role_scene, .object = stage.solid(gray_card)}});
        CHECK(seen[line + 32U][1] > 0.5F);
        CHECK(seen[line + 8U][1] < 0.03F);
        CHECK(seen[8U][1] > 2.0F * seen[line + 8U][1]);
    });
}

}
