#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <initializer_list>
#include <iterator>
#include <numbers>
#include <ranges>
#include <vector>

#include "metal/operation.hpp"

extern "C" {
#include "graphics/imaging/relief/erosion.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr auto side = 32U;
constexpr float fine = 0x1p-7F;

using test::metal::Supplied;

struct Ground : test::metal::Operation_stage {
    explicit Ground(std::uint32_t width = side, std::uint32_t height = side)
        : Operation_stage{width, height} {}

    auto leveled(auto height) const -> id<MTLTexture> {
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:size.width height:size.height mipmapped:YES];
        descriptor.usage = MTLTextureUsageShaderRead;
        const id<MTLTexture> heights = [device newTextureWithDescriptor:descriptor];
        std::ranges::for_each(std::views::indices(heights.mipmapLevelCount), [&](std::size_t level) {
            const auto block = 1U << level;
            const auto [width, rows] = std::array{std::max(size.width >> level, 1U), std::max(size.height >> level, 1U)};
            const auto averaged = [&](std::uint32_t at) {
                const auto within = [&](std::uint32_t cell) { return height(((at % width) * block) + (cell % block), ((at / width) * block) + (cell / block)); };
                return static_cast<float>(std::ranges::fold_left(std::views::indices(block * block) | std::views::transform(within), 0.0, std::plus{}) / static_cast<double>(block * block));
            };
            const auto texels = std::views::indices(width * rows) | std::views::transform(averaged) | std::ranges::to<std::vector>();
            [heights replaceRegion:MTLRegionMake2D(0U, 0U, width, rows) mipmapLevel:level withBytes:texels.data() bytesPerRow:width * sizeof(float)];
        });
        return heights;
    }

    auto lane(auto value) const -> id<MTLTexture> {
        return plane([&](std::uint32_t x, std::uint32_t y) { return std::array{static_cast<float>(value(x, y)), 0.0F, 0.0F, 0.0F}; });
    }

    auto worn(const imaging_erosion& asked, id<MTLTexture> heights, std::initializer_list<Supplied> also = {}, imaging_erosion_role role = imaging_erosion_role_ground) const {
        std::array<Supplied, 3U> given{};
        given.fill({.role = imaging_erosion_role_levels, .object = heights});
        std::ranges::copy(also, std::next(given.begin()));
        return picture(imaging_erosion_plan, asked, role, {given[0], given[1], given[2]});
    }
};

auto mean(const auto& states, auto value) -> double {
    return std::ranges::fold_left(std::views::indices(states.size()) | std::views::transform(value), 0.0, std::plus{}) / static_cast<double>(states.size());
}

auto domain_of(float texel, metal_wrap_mode_code wrap = metal_wrap_mode_code_periodic) -> Relief_domain { return {.texel_size = {texel, texel}, .across = wrap, .down = wrap}; }

constexpr auto rolling = [](std::uint32_t x, std::uint32_t y) static {
    constexpr double turn = 2.0 * std::numbers::pi / double{side};
    return 0.004 * (std::sin(turn * static_cast<double>(x + 2U * y)) + (0.5 * std::cos(turn * static_cast<double>(3U * x))));
};
constexpr auto flat = [](std::uint32_t, std::uint32_t) static { return 0.0; };

constexpr Relief_erosion wall_storm{
    .storm = {.drift = {0.0F, 1.0F}, .rain = 0.01F, .film = 0.05F, .storms = 8.0F},
    .ground = {.travel = 0.25F, .gathering = 1.0F, .soaking = 6.0F, .drying = 0.001F, .repose = 1.4F, .strength = 3.0F, .beating = 0.01F, .capacity = 0.02F, .abrasion = 10.0F, .settling = 40.0F}
};

constexpr Relief_erosion striking_rain{
    .storm = {.rain = 0.01F, .storms = 2.0F}, .ground = {.travel = 1.0F, .shedding = 1.0e6F, .repose = 1.0e6F, .strength = 1.0e6F, .selectivity = 4.5F, .beating = 0.01F}
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A storm wears a meter of wall alike in a picture of one tile and of four", "[gpu][relief]") {
    constexpr auto large = 2U * side;
    const imaging_erosion asked{.domain = domain_of(fine), .process = wall_storm};
    const Ground tile{};
    const Ground tiles{large, large};
    const auto one = tile.worn(asked, tile.leveled(rolling));
    const auto four = tiles.worn(asked, tiles.leveled(rolling));
    CHECK(mean(one, [&](std::size_t at) { return rolling(at % side, at / side) - double{one[at][0]}; }) > 1e-6);
    CHECK(std::ranges::all_of(std::views::indices(four.size()), [&](std::size_t at) {
        const auto& near = one[((at / large % side) * side) + (at % side)];
        return std::abs(four[at][0] - near[0]) < 1e-6F && std::abs(four[at][1] - near[1]) < 1e-6F;
    }));
}

