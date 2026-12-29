#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <initializer_list>
#include <limits>
#include <ranges>
#include <vector>

#include "metal/operation.hxx"
#include "scene.hxx"
#include "testing/tolerance.hxx"

extern "C" {
#include "graphics/shading/camera.h"
#include "graphics/shading/fields/strokes.h"
#include "graphics/viewport/marks.h"
#include "graphics/viewport/plans.h"
#include "graphics/viewport/view.h"
}

namespace graphics::viewport {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr float endless = std::numeric_limits<float>::infinity();
constexpr viewport_sheet page{.origin = {}, .across = {1, 0, 0}, .up = {0, 1, 0}};

auto laid(const Scene& scene, float unit, viewport_paper paper = viewport_paper_plane) -> viewport_marks {
    return {
        .camera = scene.camera(),
        .paper = paper,
        .pixel = 1,
        .unit = unit,
        .growth = 2,
        .steps = endless,
        .aspect = 0.2F,
        .weights = {.x = 1, .y = 0, .z = 0},
        .tone = {1, 0},
        .gamma = 1,
        .reach = endless,
        .seed = 3
    };
}

constexpr auto lines(shading_hatch_family family) -> viewport_mark { return {.family = family, .ink = {1, 1, 1, 1}, .material = viewport_every_surface, .cut = viewport_every_surface}; }

auto marked(
    const Scene& scene, viewport_marking marking, const std::vector<viewport_mark>& rows, std::initializer_list<test::metal::Supplied> supplied, const std::vector<viewport_sheet>& sheets = {page})
    -> std::vector<std::array<float, 4>> {
    marking.marks.count = static_cast<std::uint32_t>(rows.size());
    marking.rows = rows.data();
    marking.sheets = sheets.data();
    marking.sheet_count = static_cast<std::uint32_t>(sheets.size());
    return scene.stage.picture(viewport_mark_plan, marking, viewport_mark_role_picture, supplied);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A slope prints the same marks from its derived normal as from its stored normal, borders included", "[gpu]") {
    constexpr float across = 0.3F;
    constexpr float up = 0.6F;
    const Scene scene;
    const float length = std::hypot(across, up, 1.0F);
    const auto slope = scene.placed([](float x, float y) static { return (across * x) + (up * y) - 10; });
    auto marks = laid(scene, 0.5F, viewport_paper_model);
    marks.sharpness = 4;
    const std::vector rows{lines({.angle = 0.3F, .spacing = 1, .marks = {.width = 0.9F}, .dashes = 2, .lengths = {0, -1}})};
    const auto printed = [&](std::array<float, 4> normal) { return marked(scene, {.marks = marks}, rows, {slope, scene.even(viewport_surface_role_normals, normal)}); };
    const auto derived = marked(scene, {.marks = marks}, rows, {slope});
    const auto stored = printed({-across / length, -up / length, 1 / length, 0});
    const auto facing = printed({0, 0, 1, 0});
    const auto border = [&](std::uint32_t pixel) { return pixel % scene.side == scene.side - 1U || pixel / scene.side == scene.side - 1U; };
    CHECK(std::ranges::any_of(std::views::indices(scene.side * scene.side) | std::views::filter(border), [&](std::uint32_t pixel) { return std::abs(facing[pixel][3] - derived[pixel][3]) > 1e-3F; }));
    scene.each_pixel(derived, [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& texel) {
        CAPTURE(x, y);
        CHECK_THAT(texel, Catch::Matchers::RangeEquals(stored[(y * scene.side) + x], test::Tolerance{.absolute = 1e-4}));
    });
}

TEST_CASE("Lines and dashes stand where a drafting pattern puts them, thousands of kilometers from the origin of a world and at any size their unit grew to", "[gpu]") {
    const auto site = GENERATE(10'000.0, 4'000'000.0);
    const auto [unit, least, steps] = GENERATE(table<float, float, float>({{1, 0, endless}, {0.25F, 10, endless}, {0.25F, 40, 2}}));
    const auto [parallel, visible] = GENERATE(table<bool, double>({{true, 3.2}, {true, 0.0}, {false, 0.0}}));
    constexpr float away = 10;
    constexpr double blurred = 0.09;
    CAPTURE(site, unit, least, parallel, visible);
    const Scene scene;
    auto marks = laid(scene, unit);
    marks.least = least;
    marks.steps = steps;
    auto& camera = marks.camera.camera;
    camera.lens.kind = parallel ? shading_camera_projection_orthographic : shading_camera_projection_rectilinear;
    camera.lens.size = {camera.lens.size.x / (parallel ? 1 : away), camera.lens.size.y / (parallel ? 1 : away)};
    camera.view_to_world.rows[3].z = parallel ? 0 : away;
    const shading_hatch_family family{.angle = 0.7F, .spacing = 1, .shift = 1, .marks = {.width = 0.5F}, .dashes = 2, .lengths = {1, -1}};
    const auto angle = double{family.angle};
    const auto actual = marked(scene,
        {.marks = marks, .scene = {site, -site, 0}, .visible = visible},
        {lines(family)},
        {scene.flat(parallel ? -away : 0)},
        {{.origin = {1.25, -0.5, 0}, .across = {1, 0, 0}, .up = {0, 1, 0}}});
    scene.each_pixel(actual, [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& texel) {
        const auto right = site + double{scene.x(x)} - 1.25;
        const auto top = -site + double{scene.y(y)} + 0.5;
        const auto beside = (top * std::cos(angle)) - (right * std::sin(angle));
        const auto row = std::round(beside);
        const auto aside = std::abs(beside - row);
        const auto along = (right * std::cos(angle)) + (top * std::sin(angle)) - row;
        const auto place = along - (2 * std::floor(along / 2));
        const auto edge = std::min({std::abs(aside - 0.25), std::abs(place - 1), place, 2 - place});
        CAPTURE(x, y, aside, place);
        CHECK((edge < blurred || std::abs(texel[3] - (aside < 0.25 && place < 1 ? 1.0F : 0.0F)) < 1e-3F));
    });
}

TEST_CASE("A site kilometers out keeps every stray, stroke and width wherever its scene is measured from, on each plane of a model", "[gpu]") {
    const auto sheet = GENERATE(viewport_sheet{.origin = {0.37, 1.9, -3.2}, .across = {0, 0, 1}, .up = {0, 1, 0}},
        viewport_sheet{.origin = {0.37, 1.9, -3.2}, .across = {1, 0, 0}, .up = {0, 0, 1}},
        viewport_sheet{.origin = {0.37, 1.9, -3.2}, .across = {1, 0, 0}, .up = {0, 1, 0}});
    const auto [unit, least] = GENERATE(table<float, float>({{0.4F, 0}, {0.1F, 5}}));
    const auto family = GENERATE(
        shading_hatch_family{
            .angle = 0.3F,
            .spacing = 1,
            .shift = 0.4F,
            .wander = 0.3F,
            .wave = 3,
            .marks = {.length = 3, .width = 0.5F, .jitter = 0.5F, .shortening = 0.4F, .thinning = 0.4F, .unevenness = 0.4F, .pressure = {1, 1}}
        },
        shading_hatch_family{.angle = 0.3F, .spacing = 1, .shift = 0.4F, .wander = 0.3F, .wave = 3, .marks = {.width = 0.5F}, .dashes = 2, .lengths = {2, -0.7F}});
    CAPTURE(sheet.across[0], sheet.up[1], least, family.dashes);
    const Scene scene;
    auto marks = laid(scene, unit, viewport_paper_model);
    marks.least = least;
    const auto drawn = [&](simd_double3 from) {
        const auto places = scene.plane(viewport_surface_role_positions,
            [&](float x, float y) { return std::array{static_cast<float>(10234 + double{x} - from.x), static_cast<float>(-7011 + double{y} - from.y), static_cast<float>(40 - from.z), 1.0F}; });
        return marked(scene, {.marks = marks, .scene = {from.x, from.y, from.z}, .visible = 3.2}, {lines(family)}, {places}, {sheet});
    };
    const auto before = drawn(simd_double3{10235.3, -7011.7, 50.4});
    scene.each_pixel(drawn(simd_double3{10231.9, -7006.6, 49.1}), [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& texel) {
        CAPTURE(x, y);
        CHECK_THAT(texel[3], Catch::Matchers::WithinAbs(double{before[(y * scene.side) + x][3]}, 4e-3));
    });
}

}
