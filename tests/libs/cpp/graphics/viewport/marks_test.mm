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

#include "graphics/shading/camera.h"
#include "graphics/shading/fields/strokes.h"
#include "graphics/viewport/marks.h"
#include "graphics/viewport/plans.h"
#include "graphics/viewport/view.h"
#include "metal/operation.hxx"
#include "scene.hxx"
#include "testing/tolerance.hxx"

namespace graphics::viewport {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr float endless = std::numeric_limits<float>::infinity();
constexpr viewport_sheet page{.across = {1, 0, 0}, .up = {0, 1, 0}};

auto laid(const Scene& scene, float unit, float least = 0, float steps = endless) -> viewport_marks {
    return {
        .camera = scene.camera(),
        .paper = viewport_paper_model,
        .pixel = 1,
        .unit = unit,
        .least = least,
        .growth = 2,
        .steps = steps,
        .aspect = 0.2F,
        .weights = {.x = 1, .y = 0, .z = 0},
        .tone = {1, 0},
        .gamma = 1,
        .reach = endless,
        .count = 1,
        .seed = 3
    };
}

auto marked(const Scene& scene,
    const viewport_marks& marks,
    const shading_hatch_family& family,
    std::initializer_list<test::metal::Supplied> supplied,
    const viewport_sheet& sheet = page,
    simd_double3 from = {},
    double visible = 0) -> std::vector<std::array<float, 4>> {
    const viewport_mark row{.family = family, .ink = {1, 1, 1, 1}, .material = viewport_every_surface, .cut = viewport_every_surface};
    const viewport_marking marking{.marks = marks, .rows = &row, .sheets = &sheet, .scene = {from.x, from.y, from.z}, .visible = visible, .sheet_count = 1U};
    return scene.picture(viewport_mark_plan, marking, viewport_mark_role_picture, supplied);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A slope prints the same marks from its derived normal as from its stored normal, borders included", "[gpu]") {
    constexpr float across = 0.3F;
    constexpr float up = 0.6F;
    const Scene scene;
    const auto slope = scene.placed([](float x, float y) static { return (across * x) + (up * y) - 10; });
    auto marks = laid(scene, 0.5F);
    marks.sharpness = 4;
    const shading_hatch_family family{.angle = 0.3F, .spacing = 1, .marks = {.width = 0.9F}, .dashes = 2, .lengths = {0, -1}};
    const auto printed = [&](std::array<float, 4> normal) { return marked(scene, marks, family, {slope, scene.even(viewport_surface_role_normals, normal)}); };
    const auto derived = marked(scene, marks, family, {slope});
    const auto stored = printed(unit_normal(simd_float3{-across, -up, 1}));
    const auto facing = printed({0, 0, 1, 0});
    const auto edge = scene.size.width - 1U;
    CHECK(std::ranges::any_of(std::views::indices(scene.size.width * scene.size.height),
        [&](std::uint32_t at) { return (at % scene.size.width == edge || at / scene.size.width == edge) && std::abs(facing[at][3] - derived[at][3]) > 1e-3F; }));
    scene.each_pixel(
        [](float, float, const auto& actual, const auto& expected) static { CHECK_THAT(actual, Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = 1e-4})); }, derived, stored);
}