TEST_CASE("All that a storm takes from the bed ends as loose matter, whatever the water still carries when it stops", "[gpu][relief]") {
    const auto wrap = GENERATE(metal_wrap_mode_code_periodic, metal_wrap_mode_code_clamp);
    const float narrowing = GENERATE(1.0F, 0.5F);
    const float gathering = GENERATE(0.0F, 4.0F);
    const float film = GENERATE(0.01F, 1.0F);
    imaging_erosion asked{.domain = {.texel_size = {fine, fine * narrowing}, .across = wrap, .down = wrap}, .process = wall_storm};
    asked.process.ground.gathering = gathering;
    asked.process.storm.film = film;
    const Ground wall{};
    const auto states = wall.worn(asked, wall.leveled(rolling));
    const auto worn = mean(states, [&](std::size_t at) { return rolling(at % side, at / side) - double{states[at][0]}; });
    CAPTURE(static_cast<int>(wrap), narrowing, gathering, film, worn);
    CHECK(worn > 1e-6);
    CHECK_THAT(mean(states, [&](std::size_t at) { return double{states[at][1]}; }), Catch::Matchers::WithinRel(worn, 1e-2));
    CHECK(std::ranges::all_of(states, [](const auto& state) static { return std::isfinite(state[0]) && state[1] >= 0.0F && state[2] >= 0.0F; }));
}

TEST_CASE("Ten storms take ten times what one takes, and none takes nothing", "[gpu][relief]") {
    const Ground wall{};
    const auto worn = [&](float storms) {
        imaging_erosion asked{.domain = domain_of(fine), .process = wall_storm};
        asked.process.storm.storms = storms;
        const auto states = wall.worn(asked, wall.leveled(rolling));
        return -mean(states, [&](std::size_t at) { return double{states[at][0]}; });
    };
    CHECK(std::abs(worn(0.0F)) < 1e-7);
    CHECK_THAT(worn(1.0F) / worn(0.1F), Catch::Matchers::WithinRel(10.0, 0.05));
}

TEST_CASE("One storm takes from rammed earth and from limestone what each loses outdoors", "[gpu][relief]") {
    constexpr double rain_a_year = 0.25;
    imaging_erosion asked{.domain = domain_of(fine), .process = striking_rain};
    asked.process.ground.beating = 0.014F;
    const Ground wall{};
    const auto hardness = wall.lane([](std::uint32_t, std::uint32_t y) static { return y < side / 2U ? 0.15 : 0.3; });
    const auto states = wall.worn(asked, wall.leveled(flat), {{.role = imaging_erosion_role_hardness, .object = hardness}});
    const auto a_year = [&](std::size_t row) { return -double{states[row * side][0]} * rain_a_year / double{asked.process.storm.rain * asked.process.storm.storms}; };
    CAPTURE(a_year(8U), a_year(24U));
    CHECK((a_year(8U) > 0.1e-3 && a_year(8U) < 3.5e-3));
    CHECK((a_year(24U) > 7e-6 && a_year(24U) < 45e-6));
}

TEST_CASE("Slanted rain wears the face turned to it, and a ledge keeps it off what lies behind", "[gpu][relief]") {
    const float slant = GENERATE(-0.5F, 0.5F);
    constexpr float texel = 0.5F;
    constexpr double turn = 2.0 * std::numbers::pi / double{side};
    imaging_erosion asked{.domain = domain_of(texel), .process = striking_rain};
    const auto arrived = [&](auto height) {
        const Ground ground{};
        const auto states = ground.worn(asked, ground.leveled(height));
        const auto& [storm, bed] = asked.process;
        return std::views::indices(states.size())
               | std::views::transform([&](std::size_t at) { return (height(at % side, at / side) - double{states[at][0]}) / double{storm.storms * storm.rain * bed.beating}; })
               | std::ranges::to<std::vector>();
    };
    asked.process.storm.slant = {slant, 0.0F};
    const auto wet = arrived([](std::uint32_t x, std::uint32_t) static { return 0.01 * std::sin(turn * static_cast<double>(x)); });
    CHECK(std::ranges::all_of(std::views::indices(wet.size()),
        [&](std::size_t at) { return std::abs(wet[at] - 1.0 - (0.01 * double{slant} * std::cos(turn * static_cast<double>(at % side)) * std::sin(turn) / double{texel})) < 2e-3; }));
    asked.process.storm.slant = {4.0F * slant, 0.0F};
    asked.process.storm.scatter = 0.2F;
    const auto ledge = arrived([](std::uint32_t x, std::uint32_t) static { return x == 15U || x == 16U ? 4.0 : 0.0; });
    CHECK(std::abs(ledge[(8U * side) + (slant > 0.0F ? 20U : 11U)]) < 0.01);
    CHECK(ledge[(8U * side) + (slant > 0.0F ? 8U : 23U)] > 0.9);
}

