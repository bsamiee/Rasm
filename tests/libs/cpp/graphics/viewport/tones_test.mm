#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <initializer_list>
#include <limits>
#include <vector>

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

namespace viewport {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr viewport_relief edge{.pixel = 1, .edge = 2, .reach = std::numeric_limits<float>::infinity(), .near_radius = 1, .far_radius = 1};

auto relieved(const Scene& scene, viewport_relief relief, const test::metal::Supplied& surface, shading_camera_projection kind = shading_camera_projection_orthographic)
    -> std::vector<std::array<float, 4>> {
    relief.camera = scene.camera(kind);
    return scene.stage.picture(viewport_relief_plan, relief, viewport_relief_role_picture, {surface, scene.even(viewport_relief_role_color, {0.5F, 0.5F, 0.5F, 1})});
}

auto toned(const Scene& scene, viewport_tone_axis across, viewport_tone_axis down, std::initializer_list<test::metal::Supplied> supplied, const std::vector<packed_float4>& colors = {})
    -> std::array<float, 4> {
    const viewport_toning toning{
        .table = {.camera = scene.camera(), .across = across, .down = down, .light = {.x = 0, .y = 0, .z = 1}, .material = 1, .shininess = 1, .colors = static_cast<std::uint32_t>(colors.size())},
        .colors = colors.data()
    };
    return scene.stage.picture(viewport_tone_plan, toning, viewport_tone_role_picture, supplied).front();
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A table is read by the lean of the normal, and its first and last colors belong to the ends of the range", "[gpu]") {
    const auto [normal, expected] = GENERATE(table<std::array<float, 4>, std::array<float, 4>>({{{0.6F, 0, 0.8F, 0}, {0.8F, 0.5F, 0, 1}}, {{0, 0.6F, 0.8F, 0}, {0.5F, 0.2F, 0, 1}}}));
    CAPTURE(normal);
    const Scene scene{.side = 4U};
    const auto corners = scene.stage.plane({.width = 2U, .height = 2U}, [](std::uint32_t x, std::uint32_t y) static { return std::array{static_cast<float>(x), static_cast<float>(y), 0.0F, 1.0F}; });
    const auto actual = toned(scene,
        {.tone = viewport_tone_right, .range = {-1, 1}},
        {.tone = viewport_tone_up, .range = {1, -1}},
        {scene.flat(), scene.even(viewport_surface_role_normals, normal), {.role = viewport_tone_role_table, .object = corners}});
    CHECK_THAT(actual, Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = 0.01}));
}

TEST_CASE("A surface shows the color of its material times that of its scan, under the color of the object, and dims as it turns from the eye", "[gpu]") {
    const Scene scene{.side = 4U};
    const std::vector<packed_float4> colors{{1, 0, 0, 1}, {0.2F, 0.4F, 0.8F, 1}};
    const auto second = scene.named([](float, float) static { return viewport_identity{.object = 9, .material = 1}; });
    const auto leaning = scene.even(viewport_surface_role_normals, {0.6F, 0, 0.8F, 0});
    const auto tint = scene.even(viewport_tone_role_tint, {0.5F, 1, 0.25F, 1});
    const auto object = scene.even(viewport_tone_role_color, {0.5F, 0, 0, 0.5F});
    constexpr viewport_tone_axis facing{.tone = viewport_tone_facing, .range = {0, 1}};
    constexpr test::Tolerance close{.absolute = 1e-4};
    CHECK_THAT(toned(scene, facing, facing, {scene.flat(), leaning, second}, colors), Catch::Matchers::RangeEquals(std::array{0.16F, 0.32F, 0.64F, 1.0F}, close));
    CHECK_THAT(toned(scene, facing, facing, {scene.flat(), leaning, second, tint}, colors), Catch::Matchers::RangeEquals(std::array{0.08F, 0.32F, 0.16F, 1.0F}, close));
    CHECK_THAT(toned(scene, facing, facing, {scene.flat(), leaning, second, tint, object}, colors), Catch::Matchers::RangeEquals(std::array{0.44F, 0.16F, 0.08F, 1.0F}, close));
}

