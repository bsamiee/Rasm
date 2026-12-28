#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <ranges>
#include <vector>

#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/session/session.h"
#include "metal/operation.hpp"

namespace graphics::imaging {

namespace {

using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr std::uint32_t side = 96U;
constexpr auto middle = side / 2.0F - 0.5F;
constexpr auto rate = 0.25F;

constexpr Stripes four_pixels_apart{
    .spacing = 1.0F / rate,
    .pitch = 1.0F,
    .middle = 1.0F,
    .reach = 4.0F,
    .tone = {1.0F, 0.0F, 0.0F, 0.0F},
    .course = {
        .following = 1.0F, .slack = 0.5F, .interval = 1.0F, .motion = {.across = {1.0F, 0.0F}, .down = {0.0F, 1.0F}, .span = -1.0F, .moment = 0.0F, .confident = 0U, .fit = picture_fit_stretched}
    }
};

constexpr auto guide(imaging_guide held) -> std::uint32_t { return std::uint32_t{imaging_stripes_role_guides} + held; }

auto running(float angle) -> std::array<float, 4> {
    const auto turn = std::array{std::cos(angle), std::sin(angle)};
    return {turn[1] * turn[1], -turn[0] * turn[1], turn[0] * turn[0], 1.0F};
}

auto at(const std::vector<std::array<float, 4>>& texels, std::uint32_t x, std::uint32_t y) -> const std::array<float, 4>& { return texels[y * side + x]; }

auto apart(float from, float to) -> float { return std::abs(to - from - std::rint(to - from)); }

auto misses(auto holds) -> std::ptrdiff_t {
    return std::ranges::count_if(std::views::indices(side * side), [&](std::uint32_t place) { return !holds(place % side, place / side); });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Rows of any width run straight up to an outline from both sides, are parted by it and need no correction of their ink", "[gpu][analysis]") {
    constexpr auto edge = side / 2U + 1U;
    const auto darkness = GENERATE(1.0F, 0.25F);
    CAPTURE(darkness);
    auto record = four_pixels_apart;
    record.crowding = {1.0F, 0.0F};
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto form = stage.plane([](std::uint32_t x, std::uint32_t) static { return running(x < edge ? std::numbers::pi_v<float> / 2.0F : 0.0F); });
        const auto outlines = stage.plane([](std::uint32_t x, std::uint32_t) static { return std::array{x + 1U == edge ? 1.0F : 0.0F, x == edge ? 1.0F : 0.0F, 0.0F, 0.0F}; });
        const auto tone = stage.plane([darkness](std::uint32_t, std::uint32_t) { return std::array{darkness, 0.0F, 0.0F, 1.0F}; });
        const auto rows = stage.picture(imaging_stripes_plan,
            record,
            imaging_stripes_role_stripes,
            {{.role = guide(imaging_guide_form), .object = form}, {.role = guide(imaging_guide_outlines), .object = outlines}, {.role = imaging_stripes_role_tone, .object = tone}});
        CHECK(misses([&](std::uint32_t x, std::uint32_t y) {
            const auto right = x + 1U == side || x + 1U == edge || std::abs(apart(at(rows, x, y)[0], at(rows, x + 1U, y)[0]) - (x < edge ? darkness * rate : 0.0F)) < 0.01F;
            const auto down = y + 1U == side || std::abs(apart(at(rows, x, y)[0], at(rows, x, y + 1U)[0]) - (x < edge ? 0.0F : darkness * rate)) < 0.01F;
            return right && down;
        }) == 0);
        CHECK(misses([&](std::uint32_t x, std::uint32_t y) { return y + 1U == side || at(rows, x, y)[2] == (x + 1U == edge ? 2.0F : 0.0F); }) == 0);
        CHECK(misses([&](std::uint32_t x, std::uint32_t y) { return std::abs(at(rows, x, y)[3]) < 0.01F; }) == 0);
    }
}

TEST_CASE("Rows and marks face one way where the form crosses square to the hand", "[gpu][analysis]") {
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto form = stage.plane([](std::uint32_t x, std::uint32_t) static { return running(1.0F + 1.1F * static_cast<float>(x) / side); });
        const auto waves = stage.picture(imaging_stripes_plan, four_pixels_apart, imaging_stripes_role_waves, {{.role = guide(imaging_guide_form), .object = form}});
        CHECK(misses([&](std::uint32_t x, std::uint32_t y) {
            const auto& own = at(waves, x, y);
            const auto& next = at(waves, std::min(x + 1U, side - 1U), y);
            return own[0] * next[0] + own[1] * next[1] > 0.0F;
        }) == 0);
    }
}

