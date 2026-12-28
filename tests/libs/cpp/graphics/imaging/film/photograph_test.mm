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
#include <utility>
#include <vector>

#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/film/burn.h"
#include "graphics/imaging/film/damage.h"
#include "graphics/imaging/film/frame.h"
#include "graphics/imaging/film/photograph.h"
#include "graphics/imaging/film/presets.h"
}

namespace imaging {

namespace {

using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

auto slide_on(const Film_gauge& gauge) -> Film_photograph {
    Film_photograph photograph{
        .process = {.camera = film_stage_metered, .print = film_stage_metered, .printing = film_printing_timed, .projection = film_projection_xenon, .working = rec709_gamut}, .gauge = gauge
    };
    photograph.process.camera.stock = film_stock_ektachrome_100d;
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
        auto photograph = slide_on(film_gauge_super16);
        photograph.width = across;
        photograph.height = 1080U;
        photograph.camera.grain = {1.0F, 1.0F, 1.0F};
        Film_gate gate{.opening = 2.0F};
        photograph.showing.gate = &gate;
        const auto still = stage.picture(imaging_film_plan, photograph, film_role_projected, {{.role = film_role_scene, .object = scene}});
        const auto half_pixel = 0.5F * photograph.gauge.picture.x / static_cast<float>(across);
        gate.shift = {half_pixel, half_pixel};
        const auto moved = stage.picture(imaging_film_plan, photograph, film_role_projected, {{.role = film_role_scene, .object = scene}});
        stage.run(imaging_film_plan, photograph, {.role = film_role_negative, .object = negative}, {{.role = film_role_scene, .object = scene}});
        const auto held = stage.picture(imaging_film_plan, photograph, film_role_projected, {{.role = film_role_negative, .object = negative}});
        CHECK(deviation(still) > 0.01);
        CHECK_THAT(deviation(moved), Catch::Matchers::WithinRel(deviation(still), 0.05));
        CHECK(std::ranges::all_of(std::views::zip(moved, held), [](const auto& pair) static { return std::abs(std::get<0>(pair)[1] - std::get<1>(pair)[1]) < 2e-3F; }));
    }
}

TEST_CASE("A scratch runs on over the line between two frames of a strip that slipped", "[gpu][film]") {
    @autoreleasepool {
        constexpr std::size_t width = 64U;
        constexpr std::size_t line = 24U * width;
        const Operation_stage stage{width, 48U};
        const Film_marks scratch{.shape = film_mark_code_stroke, .span = {.first = -2, .count = 10U}, .width = 1000.0F, .depth = 1.0e+4F};
        const Film_damage damage{.marking = {.amount = 1.0F}};
        const Film_gate gate{.opening = 2.0F, .slip = {.frame = 0, .distance = 0.5F}};
        auto photograph = slide_on({.picture = {6400.0F, 4800.0F}, .pitch = 6400.0F, .travel = 0.0F, .rate = 24.0F});
        photograph.camera.damage = &damage;
        photograph.camera.wear = {.marks = &scratch, .mark_count = 1U};
        photograph.showing.gate = &gate;
        const auto seen = stage.picture(imaging_film_plan, photograph, film_role_projected, {{.role = film_role_scene, .object = gray(stage)}});
        CHECK(seen[line + 32U][1] > 0.5F);
        CHECK(seen[line + 8U][1] < 0.03F);
        CHECK(seen[8U][1] > 2.0F * seen[line + 8U][1]);
    }
}

TEST_CASE("A window of a burnt strip shows the part of the whole frame it covers, from the heat of the whole", "[gpu][film]") {
    @autoreleasepool {
        constexpr std::uint32_t left = 32U;
        constexpr std::uint32_t top = 22U;
        const Operation_stage whole{128U, 88U};
        const Operation_stage window{64U, 44U};
        const auto dyes = [](const Operation_stage& stage, std::uint32_t across, std::uint32_t down) {
            return stage.plane([=](std::uint32_t x, std::uint32_t y) {
                const float density = (x + across) / 16U % 2U == (y + down) / 16U % 2U ? 2.5F : 0.4F;
                return std::array{density, density, density, 0.0F};
            });
        };
        const imaging_film_stop stop{};
        auto photograph = slide_on(film_gauge_super8);
        photograph.seconds = 20.0;
        photograph.stop = &stop;
        photograph.burn = &imaging_film_burn_stuck_frame;
        photograph.width = whole.size.width;
        photograph.height = whole.size.height;
        const auto light = whole.plane(whole.size);
        const auto heat = whole.plane({.width = imaging_film_burn_cells, .height = imaging_film_burn_planes * imaging_film_burn_cells});
        whole.run(imaging_film_plan,
            photograph,
            std::array{test::metal::Supplied{.role = film_role_transmitted, .object = light}, test::metal::Supplied{.role = film_role_heat, .object = heat}},
            std::array{test::metal::Supplied{.role = film_role_negative, .object = dyes(whole, 0U, 0U)}});
        std::vector<std::array<float, 4>> frame(std::size_t{whole.size.width} * whole.size.height);
        [light getBytes:frame.data() bytesPerRow:whole.size.width * sizeof(frame.front()) fromRegion:MTLRegionMake2D(0U, 0U, whole.size.width, whole.size.height) mipmapLevel:0U];
        photograph.origin = {left, top};
        const auto part = window.picture(
            imaging_film_plan, photograph, film_role_transmitted, {{.role = film_role_negative, .object = dyes(window, left, top)}, {.role = film_role_heat, .object = heat}});
        const auto covered = std::views::indices(48UZ * 28UZ) | std::views::transform([&](std::size_t at) {
            const auto x = 8U + at % 48U;
            const auto y = 8U + at / 48U;
            return std::pair{part[y * window.size.width + x], frame[(y + top) * whole.size.width + x + left]};
        });
        CHECK(std::ranges::any_of(covered, [](const auto& pair) static { return pair.first[3] < 0.5F; }));
        CHECK(std::ranges::all_of(covered, [](const auto& pair) static { return std::abs(pair.first[1] - pair.second[1]) < 1e-2F && std::abs(pair.first[3] - pair.second[3]) < 1e-2F; }));
    }
}

}
