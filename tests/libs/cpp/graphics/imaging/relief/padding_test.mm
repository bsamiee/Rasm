#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>

#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/relief/padding.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Planes go on past a chart into the next tile, a further run into their own, and elsewhere from the nearest texel", "[gpu][relief]") {
    constexpr std::uint32_t width = 8U;
    constexpr std::uint32_t height = 2U;
    constexpr std::uint32_t chart = 4U;
    constexpr test::Tolerance close{.absolute = 1.0e-5};
    constexpr metal_grid_origin corner{.x = 16U, .y = 8U};
    const test::metal::Operation_stage stage{width, height};
    const auto held = [](std::uint32_t x, std::uint32_t) static {
        const auto place = static_cast<float>(x);
        return x < chart ? std::array{1.0F, 0.0F, 10.0F + place, place} : std::array{9.0F, 9.0F, 9.0F, place};
    };
    const auto mask = stage.plane([](std::uint32_t x, std::uint32_t) static { return std::array{0.0F, x < chart ? 1.0F : 0.0F, 0.0F, 0.0F}; });
    const auto far_mask = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{0.0F, 1.0F, 0.0F, 0.0F}; });
    const auto far_plane = stage.plane([](std::uint32_t x, std::uint32_t) static { return std::array{0.0F, 2.0F, 50.0F + static_cast<float>(x), -1.0F}; });

    // --- [REQUEST]

    const auto from_corner = [](float x, float y) static { return packed_float2{.x = static_cast<float>(corner.x) + x, .y = static_cast<float>(corner.y) + y}; };
    const std::array rows{
        imaging_continuation{.at = {.x = corner.x + 5U, .y = corner.y}, .texel = from_corner(static_cast<float>(width) + 1.5F, 0.5F), .right = {.x = 0.0F, .y = 1.0F}, .down = {.x = -1.0F, .y = 0.0F}},
        imaging_continuation{.at = {.x = corner.x + 4U, .y = corner.y + 1U}, .texel = from_corner(1.5F, 1.5F), .right = {.x = 1.0F, .y = 0.0F}, .down = {.x = 0.0F, .y = 1.0F}}
    };
    imaging_padding padding{.channel = 1U, .reach = 2U, .continuations = rows.size(), .corner = corner, .beyond = from_corner(static_cast<float>(width), 0.0F)};
    std::ranges::fill(std::span{padding.lanes}.first(2U), imaging_carried_lane{.turn = imaging_turn_vector_down, .lanes = {0U, 1U}, .scale = 1.0F});
    padding.lanes[3] = {.turn = imaging_turn_kept};
    const auto continuations = stage.buffer(rows);
    const auto next = stage.picture(imaging_padding_plan,
        padding,
        imaging_padding_role_padded,
        {{.role = imaging_padding_role_mask, .object = mask},
            {.role = imaging_padding_role_planes, .object = stage.plane(held)},
            {.role = imaging_padding_role_continuations, .object = continuations},
            {.role = imaging_padding_role_far_mask, .object = far_mask},
            {.role = imaging_padding_role_far_planes, .object = far_plane}});
    padding.reach = 0U;
    const auto own = stage.picture(imaging_padding_plan,
        padding,
        imaging_padding_role_padded,
        {{.role = imaging_padding_role_mask, .object = mask},
            {.role = imaging_padding_role_planes, .object = stage.plane([&](std::uint32_t x, std::uint32_t y) { return next[(y * width) + x]; })},
            {.role = imaging_padding_role_continuations, .object = continuations}});

    // --- [EXPECTATIONS]

    const auto expected = [&](std::uint32_t x, std::uint32_t y, bool returned) -> std::array<float, 4> {
        const auto place = static_cast<float>(x);
        const bool reached = x >= chart && x < chart + 2U;
        return x == 5U && y == 0U               ? std::array{2.0F, 0.0F, 51.0F, place}
               : returned && x == 4U && y == 1U ? std::array{1.0F, 0.0F, 11.0F, place}
               : reached                        ? std::array{1.0F, 0.0F, 13.0F, place}
                                                : held(x, y);
    };
    std::ranges::for_each(std::views::cartesian_product(std::views::indices(height), std::views::indices(width), std::views::indices(4UZ)), [&](const auto& at) {
        const auto [y, x, lane] = at;
        const auto texel = (y * width) + x;
        CAPTURE(x, y, lane, next[texel][lane], own[texel][lane]);
        CHECK(close(next[texel][lane], expected(x, y, false)[lane]));
        CHECK(close(own[texel][lane], expected(x, y, true)[lane]));
    });
}

}