TEST_CASE("Rows around a point close as rings, and only its middle is left uncounted", "[gpu][analysis]") {
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto form =
            stage.plane([](std::uint32_t x, std::uint32_t y) static { return running(std::atan2(static_cast<float>(y) - middle, static_cast<float>(x) - middle) + std::numbers::pi_v<float> / 2.0F); });
        const auto rows = stage.picture(imaging_stripes_plan, four_pixels_apart, imaging_stripes_role_stripes, {{.role = guide(imaging_guide_form), .object = form}});
        CHECK(misses([&](std::uint32_t x, std::uint32_t y) {
            const auto away = std::max(std::abs(static_cast<float>(x) - middle), std::abs(static_cast<float>(y) - middle));
            return at(rows, x, y)[2] == 0.0F || (at(rows, x, y)[2] == 0.5F && away < 3.0F);
        }) == 0);
        CHECK(at(rows, side / 2U - 1U, side / 2U - 1U)[2] == 0.5F);
    }
}

TEST_CASE("Marks stay on a sleeve that moves and on the coat it uncovers", "[gpu][analysis]") {
    constexpr auto step = 3U;
    constexpr auto turns = 6U;
    constexpr auto low = 24U;
    constexpr auto width = 30U;
    constexpr auto moved = step * (turns - 1U);
    @autoreleasepool {
        Operation_stage stage{side, side};
        stage.stream.reset(graphics_stream_create());
        const auto frames = std::views::indices(turns) | std::views::transform([&](std::uint32_t frame) {
            const auto on_sleeve = [frame](std::uint32_t x) { return x >= low + step * frame && x < low + width + step * frame; };
            const auto form = stage.plane([&](std::uint32_t x, std::uint32_t) { return running(on_sleeve(x) ? 0.3F : 1.4F); });
            const auto outlines = stage.plane([&](std::uint32_t x, std::uint32_t) {
                const auto leaves = on_sleeve(x) != on_sleeve(x + 1U) || (x > 0U && on_sleeve(x) != on_sleeve(x - 1U));
                return std::array{leaves && on_sleeve(x) ? 1.0F : 0.0F, leaves && !on_sleeve(x) ? 1.0F : 0.0F, 0.0F, 0.0F};
            });
            const auto motion = stage.plane([&](std::uint32_t x, std::uint32_t) { return std::array{on_sleeve(x) ? -static_cast<float>(step) : 0.0F, 0.0F, 0.0F, 0.0F}; });
            return stage.picture(imaging_stripes_plan,
                four_pixels_apart,
                imaging_stripes_role_stripes,
                {{.role = guide(imaging_guide_form), .object = form}, {.role = guide(imaging_guide_outlines), .object = outlines}, {.role = guide(imaging_guide_motion), .object = motion}});
        }) | std::ranges::to<std::vector>();
        const auto& last = frames.back();
        CHECK(misses([&](std::uint32_t x, std::uint32_t y) {
            const auto& before = at(frames.front(), x, y);
            const auto& after = at(last, x < low ? x : std::min(x + moved, side - 1U), y);
            return x >= low + width || (std::abs(before[0] - after[0]) < 0.1F && std::abs(before[1] - after[1]) < 0.1F);
        }) == 0);
        CHECK(misses([&](std::uint32_t x, std::uint32_t y) {
            return x + 1U >= low + moved || y + 1U == side || std::abs(apart(at(last, x, y)[0], at(last, x + 1U, y)[0]) - rate * std::sin(1.4F)) < 0.05F;
        }) == 0);
    }
}

TEST_CASE("Rows on a cloth that comes closer are laid anew before they stray past their slack", "[gpu][analysis]") {
    constexpr auto growth = 1.04F;
    @autoreleasepool {
        Operation_stage stage{side, side};
        stage.stream.reset(graphics_stream_create());
        const auto form = stage.plane([](std::uint32_t, std::uint32_t) static { return running(0.0F); });
        const auto motion = stage.plane([](std::uint32_t x, std::uint32_t y) static {
            return std::array{(static_cast<float>(x) - middle) * (1.0F / growth - 1.0F), (static_cast<float>(y) - middle) * (1.0F / growth - 1.0F), 0.0F, 0.0F};
        });
        std::ranges::for_each(std::views::indices(24U), [&](std::uint32_t frame) {
            const auto rows = stage.picture(
                imaging_stripes_plan, four_pixels_apart, imaging_stripes_role_stripes, {{.role = guide(imaging_guide_form), .object = form}, {.role = guide(imaging_guide_motion), .object = motion}});
            auto rises =
                std::views::indices(side * (side - 1U)) | std::views::transform([&](std::uint32_t place) { return apart(rows[place][0], rows[place + side][0]); }) | std::ranges::to<std::vector>();
            const auto half = std::ranges::next(rises.begin(), std::ranges::ssize(rises) / 2);
            std::ranges::nth_element(rises, half);
            CAPTURE(frame, *half);
            CHECK(*half > rate * (1.0F - four_pixels_apart.course.slack));
            CHECK(*half < rate * 1.1F);
        });
    }
}

}
