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
#include <numbers>
#include <ranges>
#include <vector>

#include "metal/operation.hpp"
#include "scene.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/shading/camera.h"
#include "graphics/shading/fields/strokes.h"
#include "graphics/viewport/marks.h"
#include "graphics/viewport/plans.h"
#include "graphics/viewport/view.h"
}

namespace viewport {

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

constexpr auto lines(hatch_family family, std::uint32_t material = viewport_every_surface, std::uint32_t cut = viewport_every_surface, packed_float4 ink = {1, 1, 1, 1}) -> viewport_mark {
    return {.family = family, .ink = ink, .material = material, .cut = cut};
}

auto marked(
    const Scene& scene, viewport_marking marking, const std::vector<viewport_mark>& rows, std::initializer_list<test::metal::Supplied> supplied, const std::vector<viewport_sheet>& sheets = {page})
    -> std::vector<std::array<float, 4>> {
    marking.marks.count = static_cast<std::uint32_t>(rows.size());
    marking.rows = rows.data();
    marking.sheets = sheets.data();
    marking.sheet_count = static_cast<std::uint32_t>(sheets.size());
    return scene.stage.picture(viewport_mark_plan, marking, viewport_mark_role_picture, supplied);
}

auto mean(const std::vector<std::array<float, 4>>& pixels) -> double {
    return std::ranges::fold_left(pixels, 0.0, [](double sum, const std::array<float, 4>& texel) static { return sum + double{texel[3]}; }) / static_cast<double>(pixels.size());
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A pattern leaves the ink its lines, dashes and dots state, seen close or from afar", "[gpu]") {
    constexpr auto disc = std::numbers::pi / 4;
    const auto [family, share] = GENERATE(table<hatch_family, double>(
        {{{.spacing = 1, .marks = {.width = 0.25F}}, 0.25},
            {{.angle = 0.3F, .spacing = 1, .shift = 0.5F, .marks = {.width = 0.4F}, .dashes = 4, .lengths = {2, -0.5F, 0, -0.5F}}, (0.4 * 2 / 3) + (disc * 0.4 * 0.4 / 3)}}));
    const auto [unit, margin] = GENERATE(table<float, double>({{0.2F, 0.04}, {0.05F, 0.015}, {0.01F, 0.015}}));
    CAPTURE(share, unit);
    const Scene scene;
    CHECK_THAT(mean(marked(scene, {.marks = laid(scene, unit)}, {lines(family)}, {scene.flat()})), Catch::Matchers::WithinAbs(share, margin));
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
    const hatch_family family{.angle = 0.7F, .spacing = 1, .shift = 1, .marks = {.width = 0.5F}, .dashes = 2, .lengths = {1, -1}};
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
        hatch_family{
            .angle = 0.3F,
            .spacing = 1,
            .shift = 0.4F,
            .wander = 0.3F,
            .wave = 3,
            .marks = {.length = 3, .width = 0.5F, .jitter = 0.5F, .shortening = 0.4F, .thinning = 0.4F, .unevenness = 0.4F, .pressure = {1, 1}}
        },
        hatch_family{.angle = 0.3F, .spacing = 1, .shift = 0.4F, .wander = 0.3F, .wave = 3, .marks = {.width = 0.5F}, .dashes = 2, .lengths = {2, -0.7F}});
    CAPTURE(sheet.across[0], sheet.up[1], least, family.dashes);
    const Scene scene;
    auto marks = laid(scene, unit, viewport_paper_model);
    marks.least = least;
    const auto drawn = [&](simd_double3 from) {
        const auto places = scene.plane(viewport_surface_role_positions,
            [&](float x, float y) { return std::array{static_cast<float>(10234 + double{x} - from.x), static_cast<float>(-7011 + double{y} - from.y), static_cast<float>(40 - from.z), 1.0F}; });
        return marked(scene, {.marks = marks, .scene = {from.x, from.y, from.z}, .visible = 3.2}, {lines(family)}, {places}, {sheet});
    };
    const auto before = drawn({10235.3, -7011.7, 50.4});
    scene.each_pixel(drawn({10231.9, -7006.6, 49.1}), [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& texel) {
        CAPTURE(x, y);
        CHECK_THAT(texel[3], Catch::Matchers::WithinAbs(before[(y * scene.side) + x][3], 4e-3));
    });
}

