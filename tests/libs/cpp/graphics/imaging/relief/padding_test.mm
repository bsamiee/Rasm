#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/relief/padding.h"
}

namespace imaging {

using test::metal::Supplied;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

struct Facing {
    double angle;
    double length;
    double name;
    double nearest;

    auto lanes(double column) const -> std::array<double, 12> {
        const double across = length * std::cos(angle);
        const double down = length * std::sin(angle);
        const double twice = 2.0 * angle;
        return {across, down, length, column, 0.5 + 0.5 * across, 0.5 - 0.5 * down, length * std::cos(twice), length * std::sin(twice), std::remainder(-angle, std::numbers::pi), name, nearest, 0.0};
    }
};

struct Continued {
    imaging_continuation row;
    Facing facing;
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Values go on past a chart as its surface does, in this tile or the next, turned, mirrored and joined over the seam, and elsewhere from the nearest texel", "[gpu][relief]") {
    constexpr auto width = 9U;
    constexpr auto height = 2U;
    constexpr double quarter = std::numbers::pi / 2.0;
    constexpr double left = std::numbers::pi / 6.0;
    constexpr double right = 2.0 * quarter - left;
    constexpr double blank = 1000.0;
    constexpr float nowhere = std::numeric_limits<float>::max();
    constexpr packed_float2 corner{16.0F, 8.0F};
    const bool leaves = GENERATE(false, true);
    const packed_float2 beyond{leaves ? corner.x - 32.0F : corner.x, corner.y};
    const test::metal::Operation_stage stage{width, height};

    // --- [PLANES]

    const auto coverage = [](std::uint32_t x) static { return x < 2U || x == 4U || x == 5U ? 1.0F : x == 6U ? 0.25F : 0.0F; };
    const auto held = [&](std::uint32_t x, std::uint32_t y, bool far) {
        return Facing{.angle = x < 2U ? left : right, .length = 0.2 + 0.1 * x + 0.05 * y + (far ? 0.4 : 0.0), .name = x + (far ? 10.0 : 0.0), .nearest = 1.0 * x};
    };
    const auto mask = stage.plane([&](std::uint32_t x, std::uint32_t) { return std::array{0.0F, coverage(x), 0.0F, 0.0F}; });
    const auto planes = [&](std::uint32_t first, bool far) {
        return std::views::indices(3U) | std::views::transform([&](std::uint32_t plane) {
            const auto drawn = stage.plane([&](std::uint32_t x, std::uint32_t y) {
                const auto lane = [&, stored = held(x, y, far).lanes(x)](std::uint32_t index) { return static_cast<float>(coverage(x) > 0.0F || index == 3U ? stored[index] : blank); };
                return std::array{lane(4U * plane), lane(4U * plane + 1U), lane(4U * plane + 2U), lane(4U * plane + 3U)};
            });
            return Supplied{.role = first + plane, .object = drawn};
        }) | std::ranges::to<std::vector>();
    };

    // --- [REQUEST]