TEST_CASE("An edge wears back faster than the face behind it, and the foot of it slower", "[gpu][relief]") {
    const float turned = GENERATE(0.0F, 1.0F);
    imaging_erosion asked{.domain = domain_of(0x1p-9F, metal_wrap_mode_code_clamp), .process = striking_rain};
    asked.process.storm.storms = 40.0F;
    asked.process.ground.beating = 0.02F;
    asked.process.ground.rounding = 0.004F;
    asked.process.ground.travel = 0.1F;
    const auto block = [&](std::uint32_t x, std::uint32_t y) { return (turned > 0.0F ? y : x) < side / 2U ? 0.01 : 0.0; };
    const Ground ground{};
    const auto states = ground.worn(asked, ground.leveled(block));
    const auto lost = [&](std::uint32_t at) {
        const auto [x, y] = turned > 0.0F ? std::array{side / 2U, at} : std::array{at, side / 2U};
        return block(x, y) - double{states[(y * side) + x][0]};
    };
    CAPTURE(lost(2U), lost(15U), lost(16U));
    CHECK(lost(15U) > 1.3 * lost(2U));
    CHECK(lost(16U) < 0.8 * lost(2U));
}

TEST_CASE("Water runs in the channel an earlier storm cut", "[gpu][relief]") {
    imaging_erosion asked{
        .domain = domain_of(0x1p-6F),
        .process = {
            .storm = {.drift = {0.0F, 0.2F}, .rain = 0.02F, .film = 0.01F, .storms = 10.0F},
            .ground = {
                .travel = 0.5F, .gathering = 1.0F, .soaking = 1.0F, .repose = 0.6F, .strength = 1.1F, .selectivity = 4.5F, .beating = 0.02F, .capacity = 0.3F, .abrasion = 6.0F, .settling = 8.0F
            }
        }
    };
    const Ground slope{};
    const auto soft = [](std::size_t x) static { return x >= 14U && x < 18U; };
    const auto hardness = slope.lane([&](std::uint32_t x, std::uint32_t) { return soft(x) ? 0.0 : 0.6; });
    const auto first = slope.worn(asked, slope.leveled(flat), {{.role = imaging_erosion_role_hardness, .object = hardness}});
    const auto cut = [&](std::uint32_t x, std::uint32_t y) { return double{first[(y * side) + x][0]} + double{first[(y * side) + x][1]}; };
    const auto loose = slope.lane([&](std::uint32_t x, std::uint32_t y) { return first[(y * side) + x][1]; });
    const auto second = slope.worn(asked, slope.leveled(cut), {{.role = imaging_erosion_role_loose, .object = loose}}, imaging_erosion_role_runoff);
    const auto within = mean(second, [&](std::size_t at) { return soft(at % side) ? double{second[at][1]} : 0.0; }) * double{side} / 4.0;
    CHECK(within > 1.5 * mean(second, [&](std::size_t at) { return double{second[at][1]}; }));
}

TEST_CASE("Wind moves a dune along its own heading and off no other way", "[gpu][relief]") {
    const double heading = GENERATE(0.0, 0.5, 2.0);
    constexpr auto wide = 64U;
    constexpr double texel = 0.05;
    const auto dune = [](std::uint32_t x, std::uint32_t y) static {
        return 0.3 * std::exp(-(std::pow(static_cast<double>(x) - 31.5, 2.0) + std::pow(static_cast<double>(y) - 31.5, 2.0)) * texel * texel / 0.32);
    };
    const imaging_erosion asked{
        .domain = domain_of(static_cast<float>(texel), metal_wrap_mode_code_clamp),
        .process = {
            .storm = {.push = {static_cast<float>(0.1 * std::cos(heading)), static_cast<float>(0.1 * std::sin(heading))}, .wake = 0.1F, .storms = 12.0F},
            .ground = {.travel = 1.0F, .repose = 0.6F, .strength = 1.0e6F, .settling = 3.0F}
        }
    };
    const Ground sand{wide, wide};
    const auto states = sand.worn(asked, sand.leveled(dune), {{.role = imaging_erosion_role_loose, .object = sand.lane([&](std::uint32_t x, std::uint32_t y) { return 0.2 + dune(x, y); })}});
    const auto moved = [&](auto away) {
        const auto about = [&](auto height) {
            const auto above = [&](std::size_t at) { return std::max(height(at) - 0.03, 0.0); };
            return mean(states, [&](std::size_t at) { return above(at) * static_cast<double>(away(at)); }) / mean(states, above);
        };
        return about([&](std::size_t at) { return double{states[at][0]} + double{states[at][1]}; }) - about([&](std::size_t at) { return dune(at % wide, at / wide); });
    };
    const auto across = moved([](std::size_t at) static { return at % wide; });
    const auto down = moved([](std::size_t at) static { return at / wide; });
    CAPTURE(across, down);
    CHECK((across * std::cos(heading)) + (down * std::sin(heading)) > 0.3);
    CHECK(std::abs((down * std::cos(heading)) - (across * std::sin(heading))) < 0.2 * std::hypot(across, down));
}

