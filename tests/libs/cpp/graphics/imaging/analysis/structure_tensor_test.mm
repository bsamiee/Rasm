#import <Metal/MTLTexture.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <initializer_list>
#include <limits>
#include <numbers>
#include <ranges>
#include <vector>

#include "graphics/imaging/analysis/structure_tensor.h"
#include "metal/operation.hpp"

namespace graphics::imaging {

namespace {

using test::metal::Operation_stage;
using test::metal::Supplied;

// --- [FIXTURES] ------------------------------------------------------------------------

using std::array<float, 4> = std::array<float, 4>;

constexpr std::uint32_t side = 128U;
constexpr auto middle = side / 2.0F - 0.5F;

auto place(std::uint32_t at) -> float { return static_cast<float>(at) - middle; }

auto measured(const Operation_stage& stage, std::initializer_list<Supplied> supplied) -> std::vector<std::array<float, 4>> {
    return stage.picture(imaging_structure_plan, imaging_structure{.deviation = 2.0F, .faint = 0.01F}, imaging_structure_role_form, supplied);
}

auto at(const std::vector<std::array<float, 4>>& form, std::uint32_t x, std::uint32_t y) -> const std::array<float, 4>& { return form[y * side + x]; }

auto coherence(const std::array<float, 4>& tensor) -> float { return std::hypot(tensor[2] - tensor[0], 2.0F * tensor[1]) / (tensor[0] + tensor[2]); }

auto off(const std::array<float, 4>& tensor, float angle) -> float {
    const auto found = 0.5F * std::atan2(-2.0F * tensor[1], tensor[2] - tensor[0]);
    const auto turn = (found - angle) / std::numbers::pi_v<float>;
    return std::numbers::pi_v<float> * std::abs(turn - std::rint(turn));
}

auto stroke(const Operation_stage& stage, float angle, float strength) -> id<MTLTexture> {
    const auto way = std::array{std::cos(angle), std::sin(angle)};
    return stage.plane([=](std::uint32_t x, std::uint32_t y) {
        const auto along = place(x) * way[0] + place(y) * way[1];
        const auto aside = place(y) * way[0] - place(x) * way[1];
        const auto drawn = std::abs(along) < 10.0F && std::abs(aside) < 2.5F;
        return drawn ? std::array<float, 4>{strength * way[0], strength * way[1], 0.0F, 0.0F} : std::array<float, 4>{};
    });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("One drawn stroke gives its direction to an empty picture, less surely with distance", "[gpu][analysis]") {
    constexpr auto angle = 0.5F;
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto form = measured(stage, {{.role = imaging_structure_role_strokes, .object = stroke(stage, angle, 0.1F)}});
        CHECK(std::ranges::count_if(form, [](const std::array<float, 4>& tensor) static { return !(off(tensor, angle) < 0.02F); }) == 0);
        CHECK(coherence(at(form, 64U, 64U)) > 0.9F);
        CHECK(coherence(at(form, 64U, 90U)) > coherence(at(form, 2U, 2U)));
    }
}

TEST_CASE("A faint stroke leads where it lies and leaves the rest to the picture", "[gpu][analysis]") {
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto ramp = stage.plane([](std::uint32_t, std::uint32_t y) static { return std::array<float, 4>{0.05F * static_cast<float>(y), 0.0F, 0.0F, 1.0F}; });
        const auto form =
            measured(stage, {{.role = imaging_structure_role_strokes, .object = stroke(stage, std::numbers::pi_v<float> / 2.0F, 0.05F)}, {.role = imaging_structure_role_picture, .object = ramp}});
        CHECK(off(at(form, 64U, 64U), std::numbers::pi_v<float> / 2.0F) < 0.05F);
        CHECK(off(at(form, 4U, 64U), 0.0F) < 0.05F);
        CHECK(off(at(form, 120U, 10U), 0.0F) < 0.05F);
    }
}

TEST_CASE("A broken pixel leaves every direction around it whole", "[gpu][analysis]") {
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto broken = stage.plane([](std::uint32_t x, std::uint32_t y) static {
            const auto light = x == 40U && y == 40U ? std::numeric_limits<float>::infinity() : x == 90U && y == 30U ? std::numeric_limits<float>::quiet_NaN() : 0.05F * static_cast<float>(x);
            return std::array<float, 4>{light, light, light, 1.0F};
        });
        const auto form = measured(stage, {{.role = imaging_structure_role_picture, .object = broken}});
        CHECK(std::ranges::count_if(form, [](const std::array<float, 4>& tensor) static { return !(off(tensor, std::numbers::pi_v<float> / 2.0F) < 0.05F); }) == 0);
    }
}

TEST_CASE("Directions run along a cylinder seen as positions, beside a hole in it as well", "[gpu][analysis]") {
    constexpr auto angle = 0.7F;
    constexpr auto radius = 120.0F;
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto shown = [](std::uint32_t x, std::uint32_t y) static { return x < 50U || x > 60U || y < 50U || y > 60U; };
        const auto positions = stage.plane([&](std::uint32_t x, std::uint32_t y) {
            const auto aside = place(y) * std::cos(angle) - place(x) * std::sin(angle);
            return shown(x, y) ? std::array<float, 4>{0.001F * place(x), 0.001F * place(y), 0.001F * std::sqrt(radius * radius - aside * aside), 1.0F} : std::array<float, 4>{};
        });
        const auto form = measured(stage, {{.role = imaging_structure_role_positions, .object = positions}});
        CHECK(std::ranges::count_if(std::views::indices(side * side), [&](std::uint32_t pixel) { return shown(pixel % side, pixel / side) && !(off(form[pixel], angle) < 0.05F); }) == 0);
    }
}

TEST_CASE("An outline keeps the directions of two surfaces apart and adds none of its own", "[gpu][analysis]") {
    constexpr auto edge = side / 2U;
    constexpr std::array angles{0.35F, 1.9F};
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto cloth = stage.plane([&](std::uint32_t x, std::uint32_t y) {
            const auto angle = angles[x < edge ? 0U : 1U];
            const auto aside = place(y) * std::cos(angle) - place(x) * std::sin(angle);
            const auto light = (x < edge ? 0.2F : 0.8F) + 0.1F * std::sin(0.8F * aside);
            return std::array<float, 4>{light, light, light, 1.0F};
        });
        const auto outlines = stage.plane([](std::uint32_t x, std::uint32_t) static { return std::array<float, 4>{x + 1U == edge ? 1.0F : 0.0F, x == edge ? 1.0F : 0.0F, 0.0F, 0.0F}; });
        const auto form = measured(stage, {{.role = imaging_structure_role_picture, .object = cloth}, {.role = imaging_structure_role_outlines, .object = outlines}});
        CHECK(std::ranges::count_if(std::views::indices(side * side), [&](std::uint32_t pixel) { return !(off(form[pixel], angles[pixel % side < edge ? 0U : 1U]) < 0.1F); }) == 0);
    }
}

}
