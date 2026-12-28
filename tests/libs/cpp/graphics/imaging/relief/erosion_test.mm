#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <functional>
#include <initializer_list>
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include "metal/image.hpp"
#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/relief/erosion.h"
#include "graphics/imaging/relief/measurement.h"
}

namespace imaging {

using test::metal::Supplied;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr auto side = 32U;
constexpr float fine = 0x1p-7F;
constexpr double wave = 2.0 * std::numbers::pi / side;

struct Ground : test::metal::Operation_stage {
    explicit Ground(std::uint32_t across = side, std::uint32_t down = side)
        : test::metal::Operation_stage{across, down} {}

    auto lane(auto value) const -> id<MTLTexture> {
        return plane([&](std::uint32_t x, std::uint32_t y) { return std::array{static_cast<float>(value(x, y)), 0.0F, 0.0F, 0.0F}; });
    }

    auto worn(const imaging_erosion& asked, auto height, std::vector<Supplied> given = {}, imaging_erosion_role role = imaging_erosion_role_ground) const {
        const auto levels = target(MTLPixelFormatR32Float, true);
        run(imaging_relief_plan, imaging_relief{.domain = asked.domain}, {.role = imaging_relief_role_levels, .object = levels}, {{.role = imaging_relief_role_heights, .object = lane(height)}});
        given.push_back({.role = imaging_erosion_role_levels, .object = levels});
        const auto drawn = plane(size);
        run(imaging_erosion_plan, asked, std::array{Supplied{.role = role, .object = drawn}}, given);
        return texels<std::array<float, 4>>(drawn);
    }
};

auto mean(const auto& states, auto value) -> double {
    const auto count = static_cast<std::uint32_t>(states.size());
    return std::ranges::fold_left(std::views::indices(count) | std::views::transform(value), 0.0, std::plus{}) / count;
}

auto domain_of(float texel, metal_wrap_mode_code wrap = metal_wrap_mode_code_periodic) -> Relief_domain { return {.texel_size = {texel, texel}, .across = wrap, .down = wrap}; }

constexpr auto rolling = [](std::uint32_t x, std::uint32_t y) static { return 0.004 * (std::sin(wave * (x + 2U * y)) + 0.5 * std::cos(wave * (3U * x))); };
constexpr auto flat = [](std::uint32_t, std::uint32_t) static { return 0.0; };

constexpr Relief_erosion wall_storm{
    .storm = {.rain = 0.01F, .film = 0.05F, .storms = 8.0F},
    .ground = {.travel = 0.25F, .gathering = 1.0F, .soaking = 6.0F, .drying = 0.001F, .repose = 1.4F, .strength = 3.0F, .beating = 0.01F, .capacity = 0.02F, .abrasion = 10.0F, .settling = 40.0F}
};

constexpr Relief_erosion striking_rain{
    .storm = {.rain = 0.01F, .storms = 2.0F}, .ground = {.travel = 1.0F, .shedding = 1.0e6F, .repose = 1.0e6F, .strength = 1.0e6F, .selectivity = 4.5F, .beating = 0.014F}
};

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [WATER]

TEST_CASE("A storm wears a meter of wall alike in a picture of one tile and of four", "[gpu][relief]") {
    constexpr auto large = 2U * side;
    const imaging_erosion asked{.domain = domain_of(fine), .process = wall_storm};
    const auto one = Ground{}.worn(asked, rolling);
    const auto four = Ground{large, large}.worn(asked, rolling);
    CHECK(std::ranges::all_of(std::views::indices(large * large), [&](std::uint32_t at) {
        const auto& near = one[((at / large % side) * side) + (at % side)];
        return std::abs(four[at][0] - near[0]) < 1e-6F && std::abs(four[at][1] - near[1]) < 1e-6F;
    }));
}

TEST_CASE("All that a storm takes from the bed ends as loose matter, whatever the water still carries when it stops", "[gpu][relief]") {
    const auto [wrap, narrowing, gathering, film] = GENERATE(table<metal_wrap_mode_code, float, float, float>(
        {{metal_wrap_mode_code_periodic, 1.0F, 0.0F, 0.01F},
            {metal_wrap_mode_code_periodic, 0.5F, 4.0F, 1.0F},
            {metal_wrap_mode_code_clamp, 1.0F, 4.0F, 0.01F},
            {metal_wrap_mode_code_clamp, 0.5F, 0.0F, 1.0F}}));
    imaging_erosion asked{.domain = {.texel_size = {fine, fine * narrowing}, .across = wrap, .down = wrap}, .process = wall_storm};
    asked.process.ground.gathering = gathering;
    asked.process.storm.film = film;
    const auto states = Ground{}.worn(asked, rolling);
    const auto worn = mean(states, [&](std::uint32_t at) { return rolling(at % side, at / side) - double{states[at][0]}; });
    CAPTURE(static_cast<int>(wrap), narrowing, gathering, film, worn);
    CHECK(worn > 1e-6);
    CHECK_THAT(mean(states, [&](std::uint32_t at) { return double{states[at][1]}; }), Catch::Matchers::WithinRel(worn, 1e-2));
    CHECK(std::ranges::all_of(states, [](const auto& state) static { return std::isfinite(state[0]) && state[1] >= 0.0F && state[2] >= 0.0F; }));
}

TEST_CASE("Water gathers in a valley and runs out along it", "[gpu][relief]") {
    constexpr double slope = 0.2;
    constexpr float texel = 0x1p-6F;
    const imaging_erosion asked{
        .domain = domain_of(texel),
        .process = {.storm = {.up = {0.0F, -float{slope}, 1.0F}, .rain = 0.02F, .film = 0.01F, .storms = 1.0F}, .ground = {.travel = 0.5F, .gathering = 1.0F, .repose = 1.0e6F, .strength = 1.0e6F}}
    };
    const auto runoff = Ground{}.worn(asked, [](std::uint32_t x, std::uint32_t) static { return slope * double{texel} * std::abs(x - 15.5); }, {}, imaging_erosion_role_runoff);
    const auto down = [&](std::uint32_t at) { return double{runoff[at][1]}; };
    CHECK(mean(runoff, [&](std::uint32_t at) { return at % side > 13U && at % side < 18U ? down(at) : 0.0; }) > 0.25 * mean(runoff, down));
}

TEST_CASE("Water from one fixing leaves all it dissolved along its run, most of it in a rim where the run ends", "[gpu][relief]") {
    constexpr float dissolving = 0.0001F;
    constexpr double given = 2.0 * 8.0 * double{dissolving};
    const imaging_erosion asked{
        .domain = domain_of(fine, metal_wrap_mode_code_clamp),
        .process = {
            .storm = {.rain = 0.03F, .film = 0.05F, .storms = 8.0F},
            .ground = {.travel = 0.35F, .gathering = 1.0F, .drying = 0.0012F, .repose = 1.0e6F, .strength = 1.0e6F, .dissolving = {dissolving, 0.0F}, .fixing = {2.0F, 0.0F}}
        }
    };
    const Ground panel{};
    const auto fixing = panel.lane([](std::uint32_t x, std::uint32_t y) static { return (x == 15U || x == 16U) && y == 4U ? 1.0 : 0.0; });
    const auto crust = panel.worn(asked, flat, {{.role = imaging_erosion_role_sources, .object = fixing}, {.role = imaging_erosion_role_supply, .object = fixing}}, imaging_erosion_role_crust);
    const auto row = [&](std::uint32_t y) { return side * side * mean(crust, [&](std::uint32_t at) { return at / side == y ? double{crust[at][0]} : 0.0; }); };
    const auto rows = std::views::indices(side) | std::views::transform(row) | std::ranges::to<std::vector>();
    CAPTURE(rows);
    CHECK_THAT(std::ranges::fold_left(rows, 0.0, std::plus{}), Catch::Matchers::WithinRel(given, 0.01));
    CHECK(rows[2] < 1e-3 * given);
    CHECK(rows[8] > 0.01 * given);
    CHECK(std::ranges::max(rows | std::views::drop(8)) > 3.0 * rows[8]);
}

TEST_CASE("Water that runs off a chart goes on in the next, turned with it, and ends where nothing goes on", "[gpu][relief]") {
    constexpr auto wide = 14U;
    constexpr auto across = 18U;
    const bool joined = GENERATE(false, true);
    imaging_erosion asked{
        .domain = domain_of(fine, metal_wrap_mode_code_clamp),
        .process = {.storm = {.rain = 0.01F, .film = 0.05F, .storms = 1.0F}, .ground = {.travel = 0.25F, .gathering = 1.0F, .repose = 1.0e6F, .strength = 1.0e6F}}
    };
    const Ground sheet{};
    const auto upright = [](std::uint32_t x, std::uint32_t y) static { return x < wide && y < wide; };
    const auto turned = [](std::uint32_t x, std::uint32_t y) static { return x >= across && y < wide; };
    const auto row = [](std::uint32_t at) static {
        const auto along = at / 4U;
        const auto past = at % 2U;
        const auto place = static_cast<float>(along) + 0.5F;
        const auto deep = static_cast<float>(past) + 0.5F;
        return at % 4U < 2U ? imaging_continuation{.at = {along, wide + past}, .texel = {across + deep, wide - place}, .right = {0.0F, -1.0F}, .down = {1.0F, 0.0F}}
                            : imaging_continuation{.at = {across - 1U - past, along}, .texel = {wide - place, wide - deep}, .right = {0.0F, 1.0F}, .down = {-1.0F, 0.0F}};
    };
    const auto rows = std::views::indices(4U * wide) | std::views::transform(row) | std::ranges::to<std::vector>();
    const auto charts = sheet.numbered([&](std::uint32_t x, std::uint32_t y) {
        return upright(x, y) || (joined && x < wide && y < wide + 2U) ? 1U : turned(x, y) || (joined && x >= across - 2U && y < wide) ? 2U : 0U;
    });
    const auto facing = sheet.plane([](std::uint32_t x, std::uint32_t) static { return x < wide ? std::array{0.0F, 1.0F, 0.0F, 0.0F} : std::array{1.0F, 0.0F, 0.0F, 0.0F}; });
    std::vector<Supplied> given{
        {.role = imaging_erosion_role_charts, .object = charts},
        {.role = imaging_erosion_role_facing, .object = facing},
        {.role = imaging_erosion_role_supply, .object = sheet.lane([&](std::uint32_t x, std::uint32_t y) { return upright(x, y) ? 1.0 : 0.0; })}
    };
    given.append_range(joined ? std::vector{Supplied{.role = imaging_erosion_role_continuations, .object = sheet.buffer(rows)}} : std::vector<Supplied>{});
    asked.continuations = joined ? static_cast<std::uint32_t>(rows.size()) : 0U;
    const auto runoff = sheet.worn(asked, flat, given, imaging_erosion_role_runoff);
    const auto& left = runoff[(12U * side) + 7U];
    const auto& entered = runoff[(6U * side) + across + 1U];
    CAPTURE(joined, left[1], entered[0], entered[1]);
    CHECK(left[1] > 0.0F);
    CHECK((joined ? entered[0] > 0.8F * left[1] : entered[0] == 0.0F));
    CHECK(std::abs(entered[1]) < 0.05F * left[1]);
}

TEST_CASE("A ledge parts the water of a wall where nothing below stands as far out", "[gpu][relief]") {
    const imaging_erosion asked{
        .domain = domain_of(0x1p-8F, metal_wrap_mode_code_clamp),
        .process = {.storm = {.rain = 0.01F, .film = 1.0F, .storms = 1.0F}, .ground = {.travel = 0.25F, .gathering = 1.0F, .repose = 1.0e6F, .strength = 1.0e6F}}
    };
    const Ground wall{};
    const auto above = wall.lane([](std::uint32_t, std::uint32_t y) static { return y < 12U ? 1.0 : 0.0; });
    const auto below = [&](double proud) {
        const auto runoff =
            wall.worn(asked, [=](std::uint32_t, std::uint32_t y) { return y < 12U ? proud : 0.0; }, {{.role = imaging_erosion_role_supply, .object = above}}, imaging_erosion_role_runoff);
        return runoff[(20U * side) + 16U][1];
    };
    const auto [flush, parted] = std::array{below(0.0), below(0.03)};
    CAPTURE(flush, parted);
    CHECK(parted < 0.2F * flush);
}

// --- [RAIN]

TEST_CASE("One storm takes from rammed earth and from limestone what each loses outdoors", "[gpu][relief]") {
    constexpr double rain_a_year = 0.25;
    const imaging_erosion asked{.domain = domain_of(fine), .process = striking_rain};
    const Ground wall{};
    const auto hardness = wall.lane([](std::uint32_t, std::uint32_t y) static { return y < side / 2U ? 0.15 : 0.3; });
    const auto states = wall.worn(asked, flat, {{.role = imaging_erosion_role_hardness, .object = hardness}});
    const auto a_year = [&](std::uint32_t row) { return -double{states[row * side][0]} * rain_a_year / double{asked.process.storm.rain * asked.process.storm.storms}; };
    CAPTURE(a_year(8U), a_year(24U));
    CHECK((a_year(8U) > 0.1e-3 && a_year(8U) < 3.5e-3));
    CHECK((a_year(24U) > 7e-6 && a_year(24U) < 45e-6));
}

TEST_CASE("Slanted rain wears the face turned to it, and a ledge keeps it off what lies behind", "[gpu][relief]") {
    const double slant = GENERATE(-0.5, 0.5);
    constexpr double texel = 0.5;
    constexpr double swell = 0.25;
    imaging_erosion asked{.domain = domain_of(float{texel}), .process = striking_rain};
    const auto arrived = [&](auto height) {
        const auto states = Ground{}.worn(asked, height);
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
}

TEST_CASE("An edge wears back faster than the face behind it, and the foot of it slower", "[gpu][relief]") {
    imaging_erosion asked{.domain = domain_of(0x1p-9F, metal_wrap_mode_code_clamp), .process = striking_rain};
    asked.process.storm.storms = 40.0F;
    asked.process.ground.rounding = 0.004F;
    asked.process.ground.travel = 0.1F;
    const auto states = Ground{}.worn(asked, [](std::uint32_t x, std::uint32_t) static { return x < side / 2U ? 0.01 : 0.0; });
    const auto row = std::span{states}.subspan(side * side / 2U, side);
    const double face = 0.01 - double{row[2][0]};
    CAPTURE(face, row[15], row[16]);
    CHECK(0.01 - double{row[15][0]} > 1.3 * face);
    CHECK(-double{row[16][0]} < 0.8 * face);
}

// --- [LOOSE_MATTER]

TEST_CASE("Wind moves a dune along its own heading and off no other way", "[gpu][relief]") {
    const double heading = GENERATE(0.5, 2.0);
    constexpr auto wide = 64U;
    constexpr double texel = 0.05;
    const auto dune = [](std::uint32_t x, std::uint32_t y) static { return 0.3 * std::exp(-(std::pow(x - 31.5, 2.0) + std::pow(y - 31.5, 2.0)) * texel * texel / 0.32); };
    const imaging_erosion asked{
        .domain = domain_of(float{texel}, metal_wrap_mode_code_clamp),
        .process = {
            .storm = {.up = {0.0F, 0.0F, 1.0F}, .push = {static_cast<float>(0.1 * std::cos(heading)), static_cast<float>(0.1 * std::sin(heading))}, .wake = 0.1F, .storms = 12.0F},
            .ground = {.travel = 1.0F, .repose = 0.6F, .strength = 1.0e6F, .settling = 3.0F}
        }
    };
    const Ground sand{wide, wide};
    const auto states = sand.worn(asked, dune, {{.role = imaging_erosion_role_loose, .object = sand.lane([&](std::uint32_t x, std::uint32_t y) { return 0.2 + dune(x, y); })}});
    const auto above = [](const auto& state) static { return std::array{std::max(state[0] + state[1] - 0.03F, 0.0F), 0.0F, 0.0F, 0.0F}; };
    const auto found = Light_moments::of(states | std::views::transform(above) | std::ranges::to<std::vector>(), wide);
    const double across = found.across - 31.5;
    const double down = found.down - 31.5;
    CAPTURE(across, down);
    CHECK((across * std::cos(heading)) + (down * std::sin(heading)) > 0.3);
    CHECK(std::abs((down * std::cos(heading)) - (across * std::sin(heading))) < 0.2 * std::hypot(across, down));
}

TEST_CASE("Loose grains slide to their angle of repose and keep their volume", "[gpu][relief]") {
    const float repose = GENERATE(0.4F, 0.8F);
    const imaging_erosion asked{
        .domain = domain_of(1.0F, metal_wrap_mode_code_clamp), .process = {.storm = {.up = {0.0F, 0.0F, 1.0F}, .storms = 1.0F}, .ground = {.travel = 31.0F, .repose = repose, .strength = 1.0e6F}}
    };
    const Ground ground{};
    const auto pile = [](std::uint32_t x, std::uint32_t y) static { return std::max(0.0, 8.0 - 2.0 * std::hypot(x - 15.5, y - 15.5)); };
    const auto slid = [&](auto lying) { return ground.worn(asked, lying, {{.role = imaging_erosion_role_loose, .object = ground.lane(lying)}}); };
    const auto settled =
        std::ranges::fold_left(std::views::indices(30), slid(pile), [&](const auto& held, int) { return slid([&](std::uint32_t x, std::uint32_t y) { return double{held[y * side + x][1]}; }); });
    const auto height = [&](std::uint32_t x, std::uint32_t y) { return settled[y * side + x][1]; };
    const auto steepest = std::ranges::max(std::views::indices(side * (side - 1U)) | std::views::transform([&](std::uint32_t at) {
        const auto [near, along] = std::array{at / side, at % side};
        return std::max(std::abs(height(near + 1U, along) - height(near, along)), std::abs(height(along, near + 1U) - height(along, near)));
    }));
    CAPTURE(repose, steepest);
    CHECK((steepest > 0.95F * repose && steepest < 1.01F * repose));
    CHECK_THAT(mean(settled, [&](std::uint32_t at) { return double{settled[at][1]}; }), Catch::Matchers::WithinRel(mean(settled, [&](std::uint32_t at) { return pile(at % side, at / side); }), 1e-4));
}

}