TEST_CASE("Loose grains slide to their angle of repose and keep their volume", "[gpu][relief]") {
    const float repose = GENERATE(0.4F, 0.8F);
    const auto pile = [](std::uint32_t x, std::uint32_t y) static { return std::max(0.0, 8.0 - (2.0 * std::hypot(static_cast<double>(x) - 15.5, static_cast<double>(y) - 15.5))); };
    const imaging_erosion asked{.domain = domain_of(1.0F, metal_wrap_mode_code_clamp), .process = {.storm = {.storms = 1.0F}, .ground = {.travel = 31.0F, .repose = repose, .strength = 1.0e6F}}};
    const Ground ground{};
    const auto start = ground.worn(asked, ground.leveled(pile), {{.role = imaging_erosion_role_loose, .object = ground.lane(pile)}});
    const auto settled = std::ranges::fold_left(std::views::indices(30), start, [&](const auto& held, int) {
        const auto lying = [&](std::uint32_t x, std::uint32_t y) { return double{held[(y * side) + x][1]}; };
        return ground.worn(asked, ground.leveled(lying), {{.role = imaging_erosion_role_loose, .object = ground.lane(lying)}});
    });
    const auto height = [&](std::size_t x, std::size_t y) { return settled[(y * side) + x][1]; };
    const auto steepest = std::ranges::max(std::views::indices(side * (side - 1U)) | std::views::transform([&](std::size_t at) {
        const auto [x, y] = std::array{(at / side) + 1U, at % side};
        return std::max(std::abs(height(x, y) - height(x - 1U, y)), std::abs(height(y, x) - height(y, x - 1U)));
    }));
    CAPTURE(repose, steepest);
    CHECK((steepest > 0.95F * repose && steepest < 1.01F * repose));
    CHECK_THAT(mean(settled, [&](std::size_t at) { return double{settled[at][1]}; }), Catch::Matchers::WithinRel(mean(settled, [&](std::size_t at) { return pile(at % side, at / side); }), 1e-4));
}

TEST_CASE("Water from one fixing leaves all it dissolved along its run, most of it in a rim where the run ends", "[gpu][relief]") {
    constexpr float dissolving = 0.0001F;
    constexpr double given = 2.0 * 8.0 * double{dissolving};
    const imaging_erosion asked{
        .domain = domain_of(fine, metal_wrap_mode_code_clamp),
        .process = {
            .storm = {.drift = {0.0F, 1.0F}, .rain = 0.03F, .film = 0.05F, .storms = 8.0F},
            .ground = {.travel = 0.35F, .gathering = 1.0F, .drying = 0.0012F, .repose = 1.0e6F, .strength = 1.0e6F, .dissolving = {dissolving, 0.0F}, .fixing = {2.0F, 0.0F}}
        }
    };
    const Ground panel{};
    const auto fixing = panel.lane([](std::uint32_t x, std::uint32_t y) static { return (x == 15U || x == 16U) && y == 4U ? 1.0 : 0.0; });
    const auto crust =
        panel.worn(asked, panel.leveled(flat), {{.role = imaging_erosion_role_sources, .object = fixing}, {.role = imaging_erosion_role_supply, .object = fixing}}, imaging_erosion_role_crust);
    const auto row = [&](std::size_t y) { return std::ranges::fold_left(std::views::indices(side), 0.0, [&](double sum, std::size_t x) { return sum + double{crust[(y * side) + x][0]}; }); };
    const auto rows = std::views::indices(std::size_t{side}) | std::views::transform(row) | std::ranges::to<std::vector>();
    CAPTURE(rows);
    CHECK_THAT(std::ranges::fold_left(rows, 0.0, std::plus{}), Catch::Matchers::WithinRel(given, 0.01));
    CHECK(rows[2] < 1e-3 * given);
    CHECK(rows[8] > 0.01 * given);
    CHECK(std::ranges::max(rows | std::views::drop(8)) > 3.0 * rows[8]);
}

}