TEST_CASE("Light drawn from another place lands on the surface it lit and leaves every other one as it was", "[gpu]") {
    constexpr auto shift = 0.4F;
    constexpr auto kept = 0.9F;
    const Scene scene;
    const auto half = [](float edge) { return [edge](float x, float) { return viewport_identity{.object = x < edge ? 1U : 2U}; }; };
    auto light = scene.camera();
    light.camera.view_to_world.rows[3].x = shift;
    const viewport_lighting lighting{.camera = scene.camera(), .light = light, .gain = 2, .tolerance = 0.01F};
    const auto shown = scene.named(half(0.8F));
    const auto actual = scene.stage.picture(viewport_lit_plan,
        lighting,
        viewport_lit_role_picture,
        {scene.placed([](float x, float) static { return x < 0.4F ? -10.0F : -12.0F; }),
            shown,
            scene.plane(viewport_lit_role_light, [=](float x, float y) { return std::array{x + shift + 2, y + 2, 0.0F, 1.0F}; }),
            scene.even(viewport_lit_role_light_depths, {10, 0, 0, 0}),
            {.role = viewport_lit_role_light_identities, .object = scene.named(half(-0.8F - shift)).object},
            scene.even(viewport_lit_role_scene, {kept, kept, kept, 1})});
    const auto at = [&](std::uint32_t column) { return actual[(16U * scene.side) + column][0]; };
    CHECK_THAT(at(6U), Catch::Matchers::WithinAbs(2 * (scene.x(6U) + 2), 1e-3));
    CHECK_THAT(at(2U), Catch::Matchers::WithinAbs(kept, 1e-3));
    CHECK_THAT(at(12U), Catch::Matchers::WithinAbs(kept, 1e-3));
    CHECK_THAT(at(22U), Catch::Matchers::WithinAbs(kept, 1e-3));
    CHECK_THAT(at(30U), Catch::Matchers::WithinAbs(kept, 1e-3));
}

TEST_CASE("Relief brightens a ridge, darkens a crease and leaves a slope alone", "[gpu]") {
    const auto [fold, slope] = GENERATE(table<float, float>({{-1, 0}, {1, 0}, {0, 0.8F}}));
    CAPTURE(fold, slope);
    const Scene scene;
    const viewport_relief relief{.pixel = 1, .ridge = 1, .valley = 1, .reach = 1, .near_radius = 2, .far_radius = 2};
    const auto actual = relieved(scene, relief, scene.placed([=](float x, float y) { return (fold * std::abs(x)) + (slope * y) - 10; }));
    const auto middle = actual[(16U * scene.side) + 16U][0];
    CHECK((fold < 0 ? middle > 0.6F : fold > 0 ? middle < 0.4F : std::abs(middle - 0.5F) < 1e-3F));
    CHECK_THAT(actual[(16U * scene.side) + 6U][0], Catch::Matchers::WithinAbs(0.5, 1e-3));
}

TEST_CASE("An edge loses its stops behind a neighbor at half its distance, or in a parallel view the height of the picture in front", "[gpu]") {
    const auto [near, far, kind] = GENERATE(table<float, float, shading_camera_projection>(
        {{10, 20, shading_camera_projection_rectilinear}, {10, 13.2F, shading_camera_projection_orthographic}, {1000, 1003.2F, shading_camera_projection_orthographic}}));
    CAPTURE(near, far, kind);
    const Scene scene;
    const auto actual = relieved(scene, edge, scene.placed([=](float x, float) { return x < 0 ? -near : -far; }), kind);
    CHECK_THAT(actual[(16U * scene.side) + 16U][0], Catch::Matchers::WithinAbs(0.5 * std::exp2(-2 * 3.0 / 8), 1e-3));
    CHECK_THAT(actual[(16U * scene.side) + 15U][0], Catch::Matchers::WithinAbs(0.5, 1e-4));
}

TEST_CASE("An edge leaves a floor seen at a glancing angle as it was", "[gpu]") {
    const Scene scene;
    scene.each_pixel(relieved(scene, edge, scene.placed([](float, float y) static { return (-8 * y) - 100; })), [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& texel) {
        const bool inside = std::min(x, y) > 0U && std::max(x, y) < scene.side - 1U;
        CAPTURE(x, y);
        CHECK((!inside || std::abs(texel[0] - 0.5F) < 1e-3F));
    });
}

}