TEST_CASE("Staggered dashes even out where a slanted plane crowds two rows into each pixel", "[gpu]") {
    constexpr double slant = 16;
    const Scene scene;
    const double rise = std::sqrt((slant * slant) - 1);
    const auto slope = scene.placed([rise](float, float y) { return (static_cast<float>(rise) * y) - 100; });
    const hatch_family joints{.spacing = 1, .shift = 1, .marks = {.width = 0.5F}, .dashes = 2, .lengths = {1, -1}};
    const viewport_sheet receding{.origin = {0, 0, -100}, .across = {1, 0, 0}, .up = {0, 1 / slant, rise / slant}};
    scene.each_pixel(marked(scene, {.marks = laid(scene, 0.8F)}, {lines(joints)}, {slope}, {receding}), [](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& texel) static {
        CAPTURE(x, y);
        CHECK_THAT(texel[3], Catch::Matchers::WithinAbs(0.25, 0.03));
    });
}

TEST_CASE("A family marks its own material and cut alone, over the ones before it", "[gpu]") {
    const Scene scene;
    const hatch_family solid{.spacing = 1, .marks = {.width = 1}};
    const std::vector rows{lines(solid, 7, viewport_every_surface, {1, 0, 0, 1}), lines(solid, viewport_every_surface, 2, {0, 1, 0, 1})};
    const auto names = scene.named([](float x, float y) static { return viewport_identity{.object = 1, .material = x < 0 ? 7U : 8U, .cut = y > 0 ? 2U : 0U}; });
    scene.each_pixel(marked(scene, {.marks = laid(scene, 1)}, rows, {scene.flat(), names}), [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& texel) {
        const auto expected = scene.y(y) > 0 ? std::array{0.0F, 1.0F, 0.0F, 1.0F} : scene.x(x) < 0 ? std::array{1.0F, 0.0F, 0.0F, 1.0F} : std::array{0.0F, 0.0F, 0.0F, 0.0F};
        CAPTURE(x, y);
        CHECK_THAT(texel, Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = 1e-4}));
    });
}

TEST_CASE("A hatch lies in the plane that opened each cut", "[gpu]") {
    constexpr double diagonal = std::numbers::sqrt2 / 2;
    const Scene scene;
    const viewport_sheet opened{.origin = {0.3, 0.1, -9.7}, .across = {diagonal, 0, diagonal}, .up = {0, 1, 0}};
    const auto slope = scene.placed([](float x, float) static { return x - 10; });
    const auto names = scene.named([](float, float) static { return viewport_identity{.object = 1, .material = 1, .cut = 2}; });
    const std::vector rows{lines({.angle = 1, .spacing = 1, .marks = {.width = 0.5F}, .dashes = 2, .lengths = {3, -1}})};
    const auto stated = marked(scene, {.marks = laid(scene, 0.4F)}, rows, {slope}, {opened});
    scene.each_pixel(
        marked(scene, {.marks = laid(scene, 0.4F, viewport_paper_cut)}, rows, {slope, names}, {page, page, opened}), [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel[3], Catch::Matchers::WithinAbs(stated[(y * scene.side) + x][3], 1e-4));
        });
}

TEST_CASE("Ink follows the tone between its two ends, and a missing tone leaves the surface bare", "[gpu]") {
    const auto [tone, ink] = GENERATE(table<float, double>({{0.8F, 0}, {0.2F, 1}, {0.5F, 0.5}, {std::numeric_limits<float>::quiet_NaN(), 0}}));
    CAPTURE(tone);
    const Scene scene;
    auto marks = laid(scene, 0.001F);
    marks.tone = {0.8F, 0.2F};
    const auto actual = marked(scene, {.marks = marks}, {lines({.spacing = 1, .marks = {.width = 0.6F, .full = 1}})}, {scene.flat(), scene.even(viewport_mark_role_tone, {tone, 0, 0, 1})});
    CHECK_THAT(mean(actual), Catch::Matchers::WithinAbs(0.6 * ink, 1e-3));
}

TEST_CASE("Marks on the ground end where a surface stands in front of it", "[gpu]") {
    const Scene scene;
    const auto steps = scene.placed([](float x, float) static { return x < 0 ? -5.0F : -15.0F; });
    const viewport_sheet ground{.origin = {0, 0, -10}, .across = {1, 0, 0}, .up = {0, 1, 0}};
    scene.each_pixel(marked(scene, {.marks = laid(scene, 1, viewport_paper_ground)}, {lines({.spacing = 1, .marks = {.width = 1}})}, {steps}, {ground}),
        [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel[3], Catch::Matchers::WithinAbs(scene.x(x) < 0 ? 0 : 1, 1e-4));
        });
}

}