TEST_CASE("Lines and dashes stand where a drafting pattern puts them, thousands of kilometers from the origin of a world and at any size their unit grew to", "[gpu]") {
    constexpr float away = 10;
    constexpr double blurred = 0.09;
    constexpr viewport_sheet sheet{.origin = {1.25, -0.5, 0}, .across = {1, 0, 0}, .up = {0, 1, 0}};
    const auto site = GENERATE(10'000.0, 4'000'000.0);
    const auto [unit, least, steps] = GENERATE(table<float, float, float>({{1, 0, endless}, {0.25F, 10, endless}, {0.25F, 40, 2}}));
    const auto [projection, offset, visible] = GENERATE_COPY(table<shading_camera_projection, float, double>(
        {{shading_camera_projection_orthographic, 0, 3.2}, {shading_camera_projection_orthographic, 0, 0.0}, {shading_camera_projection_rectilinear, away, 0.0}}));
    CAPTURE(site, unit, least, projection, visible);
    const Scene scene;
    auto marks = laid(scene, unit, least, steps);
    marks.camera.camera = scene.camera(projection, offset).camera;
    marks.paper = viewport_paper_plane;
    const shading_hatch_family family{.angle = 0.7F, .spacing = 1, .shift = 1, .marks = {.width = 0.5F}, .dashes = 2, .lengths = {1, -1}};
    const double cosine = std::cos(double{family.angle});
    const double sine = std::sin(double{family.angle});
    const auto positions = scene.placed([offset](float, float) { return offset - away; });
    const auto actual = marked(scene, marks, family, {positions}, sheet, simd_double3{site, -site, 0}, visible);
    scene.each_pixel(
        [&](float x, float y, const auto& texel) {
            const auto right = site + double{x} - sheet.origin[0];
            const auto top = -site + double{y} - sheet.origin[1];
            const auto beside = (top * cosine) - (right * sine);
            const auto row = std::round(beside);
            const auto aside = std::abs(beside - row);
            const auto along = (right * cosine) + (top * sine) - row;
            const auto place = along - (2 * std::floor(along / 2));
            const auto edge = std::min({std::abs(aside - 0.25), std::abs(place - 1), place, 2 - place});
            CAPTURE(aside, place);
            CHECK((edge < blurred || std::abs(texel[3] - (aside < 0.25 && place < 1 ? 1.0F : 0.0F)) < 1e-3F));
        },
        actual);
}

TEST_CASE("A site kilometers out keeps every stray, stroke and width wherever its scene is measured from, on each plane of a model", "[gpu]") {
    const auto sheet = GENERATE(viewport_sheet{.origin = {0.37, 1.9, -3.2}, .across = {0, 0, 1}, .up = {0, 1, 0}},
        viewport_sheet{.origin = {0.37, 1.9, -3.2}, .across = {1, 0, 0}, .up = {0, 0, 1}},
        viewport_sheet{.origin = {0.37, 1.9, -3.2}, .across = {1, 0, 0}, .up = {0, 1, 0}});
    const auto [unit, least] = GENERATE(table<float, float>({{0.4F, 0}, {0.1F, 5}}));
    const auto dashed = GENERATE(false, true);
    CAPTURE(sheet.across[0], sheet.up[1], least, dashed);
    const Scene scene;
    const auto marks = laid(scene, unit, least);
    const shading_hatch_family family{
        .angle = 0.3F,
        .spacing = 1,
        .shift = 0.4F,
        .wander = 0.3F,
        .wave = 3,
        .marks = dashed ? shading_stroke_marks{.width = 0.5F}
                        : shading_stroke_marks{.length = 3, .width = 0.5F, .jitter = 0.5F, .shortening = 0.4F, .thinning = 0.4F, .unevenness = 0.4F, .pressure = {1, 1}},
        .dashes = dashed ? 2U : 0U,
        .lengths = {2, -0.7F}
    };
    const auto drawn = [&](simd_double3 from) {
        const auto places = scene.plane(viewport_surface_role_positions, [from](float x, float y) {
            const auto delta = simd_float(simd_double3{10234 + double{x}, -7011 + double{y}, 40} - from);
            return std::array{delta.x, delta.y, delta.z, 1.0F};
        });
        return marked(scene, marks, family, {places}, sheet, from, 3.2);
    };
    const auto before = drawn(simd_double3{10235.3, -7011.7, 50.4});
    scene.each_pixel([](float, float, const auto& after, const auto& prior) static { CHECK_THAT(after[3], Catch::Matchers::WithinAbs(double{prior[3]}, 4e-3)); },
        drawn(simd_double3{10231.9, -7006.6, 49.1}),
        before);
}

}
