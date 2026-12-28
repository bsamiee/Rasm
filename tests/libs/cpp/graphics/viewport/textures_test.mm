#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstdint>
#include <vector>

#include "metal/image.hpp"
#include "metal/operation.hpp"
#include "scene.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/shading/primitives.h"
#include "graphics/viewport/marks.h"
#include "graphics/viewport/plans.h"
#include "graphics/viewport/textures.h"
#include "graphics/viewport/view.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr NSUInteger side = 32U;
constexpr float half_width = 1.6F;

auto laid(const Scene& scene, viewport_texture_map map, float turn, std::array<float, 4> normal, const std::vector<std::array<float, 4>>& picture, double tiles = 0)
    -> std::vector<std::array<float, 4>> {
    const auto columns = static_cast<std::uint32_t>(std::min<std::size_t>(picture.size(), 2UZ));
    const viewport_texture texture{
        .camera = scene.camera(),
        .frame = {},
        .tile = 2 * half_width,
        .turn = turn,
        .sharpness = 4,
        .shifting = 0,
        .turning = 0,
        .blend = 2,
        .relief = 1,
        .material = viewport_every_surface,
        .map = map,
        .seed = 0
    };
    return scene.stage.picture(viewport_texture_plan,
        viewport_texturing{
            .texture = texture,
            .sheet = {.origin = {-double{half_width} - (tiles * double{texture.tile}), -double{half_width}, -10}, .across = {1, 0, 0}, .up = {0, 1, 0}},
            .scene = {},
            .columns = columns,
            .rows = static_cast<std::uint32_t>(picture.size()) / columns
        },
        viewport_texture_role_result,
        {scene.flat(), scene.even(viewport_surface_role_normals, normal), {.role = viewport_texture_role_picture, .object = scene.image.plane(picture, columns)}});
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A picture on a wall stands upright, its left edge at the left of who looks at it, a million repeats from where it starts as well", "[gpu]") {
    const auto tiles = GENERATE(0.0, 0x1p20);
    CAPTURE(tiles);
    with_image(side, side, [=](const Image& image) {
        const std::array<float, 4> red{1, 0, 0, 1};
        const std::array<float, 4> green{0, 1, 0, 1};
        const std::array<float, 4> blue{0, 0, 1, 1};
        const std::array<float, 4> white{1, 1, 1, 1};
        const auto shown = laid(Scene{.image = image}, viewport_texture_map_color, 0, {0, 0, 1, 0}, {red, green, blue, white}, tiles);
        const auto at = [&](NSUInteger x, NSUInteger y) { return shown[(y * side) + x]; };
        CHECK_THAT(at(8, 8), Catch::Matchers::RangeEquals(red, test::Tolerance{.absolute = 0.1}));
        CHECK_THAT(at(24, 8), Catch::Matchers::RangeEquals(green, test::Tolerance{.absolute = 0.1}));
        CHECK_THAT(at(8, 24), Catch::Matchers::RangeEquals(blue, test::Tolerance{.absolute = 0.1}));
        CHECK_THAT(at(24, 24), Catch::Matchers::RangeEquals(white, test::Tolerance{.absolute = 0.1}));
    });
}

TEST_CASE("Relief leans to the right and the top of the picture on each plane it lies on, and turns with it", "[gpu]") {
    constexpr float quarter = 1.5707964F;
    const auto [normal, stored, turn, expected] = GENERATE(table<std::array<float, 4>, std::array<float, 4>, float, std::array<float, 4>>({
        {{0, 0, 1, 0}, {0.6F, 0, 0.8F, 1}, 0.0F, {0.6F, 0, 0.8F, 1}},
        {{0, 0, 1, 0}, {0, 0.6F, 0.8F, 1}, 0.0F, {0, 0.6F, 0.8F, 1}},
        {{0, 0, 1, 0}, {0.6F, 0, 0.8F, 1}, quarter, {0, 0.6F, 0.8F, 1}},
        {{1, 0, 0, 0}, {0.6F, 0, 0.8F, 1}, 0.0F, {0.8F, 0, -0.6F, 1}},
        {{0, 1, 0, 0}, {0, 0.6F, 0.8F, 1}, 0.0F, {0, 0.8F, -0.6F, 1}},
    }));
    CAPTURE(normal, stored, turn);
    with_image(side, side, [&](const Image& image) {
        const auto shown = laid(Scene{.image = image}, viewport_texture_map_signed_normal, turn, normal, {stored});
        CHECK_THAT(shown[(side / 2 * side) + (side / 2)], Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = 2e-3}));
    });
}

}