    const auto row = [&](std::uint32_t x, std::uint32_t y, packed_float2 texel, packed_float2 across, packed_float2 down) {
        return imaging_continuation{
            .at = {static_cast<std::uint32_t>(corner.x) + x, static_cast<std::uint32_t>(corner.y) + y}, .texel = {beyond.x + texel.x, beyond.y + texel.y}, .right = across, .down = down
        };
    };
    const auto length = [&](std::uint32_t x, std::uint32_t y) { return held(x, y, leaves).length; };
    const auto name = [&](std::uint32_t x) { return held(x, 0U, leaves).name; };
    const std::array continued{
        Continued{row(2U, 0U, {0.75F, 0.5F}, {0.0F, 1.0F}, {-1.0F, 0.0F}), {left - quarter, std::lerp(length(0U, 0U), length(1U, 0U), 0.25), name(0U), 1.0}},
        Continued{row(3U, 1U, {0.1F, 1.5F}, {-2.0F, 0.0F}, {0.0F, 2.0F}), {2.0 * quarter - left, std::lerp(length(0U, 1U), held(4U, 1U, false).length, 0.4), name(0U), 4.0}},
        Continued{row(3U, 0U, {1.5F, 0.5F}, {0.0F, 1.0F}, {1.0F, 0.0F}), {quarter - left, length(1U, 0U), name(1U), 4.0}},
        Continued{row(6U, 0U, {1.5F, 0.5F}, {0.0F, -1.0F}, {1.0F, 0.0F}), {left + quarter, length(1U, 0U), name(1U), 6.0}},
        Continued{row(2U, 1U, {nowhere, nowhere}, {1.0F, 0.0F}, {0.0F, 1.0F}), held(1U, 1U, false)}
    };
    imaging_padding asked{.channel = 1U, .reach = 1U, .continuations = continued.size(), .corner = row(0U, 0U, {}, {}, {}).at, .beyond = beyond};
    const std::span lanes{asked.lanes};
    std::ranges::fill(lanes.first(2U), imaging_carried_lane{.turn = imaging_turn_vector_down, .lanes = {0U, 1U}, .scale = 1.0F});
    std::ranges::fill(lanes.subspan(4U, 2U), imaging_carried_lane{.turn = imaging_turn_vector_up, .lanes = {0U, 1U}, .scale = 0.5F, .bias = 0.5F});
    std::ranges::fill(lanes.subspan(6U, 2U), imaging_carried_lane{.turn = imaging_turn_moment, .lanes = {2U, 3U}, .scale = 1.0F});
    lanes[3] = {.turn = imaging_turn_kept};
    lanes[8] = {.turn = imaging_turn_axis, .scale = 1.0F};
    lanes[9] = {.turn = imaging_turn_name};
    lanes[10] = {.turn = imaging_turn_vector_down, .lanes = {4U, 2U}, .scale = 1.0F};
    auto given = planes(imaging_padding_role_planes, false);
    given.push_back({.role = imaging_padding_role_mask, .object = mask});
    given.push_back({.role = imaging_padding_role_continuations, .object = stage.buffer(continued | std::views::transform(&Continued::row) | std::ranges::to<std::vector>())});
    given.append_range(planes(imaging_padding_role_far_planes, true) | std::views::take(leaves ? 3 : 0));
    given.append_range(std::views::repeat(Supplied{.role = imaging_padding_role_far_mask, .object = mask}, leaves ? 1 : 0));
    const std::array padded{stage.plane(stage.size), stage.plane(stage.size), stage.plane(stage.size)};
    stage.run(imaging_padding_plan,
        asked,
        std::array{
            Supplied{.role = imaging_padding_role_padded, .object = padded[0]},
            Supplied{.role = imaging_padding_role_padded + 1U, .object = padded[1]},
            Supplied{.role = imaging_padding_role_padded + 2U, .object = padded[2]}
        },
        given);

    // --- [EXPECTATIONS]

    const auto expected = [&](std::uint32_t x, std::uint32_t y, std::uint32_t lane) {
        const auto at = row(x, y, {}, {}, {}).at;
        const auto found = std::ranges::find_if(continued, [&](const Continued& next) { return next.row.at.x == at.x && next.row.at.y == at.y; });
        const auto own = held(x == 7U ? 6U : x, y, false).lanes(x)[lane];
        const auto carried = found != continued.end() ? found->facing.lanes(x)[lane] : own;
        const bool blended = x == 6U && lane != 8U && lane != 9U;
        return x == 8U && lane != 3U ? blank : blended ? std::lerp(carried, own, 0.25) : carried;
    };
    std::ranges::for_each(std::views::indices(3U), [&](std::uint32_t plane) {
        const auto texels = stage.texels<std::array<float, 4>>(padded[plane]);
        std::ranges::for_each(std::views::indices(width * height), [&](std::uint32_t at) {
            const auto x = at % width;
            const auto y = at / width;
            CAPTURE(leaves, plane, x, y);
            const auto wanted = std::views::indices(4U) | std::views::transform([&](std::uint32_t lane) { return expected(x, y, 4U * plane + lane); });
            CHECK_THAT(texels[at], Catch::Matchers::RangeEquals(wanted, test::Tolerance{1e-4}));
        });
    });
}

}
