#import <Metal/MTLTexture.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <initializer_list>
#include <numbers>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/imaging/analysis/stripes.h"
#include "graphics/session/session.h"
#include "metal/operation.hpp"

namespace graphics::imaging {

namespace {

using test::metal::Operation_stage;
using test::metal::Supplied;

// --- [FIXTURES] ------------------------------------------------------------------------

using std::array<float, 4> = std::array<float, 4>;

constexpr std::uint32_t side = 96U;
constexpr auto rate = 0.25F;

constexpr auto four_pixels_apart = Imaging_stripes{
    .rows =
        {.spacing = 1.0F / rate,
            .pitch = 1.0F,
            .stagger = 0.0F,
            .angle = 0.0F,
            .hand = 0.0F,
            .following = 1.0F,
            .crowding = {0.0F, 0.0F},
            .middle = 0.5F,
            .reach = 4.0F,
            .tone = {1.0F, 0.0F, 0.0F, 0.0F},
            .ground = 0.0F,
            .slack = 0.5F,
            .interval = 1.0F,
            .level = 0U},
    .structure = {.deviation = 0.0F, .faint = 0.01F},
    .motion = {.across = {1.0F, 0.0F}, .down = {0.0F, 1.0F}, .span = -1.0F, .moment = 0.0F, .confident = 0U, .fit = picture_fit_stretched}
};

auto running(float angle) -> std::array<float, 4> {
    const auto turn = std::array{std::cos(angle), std::sin(angle)};
    return {turn[1] * turn[1], -turn[0] * turn[1], turn[0] * turn[0], 1.0F};
}

auto solved(const Operation_stage& stage, const Imaging_stripes& record, Imaging_stripes_role role, std::initializer_list<Supplied> supplied) -> std::vector<std::array<float, 4>> {
    return stage.picture(imaging_stripes_plan, record, role, supplied);
}

auto at(const std::vector<std::array<float, 4>>& texels, std::uint32_t x, std::uint32_t y) -> const std::array<float, 4>& { return texels[y * side + x]; }

auto apart(float from, float to) -> float { return std::abs(to - from - std::rint(to - from)); }

auto everywhere(auto holds) -> std::size_t {
    return static_cast<std::size_t>(std::ranges::count_if(std::views::indices(side * side), [&](std::uint32_t place) { return !holds(place % side, place / side); }));
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Rows run straight up to an outline from both sides and are parted by it", "[gpu][analysis]") {
    constexpr auto edge = side / 2U + 1U;
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto form = stage.plane([](std::uint32_t x, std::uint32_t) static { return running(x < edge ? std::numbers::pi_v<float> / 2.0F : 0.0F); });
        const auto outlines = stage.plane([](std::uint32_t x, std::uint32_t) static { return std::array<float, 4>{x + 1U == edge ? 1.0F : 0.0F, x == edge ? 1.0F : 0.0F, 0.0F, 0.0F}; });
        const auto rows =
            solved(stage, four_pixels_apart, imaging_stripes_role_stripes, {{.role = imaging_stripes_role_form, .object = form}, {.role = imaging_stripes_role_outlines, .object = outlines}});
        CHECK(everywhere([&](std::uint32_t x, std::uint32_t y) {
            const auto& own = at(rows, x, y);
            const auto right = x + 1U == side || x + 1U == edge ? (x < edge ? rate : 0.0F) : apart(own[0], at(rows, x + 1U, y)[0]);
            const auto down = y + 1U == side ? (x < edge ? 0.0F : rate) : apart(own[0], at(rows, x, y + 1U)[0]);
            return std::abs(right - (x < edge ? rate : 0.0F)) < 0.01F && std::abs(down - (x < edge ? 0.0F : rate)) < 0.01F;
        }) == 0U);
        CHECK(everywhere([&](std::uint32_t x, std::uint32_t y) { return y + 1U == side || at(rows, x, y)[2] == (x + 1U == edge ? 2.0F : 0.0F); }) == 0U);
    }
}

TEST_CASE("Rows and marks face one way where the form crosses square to the hand", "[gpu][analysis]") {
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto form = stage.plane([](std::uint32_t x, std::uint32_t) static { return running(1.0F + 1.1F * static_cast<float>(x) / side); });
        const auto waves = solved(stage, four_pixels_apart, imaging_stripes_role_waves, {{.role = imaging_stripes_role_form, .object = form}});
        CHECK(everywhere([&](std::uint32_t x, std::uint32_t y) {
            const auto& own = at(waves, x, y);
            const auto& next = at(waves, std::min(x + 1U, side - 1U), y);
            return own[0] * next[0] + own[1] * next[1] > 0.0F;
        }) == 0U);
    }
}

TEST_CASE("Rows around a point close as rings, and only its middle is left uncounted", "[gpu][analysis]") {
    constexpr auto middle = side / 2.0F - 0.5F;
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto form =
            stage.plane([](std::uint32_t x, std::uint32_t y) static { return running(std::atan2(static_cast<float>(y) - middle, static_cast<float>(x) - middle) + std::numbers::pi_v<float> / 2.0F); });
        const auto rows = solved(stage, four_pixels_apart, imaging_stripes_role_stripes, {{.role = imaging_stripes_role_form, .object = form}});
        CHECK(everywhere([&](std::uint32_t x, std::uint32_t y) {
            const auto away = std::max(std::abs(static_cast<float>(x) - middle), std::abs(static_cast<float>(y) - middle));
            return at(rows, x, y)[2] == 0.0F || (at(rows, x, y)[2] == 0.5F && away < 3.0F);
        }) == 0U);
        CHECK(at(rows, side / 2U - 1U, side / 2U - 1U)[2] == 0.5F);
    }
}

