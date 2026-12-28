#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <vector>

#include "scene.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/viewport/marks.h"
#include "graphics/viewport/plans.h"
#include "graphics/viewport/textures.h"
#include "graphics/viewport/view.h"
}

namespace viewport {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

auto laid(viewport_texture_map map, float turn, std::array<float, 4> normal, const std::vector<std::array<float, 4>>& picture, double tiles = 0) -> std::vector<std::array<float, 4>> {
    const Scene scene;
    const auto columns = static_cast<std::uint32_t>(std::min<std::size_t>(picture.size(), 2UZ));
    const auto rows = static_cast<std::uint32_t>(picture.size()) / columns;
    const double half = 1.6;
    const viewport_texturing texturing{
        .texture = {.camera = scene.camera(), .tile = 3.2F, .turn = turn, .sharpness = 4, .blend = 2, .relief = 1, .material = viewport_every_surface, .map = map},
        .sheet = {.origin = {-half - (tiles * double{3.2F}), -half, -10}, .across = {1, 0, 0}, .up = {0, 1, 0}},
        .columns = columns,
        .rows = rows
    };
    const auto stored = scene.stage.plane({.width = columns, .height = rows}, [&](std::uint32_t column, std::uint32_t row) { return picture[(row * columns) + column]; });
    return scene.stage.picture(
        viewport_texture_plan, texturing, viewport_texture_role_result, {scene.flat(), scene.even(viewport_surface_role_normals, normal), {.role = viewport_texture_role_picture, .object = stored}});
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A picture on a wall stands upright, its left edge at the left of who looks at it, a million repeats from where it starts as well", "[gpu]") {
    const auto tiles = GENERATE(0.0, 0x1p20);
    CAPTURE(tiles);
    const std::vector<std::array<float, 4>> picture{{1, 0, 0, 1}, {0, 1, 0, 1}, {0, 0, 1, 1}, {1, 1, 1, 1}};
    const auto shown = laid(viewport_texture_map_color, 0, {0, 0, 1, 0}, picture, tiles);
    const std::array corners{shown[(8U * 32U) + 8U], shown[(8U * 32U) + 24U], shown[(24U * 32U) + 8U], shown[(24U * 32U) + 24U]};
    std::ranges::for_each(std::views::indices(corners.size()), [&](std::size_t at) {
        CAPTURE(at);
        CHECK_THAT(corners[at], Catch::Matchers::RangeEquals(picture[at], test::Tolerance{.absolute = 0.1}));
    });
}

TEST_CASE("Relief leans to the right and the top of the picture on each plane it lies on, and turns with it", "[gpu]") {
    constexpr float quarter = std::numbers::pi_v<float> / 2;
    const auto [normal, stored, turn, expected] = GENERATE(table<std::array<float, 4>, std::array<float, 4>, float, std::array<float, 4>>({
        {{0, 0, 1, 0}, {0.6F, 0, 0.8F, 1}, 0.0F, {0.6F, 0, 0.8F, 1}},
        {{0, 0, 1, 0}, {0.6F, 0, 0.8F, 1}, quarter, {0, 0.6F, 0.8F, 1}},
        {{1, 0, 0, 0}, {0.6F, 0, 0.8F, 1}, 0.0F, {0.8F, 0, -0.6F, 1}},
        {{0, 1, 0, 0}, {0, 0.6F, 0.8F, 1}, 0.0F, {0, 0.8F, -0.6F, 1}},
    }));
    CAPTURE(normal, stored, turn);
    CHECK_THAT(laid(viewport_texture_map_signed_normal, turn, normal, {stored}).front(), Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = 2e-3}));
}

}
