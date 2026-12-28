#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <cmath>
#include <cstdint>
#include <initializer_list>
#include <limits>
#include <vector>

#include "metal/image.hpp"
#include "metal/operation.hpp"
#include "scene.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/shading/camera.h"
#include "graphics/shading/primitives.h"
#include "graphics/viewport/plans.h"
#include "graphics/viewport/tones.h"
#include "graphics/viewport/view.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr NSUInteger side = 32U;
constexpr viewport_relief edge{.camera = {}, .pixel = 1, .ridge = 0, .valley = 0, .edge = 2, .reach = std::numeric_limits<float>::infinity(), .near_radius = 1, .far_radius = 1, .far_share = 0};

auto relieved(const Scene& scene, viewport_relief relief, const test::metal::Supplied& surface, bool perspective = false) -> std::vector<std::array<float, 4>> {
    relief.camera = scene.camera();
    relief.camera.depth.reciprocal = perspective ? 1U : 0U;
    relief.camera.camera.lens.kind = perspective ? shading_camera_projection_rectilinear : shading_camera_projection_orthographic;
    return scene.stage.picture(viewport_relief_plan, relief, viewport_relief_role_picture, {surface, scene.even(viewport_relief_role_color, {0.5F, 0.5F, 0.5F, 1})});
}

auto toned(const Scene& scene, viewport_tone_table table, std::initializer_list<test::metal::Supplied> supplied, const std::vector<packed_float4>& colors = {}) -> std::array<float, 4> {
    table.camera = scene.camera();
    table.colors = static_cast<std::uint32_t>(colors.size());
    return scene.stage.picture(viewport_tone_plan, viewport_toning{.table = table, .colors = colors.data()}, viewport_tone_role_picture, supplied).front();
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A table is read by the lean of the normal, and its first and last colors belong to the ends of the range", "[gpu]") {
    with_image(4, 4, [](const Image& image) static {
        const Scene scene{.image = image};
        const std::array<std::array<float, 4>, 4> corners{{{0, 0, 0, 1}, {1, 0, 0, 1}, {0, 1, 0, 1}, {1, 1, 0, 1}}};
        const viewport_tone_table settings{
            .camera = {},
            .across = {.tone = viewport_tone_right, .range = {-1, 1}},
            .down = {.tone = viewport_tone_up, .range = {1, -1}},
            .light = {.x = 0, .y = 0, .z = 1},
            .material = 1,
            .shininess = 1
        };
        const test::metal::Supplied table{.role = viewport_tone_role_table, .object = image.plane(corners, 2)};
        const auto leaning = [&](std::array<float, 4> normal) { return toned(scene, settings, {scene.flat(), scene.even(viewport_surface_role_normals, normal), table}); };
        const auto right = leaning({0.6F, 0, 0.8F, 0});
        const auto top = leaning({0, 0.6F, 0.8F, 0});
        CHECK_THAT(right[0], Catch::Matchers::WithinAbs(0.8, 0.01));
        CHECK_THAT(right[1], Catch::Matchers::WithinAbs(0.5, 0.01));
        CHECK_THAT(top[0], Catch::Matchers::WithinAbs(0.5, 0.01));
        CHECK_THAT(top[1], Catch::Matchers::WithinAbs(0.2, 0.01));
    });
}

TEST_CASE("Without a table a surface shows the color of its material, dimmed as it turns from the eye", "[gpu]") {
    with_image(4, 4, [](const Image& image) static {
        const Scene scene{.image = image};
        const auto second = scene.named([](NSUInteger, NSUInteger) static { return viewport_identity{.object = 9, .material = 1, .cut = 0}; });
        const std::vector<packed_float4> colors{{1, 0, 0, 1}, {0.2F, 0.4F, 0.8F, 0.5F}};
        const auto shown = [&](packed_float2 range) {
            const viewport_tone_table settings{
                .camera = {},
                .across = {.tone = viewport_tone_facing, .range = range},
                .down = {.tone = viewport_tone_facing, .range = range},
                .light = {.x = 0, .y = 0, .z = 1},
                .material = 1,
                .shininess = 1
            };
            return toned(scene, settings, {scene.flat(), scene.even(viewport_surface_role_normals, {0.6F, 0, 0.8F, 0}), second}, colors);
        };
        CHECK_THAT(shown({-1, -1}), Catch::Matchers::RangeEquals(std::array{0.1F, 0.2F, 0.4F, 0.5F}, test::Tolerance{.absolute = 1e-4}));
        CHECK_THAT(shown({0, 1}), Catch::Matchers::RangeEquals(std::array{0.08F, 0.16F, 0.32F, 0.5F}, test::Tolerance{.absolute = 1e-4}));
    });
}

