#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <numbers>
#include <ranges>
#include <vector>

#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include "graphics/imaging/relief/erosion.h"
#include "graphics/imaging/relief/heights.h"
#include "metal/bindings.hxx"
#include "metal/compute.hxx"
#include "metal/image.hxx"
#include "metal/operation.hxx"

namespace imaging {

namespace {

using test::metal::Operation_stage;
using test::metal::Supplied;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto side = 32U;
constexpr float fine = 0x1p-7F;
constexpr double wave = 2.0 * std::numbers::pi / side;

constexpr imaging_relief_erosion wall_storm{
    .storm = {.rain = 0.01F, .film = 0.05F, .storms = 8.0F},
    .ground = {.travel = 0.25F, .gathering = 1.0F, .soaking = 6.0F, .drying = 0.001F, .repose = 1.4F, .strength = 3.0F, .beating = 0.01F, .capacity = 0.02F, .abrasion = 10.0F, .settling = 40.0F}
};

constexpr imaging_relief_erosion striking_rain{
    .storm = {.rain = 0.01F, .storms = 2.0F}, .ground = {.travel = 1.0F, .shedding = 1.0e6F, .repose = 1.0e6F, .strength = 1.0e6F, .selectivity = 4.5F, .beating = 0.014F}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto average(const auto& values) -> double {
    return std::ranges::fold_left(values, 0.0, [](double sum, auto value) static { return sum + double{value}; }) / static_cast<double>(std::ranges::size(values));
}

auto domain_of(float texel, shading_texture_wrap wrap = shading_texture_wrap_periodic) -> imaging_relief_domain { return {.texel_size = {texel, texel}, .across = wrap, .down = wrap}; }

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto rolling = [](std::uint32_t x, std::uint32_t y) static { return 0.004 * (std::sin(wave * (x + 2U * y)) + 0.5 * std::cos(wave * (3U * x))); };
constexpr auto flat = [](std::uint32_t, std::uint32_t) static { return 0.0; };

auto lane(const Operation_stage& stage, auto value) -> id<MTLTexture> {
    return stage.plane([&](std::uint32_t x, std::uint32_t y) { return std::array{static_cast<float>(value(x, y)), 0.0F, 0.0F, 0.0F}; });
}

auto levels(const Operation_stage& stage, const imaging_relief_domain& domain, auto height) -> id<MTLTexture> {
    const auto made = stage.target(MTLPixelFormatR32Float, true);
    stage.run(imaging_relief_plan, imaging_relief{.domain = domain}, {.role = imaging_relief_role_levels, .object = made}, {{.role = imaging_relief_role_heights, .object = lane(stage, height)}});
    return made;
}

auto worn(const Operation_stage& stage, const imaging_erosion& asked, auto height, std::vector<Supplied> given = {}) -> std::vector<std::array<float, 4>> {
    given.push_back({.role = imaging_erosion_role_levels, .object = levels(stage, asked.domain, height)});
    return stage.picture(imaging_erosion_plan, asked, imaging_erosion_role_ground, given);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [LEVELS]

TEST_CASE("Rates act by the meter, so still water dries and clears alike at every texel size", "[gpu][relief]") {
    const int steps = GENERATE(4, 16, 64);
    CAPTURE(steps);
    constexpr float reach = 2.0F;
    constexpr double load = 0.25;
    with_image(side, side, [&](const Image& image) {
        const auto settings = image.uniform(
            imaging_relief_erosion{.storm = {.film = 1.0F, .storms = 1.0F}, .ground = {.travel = reach, .soaking = 0.5F, .strength = 1.0e6F, .capacity = 4.0F, .abrasion = 10.0F, .settling = 1.0F}});
        const auto domain = image.uniform(domain_of(reach / static_cast<float>(steps)));
        const auto dose = image.uniform(std::array{1.0F, 1.0F, 0.0F, 0.0F});
        const auto shares = image.solid({}, side, side);
        const auto arrivals = image.solid({0.0F, 0.0F, std::numeric_limits<float>::infinity(), 0.0F}, side, side);
        const auto standing = image.solid({0.0F, 0.0F, 1.0F, 1.0F}, side, side);
        const auto stepped = [&](const std::vector<std::array<float, 4>>& before, int) {
            return image.pass("imaging_erosion_step",
                {nil, nil, nil, nil, image.plane(before, side), nil, nil, standing, shares, arrivals, nil, shares, nil, nil, nil},
                {settings, domain, dose},
                {},
                {},
                {{.index = imaging_erosion_constant_crossings, .value = false},
                    {.index = imaging_erosion_constant_arrivals, .value = false},
                    {.index = imaging_erosion_constant_ending, .value = false}});
        };
        const std::vector still(std::size_t{side} * side, std::array{1.0F, 0.0F, 1.0F, static_cast<float>(load)});
        image.each_pixel(std::ranges::fold_left(std::views::indices(steps), still, stepped), [&](std::size_t x, std::size_t y, const auto& state) {
            CAPTURE(x, y);
            CHECK_THAT(double{state[0]}, Catch::Matchers::WithinAbs(1.0, 1e-5));
            CHECK_THAT(double{state[1]}, Catch::Matchers::WithinAbs(load * -std::expm1(-double{reach}), 1e-5));
            CHECK_THAT(double{state[2]}, Catch::Matchers::WithinAbs(std::exp(-0.5 * double{reach}), 1e-5));
            CHECK_THAT(double{state[3]}, Catch::Matchers::WithinAbs(load * std::exp(-double{reach}), 1e-5));
        });
    });
}

TEST_CASE("Coarse erosion refines onto finer relief, keeping its detail and every bit of matter", "[gpu][relief]") {
    constexpr auto half = side / 2U;
    const auto detail = [](std::uint32_t x, std::uint32_t y) static { return static_cast<float>((x * 7U + y * 5U) % 11U) / 8.0F; };
    const auto mean_of = [&](std::uint32_t x, std::uint32_t y) {
        return (detail(2U * x, 2U * y) + detail(2U * x + 1U, 2U * y) + detail(2U * x, 2U * y + 1U) + detail(2U * x + 1U, 2U * y + 1U)) / 4.0F;
    };
    const auto change = [](std::uint32_t x, std::uint32_t y) static { return static_cast<float>((x * 3U + y) % 5U) / 16.0F; };
    with_image(side, side, [&](const Image& image) {
        test::metal::with_stage(side, side, [&](const Operation_stage& stage) {
            const auto domain = domain_of(1.0F);
            const auto coarse = stage.plane({.width = half, .height = half}, [&](std::uint32_t x, std::uint32_t y) { return std::array{mean_of(x, y) - change(x, y), change(x, y), 0.25F, 0.0F}; });
            const auto refined = image.pass(test::metal::Dispatch{
                .entry = "imaging_erosion_begin",
                .buffers = {{.index = 0, .buffer = image.uniform(imaging_relief_erosion{})}, {.index = 1, .buffer = image.uniform(domain)}},
                .textures =
                    {{.index = 3, .texture = nil},
                        {.index = 4, .texture = nil},
                        {.index = 5, .texture = coarse},
                        {.index = 6, .texture = nil},
                        {.index = 7, .texture = nil},
                        {.index = 8, .texture = nil},
                        {.index = 9, .texture = nil},
                        {.index = 10, .texture = levels(stage, domain, detail)},
                        {.index = 21, .texture = nil}},
                .constants = {{.index = imaging_erosion_constant_crossings, .value = false}}
            });
            image.each_pixel(refined, [&](std::size_t x, std::size_t y, const auto& state) {
                CAPTURE(x, y);
                CHECK(std::abs(state[0] + state[1] - detail(static_cast<std::uint32_t>(x), static_cast<std::uint32_t>(y))) < 1e-6F);
                CHECK(std::abs(state[2] - 0.25F) < 1e-6F);
            });
            const auto moved = average(std::views::indices(half * half) | std::views::transform([&](std::uint32_t at) { return change(at % half, at / half); }));
            CHECK_THAT(average(refined | std::views::elements<1>), Catch::Matchers::WithinRel(moved, 1e-5));
        });
    });
}

// --- [WATER]

TEST_CASE("All that a storm takes from the bed ends as loose matter, whatever the water still carries when it stops", "[gpu][relief]") {
    const auto [wrap, narrowing, gathering, film] = GENERATE(table<shading_texture_wrap, float, float, float>(
        {{shading_texture_wrap_periodic, 1.0F, 0.0F, 0.01F},
            {shading_texture_wrap_periodic, 0.5F, 4.0F, 1.0F},
            {shading_texture_wrap_clamp, 1.0F, 4.0F, 0.01F},
            {shading_texture_wrap_clamp, 0.5F, 0.0F, 1.0F}}));
    imaging_erosion asked{.domain = {.texel_size = {fine, fine * narrowing}, .across = wrap, .down = wrap}, .process = wall_storm};
    asked.process.ground.gathering = gathering;
    asked.process.storm.film = film;
    const auto states = test::metal::with_stage(side, side, [&](const Operation_stage& stage) { return worn(stage, asked, rolling); });
    const auto lost = average(std::views::indices(side * side) | std::views::transform([&](std::uint32_t at) { return rolling(at % side, at / side) - double{states[at][0]}; }));
    CAPTURE(static_cast<int>(wrap), narrowing, gathering, film, lost);
    CHECK(lost > 1e-6);
    CHECK_THAT(average(states | std::views::elements<1>), Catch::Matchers::WithinRel(lost, 1e-2));
    CHECK(std::ranges::all_of(states, [](const auto& state) static { return std::isfinite(state[0]) && state[1] >= 0.0F && state[2] >= 0.0F; }));
}

// --- [RAIN]

TEST_CASE("Coverage washes once over an exposure while a soluble layer supplies depth per storm", "[gpu][relief]") {
    const float storms = GENERATE(1.0F, 10.0F, 100.0F);
    constexpr float reach = 0.125F;
    constexpr float depth = 0.001F;
    imaging_erosion asked{.domain = domain_of(fine), .process = wall_storm, .reach = {reach, 0.0F}};
    asked.process.storm.storms = storms;
    asked.process.ground.dissolving = {0.0F, depth};
    asked.process.ground.fixing = {0.0F, 1.0F / reach};
    asked.process.ground.redissolving = {0.5F, 0.5F};
    const auto crust = test::metal::with_stage(side, side, [&](const Operation_stage& stage) {
        return stage.picture<std::array<float, 2>>(imaging_erosion_plan,
            asked,
            imaging_erosion_role_crust,
            {{.role = imaging_erosion_role_levels, .object = levels(stage, asked.domain, rolling)}, {.role = imaging_erosion_role_sources, .object = stage.solid({1.0F, 1.0F, 0.0F, 0.0F})}});
    });
    const auto coverage = average(crust | std::views::elements<0>);
    CHECK(coverage > 0.0);
    CHECK_THAT(average(crust | std::views::elements<1>), Catch::Matchers::WithinRel(coverage * double{storms} * double{depth}, 1e-5));
}

TEST_CASE("One storm takes from rammed earth and from limestone what each loses outdoors", "[gpu][relief]") {
    constexpr double rain_a_year = 0.25;
    const imaging_erosion asked{.domain = domain_of(fine), .process = striking_rain};
    const auto states = test::metal::with_stage(side, side, [&](const Operation_stage& stage) {
        const auto hardness = lane(stage, [](std::uint32_t, std::uint32_t y) static { return y < side / 2U ? 0.15 : 0.3; });
        return worn(stage, asked, flat, {{.role = imaging_erosion_role_hardness, .object = hardness}});
    });
    const auto a_year = [&](std::uint32_t row) { return -double{states[std::size_t{row} * side][0]} * rain_a_year / double{asked.process.storm.rain * asked.process.storm.storms}; };
    CAPTURE(a_year(8U), a_year(24U));
    CHECK((a_year(8U) > 0.1e-3 && a_year(8U) < 3.5e-3));
    CHECK((a_year(24U) > 7e-6 && a_year(24U) < 45e-6));
}

TEST_CASE("Slanted rain wears the face turned to it, and a ledge keeps it off what lies behind", "[gpu][relief]") {
    const double slant = GENERATE(-0.5, 0.5);
    constexpr double texel = 0.5;
    constexpr double swell = 0.25;
    test::metal::with_stage(side, side, [&](const Operation_stage& stage) {
        imaging_erosion asked{.domain = domain_of(float{texel}), .process = striking_rain};
        const auto arrived = [&](auto height) {
            const auto states = worn(stage, asked, height);
            const auto& [storm, bed] = asked.process;
            return std::views::indices(side)
                   | std::views::transform([&](std::uint32_t x) { return (height(x, 0U) - double{states[x][0]}) / double{storm.storms * storm.rain * bed.beating}; })
                   | std::ranges::to<std::vector>();
        };
        asked.process.storm.slant = {static_cast<float>(slant), 0.0F};
        const auto wet = arrived([](std::uint32_t x, std::uint32_t) static { return swell * std::sin(wave * x); });
        CAPTURE(slant, wet);
        CHECK(std::ranges::all_of(std::views::indices(side), [&](std::uint32_t x) { return std::abs(wet[x] - 1.0 - slant * swell * std::cos(wave * x) * std::sin(wave) / texel) < 2e-3; }));
        asked.process.storm.slant = {static_cast<float>(4.0 * slant), 0.0F};
        asked.process.storm.scatter = 0.2F;
        const auto ledge = arrived([](std::uint32_t x, std::uint32_t) static { return x == 15U || x == 16U ? 4.0 : 0.0; });
        CAPTURE(ledge);
        CHECK(std::abs(ledge[slant > 0.0 ? 20U : 11U]) < 0.01);
        CHECK(ledge[slant > 0.0 ? 8U : 23U] > 0.9);
    });
}

// --- [LOOSE_MATTER]

TEST_CASE("Wind clears open ground past the still air behind a ridge, lays there what it carried, and keeps all of it", "[gpu][relief]") {
    const auto blowing = GENERATE(-0.04F, 0.04F);
    const auto wake = GENERATE(0.0F, 0.2F);
    constexpr double depth = 0.25;
    constexpr double height = 1.0;
    const auto ridge = [](std::uint32_t at) static { return at == 4U || at == 5U ? height : 0.0; };
    const imaging_erosion asked{
        .domain = domain_of(1.0F),
        .process = {
            .storm = {.up = {.x = 0.0F, .y = 0.0F, .z = 1.0F}, .push = {blowing, 0.0F}, .wake = wake, .storms = 31.0F},
            .ground = {.travel = 31.0F, .repose = 0.5F, .strength = 1.0e6F, .settling = 3.0F}
        }
    };
    const auto states = test::metal::with_stage(side, side, [&](const Operation_stage& stage) {
        const auto blown = [&](auto lying) {
            return worn(stage, asked, [&](std::uint32_t x, std::uint32_t y) { return ridge(x) + lying(x, y); }, {{.role = imaging_erosion_role_loose, .object = lane(stage, lying)}});
        };
        const auto once = blown([](std::uint32_t, std::uint32_t) static { return depth; });
        return blown([&](std::uint32_t x, std::uint32_t y) { return double{once[y * side + x][1]}; });
    });
    const auto away = std::views::transform([&](std::uint32_t meters) { return double{states[blowing > 0.0F ? 5U + meters : (side + 4U - meters) % side][1]}; });
    const auto behind = average(std::views::iota(1U, 4U) | away);
    const auto barest = std::ranges::min(std::views::iota(5U, 11U) | away);
    CAPTURE(blowing, wake, behind, barest);
    CHECK(behind >= 0.99 * depth);
    CHECK((wake > 0.0F ? barest < 0.2 * depth : barest > 0.99 * depth));
    CHECK_THAT(average(states | std::views::elements<1>), Catch::Matchers::WithinRel(depth, 0.02));
}

TEST_CASE("Loose grains slide to their angle of repose and keep their volume", "[gpu][relief]") {
    const float repose = GENERATE(0.4F, 0.8F);
    const imaging_erosion asked{
        .domain = domain_of(1.0F, shading_texture_wrap_clamp),
        .process = {.storm = {.up = {.x = 0.0F, .y = 0.0F, .z = 1.0F}, .storms = 1.0F}, .ground = {.travel = 31.0F, .repose = repose, .strength = 1.0e6F}}
    };
    const auto pile = [](std::uint32_t x, std::uint32_t y) static { return std::max(0.0, 8.0 - 2.0 * std::hypot(x - 15.5, y - 15.5)); };
    const auto settled = test::metal::with_stage(side, side, [&](const Operation_stage& stage) {
        const auto slid = [&](auto lying) { return worn(stage, asked, lying, {{.role = imaging_erosion_role_loose, .object = lane(stage, lying)}}); };
        return std::ranges::fold_left(
            std::views::indices(30), slid(pile), [&](const auto& held, int) { return slid([&](std::uint32_t x, std::uint32_t y) { return double{held[y * side + x][1]}; }); });
    });
    const auto height = [&](std::uint32_t x, std::uint32_t y) { return settled[y * side + x][1]; };
    const auto steepest = std::ranges::max(std::views::indices(side * (side - 1U)) | std::views::transform([&](std::uint32_t at) {
        const auto [near, along] = std::array{at / side, at % side};
        return std::max(std::abs(height(near + 1U, along) - height(near, along)), std::abs(height(along, near + 1U) - height(along, near)));
    }));
    CAPTURE(repose, steepest);
    CHECK((steepest > 0.95F * repose && steepest < 1.01F * repose));
    const auto expected = average(std::views::indices(side * side) | std::views::transform([&](std::uint32_t at) { return pile(at % side, at / side); }));
    CHECK_THAT(average(settled | std::views::elements<1>), Catch::Matchers::WithinRel(expected, 1e-4));
}

}