TEST_CASE("Regular rows need no correction of their ink, however wide they are and up to the border", "[gpu][analysis]") {
    const auto darkness = GENERATE(0.125F, 0.25F, 0.5F, 0.8F);
    CAPTURE(darkness);
    @autoreleasepool {
        const Operation_stage stage{side, side};
        auto record = four_pixels_apart;
        record.rows.crowding = {1.0F, 0.0F};
        const auto form = stage.plane([](std::uint32_t, std::uint32_t) static { return running(0.35F); });
        const auto tone = stage.plane([darkness](std::uint32_t, std::uint32_t) { return std::array<float, 4>{darkness, 0.0F, 0.0F, 1.0F}; });
        const auto rows = solved(stage, record, imaging_stripes_role_stripes, {{.role = imaging_stripes_role_form, .object = form}, {.role = imaging_stripes_role_tone, .object = tone}});
        CHECK(everywhere([&](std::uint32_t x, std::uint32_t y) { return std::abs(at(rows, x, y)[3]) < 0.01F; }) == 0U);
    }
}

TEST_CASE("Marks stay on a sleeve that moves and on the coat it uncovers", "[gpu][analysis]") {
    constexpr auto step = 3U;
    const auto edge_of = [](std::uint32_t frame) static { return 24U + step * frame; };
    @autoreleasepool {
        Operation_stage stage{side, side};
        stage.stream.reset(graphics_stream_create());
        const auto frames = std::views::indices(6U) | std::views::transform([&](std::uint32_t frame) {
            const auto low = edge_of(frame);
            const auto on_sleeve = [low](std::uint32_t x) { return x >= low && x < low + 30U; };
            const auto form = stage.plane([&](std::uint32_t x, std::uint32_t) { return running(on_sleeve(x) ? 0.3F : 1.4F); });
            const auto outlines = stage.plane([&](std::uint32_t x, std::uint32_t) {
                const auto leaves = on_sleeve(x) != on_sleeve(x + 1U) || (x > 0U && on_sleeve(x) != on_sleeve(x - 1U));
                return std::array<float, 4>{leaves && on_sleeve(x) ? 1.0F : 0.0F, leaves && !on_sleeve(x) ? 1.0F : 0.0F, 0.0F, 0.0F};
            });
            const auto motion = stage.plane([&](std::uint32_t x, std::uint32_t) { return std::array<float, 4>{on_sleeve(x) ? -static_cast<float>(step) : 0.0F, 0.0F, 0.0F, 0.0F}; });
            return solved(stage,
                four_pixels_apart,
                imaging_stripes_role_stripes,
                {{.role = imaging_stripes_role_form, .object = form}, {.role = imaging_stripes_role_outlines, .object = outlines}, {.role = imaging_stripes_role_motion, .object = motion}});
        }) | std::ranges::to<std::vector>();
        const auto moved = step * static_cast<std::uint32_t>(frames.size() - 1UZ);
        const auto alike = [](const std::array<float, 4>& before, const std::array<float, 4>& after) static { return std::abs(before[0] - after[0]) < 0.1F && std::abs(before[1] - after[1]) < 0.1F; };
        CHECK(everywhere([&](std::uint32_t x, std::uint32_t y) {
            const auto low = edge_of(0U);
            return x < low || x >= low + 30U || alike(at(frames.front(), x, y), at(frames.back(), x + moved, y));
        }) == 0U);
        CHECK(everywhere([&](std::uint32_t x, std::uint32_t y) { return x >= edge_of(0U) || alike(at(frames.front(), x, y), at(frames.back(), x, y)); }) == 0U);
        CHECK(everywhere([&](std::uint32_t x, std::uint32_t y) {
            const auto bared = x + 1U < edge_of(0U) + moved && y + 1U < side;
            return !bared || std::abs(apart(at(frames.back(), x, y)[0], at(frames.back(), x + 1U, y)[0]) - rate * std::sin(1.4F)) < 0.05F;
        }) == 0U);
    }
}

TEST_CASE("Rows on a cloth that comes closer are laid anew before they stray past their slack", "[gpu][analysis]") {
    constexpr auto growth = 1.04F;
    constexpr auto middle = side / 2.0F - 0.5F;
    @autoreleasepool {
        Operation_stage stage{side, side};
        stage.stream.reset(graphics_stream_create());
        const auto form = stage.plane([](std::uint32_t, std::uint32_t) static { return running(0.0F); });
        const auto motion = stage.plane([](std::uint32_t x, std::uint32_t y) static {
            return std::array<float, 4>{(static_cast<float>(x) - middle) * (1.0F / growth - 1.0F), (static_cast<float>(y) - middle) * (1.0F / growth - 1.0F), 0.0F, 0.0F};
        });
        const auto frames = std::views::indices(24U) | std::views::transform([&](std::uint32_t) {
            return solved(stage, four_pixels_apart, imaging_stripes_role_stripes, {{.role = imaging_stripes_role_form, .object = form}, {.role = imaging_stripes_role_motion, .object = motion}});
        }) | std::ranges::to<std::vector>();
        std::ranges::for_each(std::views::enumerate(frames), [](const auto& row) static {
            const auto& [frame, rows] = row;
            auto rises =
                std::views::indices(side * (side - 1U)) | std::views::transform([&](std::uint32_t place) { return apart(rows[place][0], rows[place + side][0]); }) | std::ranges::to<std::vector>();
            const auto half = std::ranges::next(rises.begin(), std::ranges::ssize(rises) / 2);
            std::ranges::nth_element(rises, half);
            CAPTURE(frame, *half);
            CHECK(*half > rate * (1.0F - four_pixels_apart.rows.slack));
            CHECK(*half < rate * 1.1F);
        });
    }
}

}