TEST_CASE("The color of a scan multiplies that of the material, and the color of the object lies over both", "[gpu]") {
    with_image(4, 4, [](const Image& image) static {
        const Scene scene{.image = image};
        const viewport_tone_table settings{
            .camera = {},
            .across = {.tone = viewport_tone_facing, .range = {-1, -1}},
            .down = {.tone = viewport_tone_facing, .range = {-1, -1}},
            .light = {.x = 0, .y = 0, .z = 1},
            .material = 1,
            .shininess = 1
        };
        const auto tint = scene.even(viewport_tone_role_tint, {0.5F, 1, 0.25F, 1});
        const auto object = scene.even(viewport_tone_role_color, {0.5F, 0, 0, 0.5F});
        const auto facing = scene.even(viewport_surface_role_normals, {0, 0, 1, 0});
        const std::vector<packed_float4> colors{{0.2F, 0.4F, 0.8F, 1}};
        CHECK_THAT(toned(scene, settings, {scene.flat(), facing, tint}, colors), Catch::Matchers::RangeEquals(std::array{0.1F, 0.4F, 0.2F, 1.0F}, test::Tolerance{.absolute = 1e-4}));
        CHECK_THAT(toned(scene, settings, {scene.flat(), facing, tint, object}, colors), Catch::Matchers::RangeEquals(std::array{0.55F, 0.2F, 0.1F, 1.0F}, test::Tolerance{.absolute = 1e-4}));
    });
}

TEST_CASE("Relief brightens a ridge, darkens a crease and leaves a slope alone, from positions or from depth", "[gpu]") {
    const auto [fold, slope] = GENERATE(table<float, float>({{-1, 0}, {1, 0}, {0, 0.8F}}));
    const auto stored = GENERATE(false, true);
    CAPTURE(fold, slope, stored);
    with_image(side, side, [=](const Image& image) {
        const Scene scene{.image = image};
        const auto height = [=](float x, float y) { return (fold * std::abs(x)) + (slope * y) - 10; };
        const viewport_relief relief{.camera = {}, .pixel = 1, .ridge = 1, .valley = 1, .edge = 0, .reach = 1, .near_radius = 2, .far_radius = 2, .far_share = 0};
        const auto actual = relieved(scene, relief, stored ? scene.seen(height) : scene.placed(height));
        const auto middle = actual[(side / 2 * side) + (side / 2)][0];
        const auto away = actual[(side / 2 * side) + 6][0];
        CHECK((fold < 0 ? middle > 0.6F : fold > 0 ? middle < 0.4F : std::abs(middle - 0.5F) < 1e-3F));
        CHECK_THAT(away, Catch::Matchers::WithinAbs(0.5, 1e-3));
    });
}

TEST_CASE("An edge loses its stops behind a neighbor at half its distance, or in a parallel view the height of the picture in front", "[gpu]") {
    const auto [near, far, perspective] = GENERATE(table<float, float, bool>({{10, 20, true}, {10, 13.2F, false}, {1000, 1003.2F, false}}));
    CAPTURE(near, far, perspective);
    with_image(side, side, [=](const Image& image) {
        const Scene scene{.image = image};
        const auto actual = relieved(scene, edge, scene.placed([=](float x, float) { return x < 0 ? -near : -far; }), perspective);
        const auto behind = actual[(side / 2 * side) + (side / 2)][0];
        const auto front = actual[(side / 2 * side) + (side / 2) - 1][0];
        CHECK_THAT(behind, Catch::Matchers::WithinAbs(0.5 * std::exp2(-2 * 3.0 / 8), 1e-3));
        CHECK_THAT(front, Catch::Matchers::WithinAbs(0.5, 1e-4));
    });
}

TEST_CASE("An edge leaves a floor seen at a glancing angle as it was", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        const Scene scene{.image = image};
        const auto actual = relieved(scene, edge, scene.placed([](float, float y) static { return (-8 * y) - 100; }));
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK((x == 0 || y == 0 || x == side - 1 || y == side - 1 || std::abs(texel[0] - 0.5F) < 1e-3F));
        });
    });
}

}
