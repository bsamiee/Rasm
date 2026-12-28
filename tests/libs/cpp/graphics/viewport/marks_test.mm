#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <functional>
#include <initializer_list>
#include <limits>
#include <numbers>
#include <numeric>
#include <vector>

#include "metal/image.hpp"
#include "metal/operation.hpp"
#include "scene.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/viewport/marks.h"
#include "graphics/viewport/plans.h"
#include "graphics/viewport/view.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr NSUInteger side = 32U;

auto laid(const Scene& scene, float unit) -> viewport_marks {
    return {
        .camera = scene.camera(),
        .frame = {.origin = {}, .across = {.x = 1, .y = 0, .z = 0}, .up = {.x = 0, .y = 1, .z = 0}},
        .paper = viewport_paper_plane,
        .pixel = 1,
        .unit = unit,
        .least = 0,
        .growth = 2,
        .steps = std::numeric_limits<float>::infinity(),
        .aspect = 0.2F,
        .sharpness = 0,
        .softness = 0,
        .weights = {.x = 1, .y = 0, .z = 0},
        .tone = {1, 0},
        .gamma = 1,
        .ground = {},
        .outline = {},
        .outline_width = 0,
        .reach = std::numeric_limits<float>::infinity(),
        .count = 1,
        .seed = 3
    };
}

auto lines(hatch_family family) -> viewport_mark { return {.family = family, .ink = {1, 1, 1, 1}, .material = viewport_every_surface, .cut = viewport_every_surface}; }

auto mean(const std::vector<std::array<float, 4>>& pixels) -> double {
    return std::transform_reduce(pixels.begin(), pixels.end(), 0.0, std::plus{}, [](const auto& texel) static { return static_cast<double>(texel[3]); }) / static_cast<double>(pixels.size());
}

auto stood(const viewport_plane& plane) -> viewport_sheet {
    const auto place = [](packed_float3 held) static { return std::array{double{held.x}, double{held.y}, double{held.z}}; };
    const auto [origin, across, up] = std::array{place(plane.origin), place(plane.across), place(plane.up)};
    return {.origin = {origin[0], origin[1], origin[2]}, .across = {across[0], across[1], across[2]}, .up = {up[0], up[1], up[2]}};
}

auto marked(const Scene& scene, viewport_marks marks, const std::vector<viewport_mark>& rows, std::initializer_list<test::metal::Supplied> supplied, const std::vector<viewport_plane>& cuts = {})
    -> std::vector<std::array<float, 4>> {
    marks.count = static_cast<std::uint32_t>(rows.size());
    const auto sheets = std::views::concat(std::views::single(marks.frame), cuts) | std::views::transform(stood) | std::ranges::to<std::vector>();
    const viewport_marking marking{.marks = marks, .rows = rows.data(), .sheets = sheets.data(), .scene = {}, .visible = 0, .sheet_count = static_cast<std::uint32_t>(sheets.size()), .reserved = 0};
    return scene.stage.picture(viewport_mark_plan, marking, viewport_mark_role_picture, supplied);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A pattern leaves the ink its lines, dashes and dots state, seen close or from afar", "[gpu]") {
    constexpr auto quarter = std::numbers::pi / 4;
    const auto [family, share] = GENERATE(table<hatch_family, double>(
        {{{.spacing = 1, .marks = {.width = 0.25F}}, 0.25},
            {{.angle = 0.4F, .spacing = 1, .shift = 0.5F, .marks = {.width = 0.4F}, .dashes = 2, .lengths = {3, -1}}, 0.4 * 0.75},
            {{.spacing = 1, .marks = {.width = 0.5F}, .dashes = 2, .lengths = {0, -1}}, quarter * 0.25},
            {{.angle = 0.3F, .spacing = 1, .marks = {.width = 0.4F}, .dashes = 4, .lengths = {2, -0.5F, 0, -0.5F}}, (0.4 * 2 / 3) + (quarter * 0.16 / 3)}}));
    const auto unit = GENERATE(0.2F, 0.05F, 0.01F);
    CAPTURE(share, unit);
    with_image(side, side, [family, share, unit](const Image& image) {
        const Scene scene{.image = image};
        const auto actual = marked(scene, laid(scene, unit), {lines(family)}, {scene.flat()});
        CHECK_THAT(mean(actual), Catch::Matchers::WithinAbs(share, unit > 0.1F ? 0.04 : 0.015));
        CHECK(std::ranges::all_of(actual, [](const auto& texel) static { return texel[3] >= 0 && texel[3] <= 1; }));
    });
}

TEST_CASE("Each next row of dashes begins its shift later", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        const Scene scene{.image = image};
        const hatch_family family{.spacing = 1, .shift = 1, .marks = {.width = 1}, .dashes = 2, .lengths = {1, -3}};
        const auto actual = marked(scene, laid(scene, 0.4F), {lines(family)}, {scene.flat()});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            const float along = scene.surface().x(x) / 0.4F;
            const float row = std::round(-scene.surface().x(y) / 0.4F);
            const float place = along - row - (4 * std::floor((along - row) / 4));
            const float edge = std::min(std::abs(place - 1), std::min(place, 4 - place));
            const float border = std::abs(std::abs((-scene.surface().x(y) / 0.4F) - row) - 0.5F);
            CAPTURE(x, y, place);
            CHECK((edge < 0.26F || border < 0.26F || std::abs(texel[3] - (place < 1 ? 1.0F : 0.0F)) < 1e-3F));
        });
    });
}

TEST_CASE("A site kilometers out keeps every stray, stroke and width wherever its scene is measured from, on each plane of a model", "[gpu]") {
    const auto axis = GENERATE(0UZ, 1UZ, 2UZ);
    const auto least = GENERATE(0.0F, 5.0F);
    const auto family = GENERATE(
        hatch_family{
            .angle = 0.3F,
            .spacing = 1,
            .shift = 0.4F,
            .wander = 0.3F,
            .wave = 3,
            .marks = {.length = 3, .width = 0.5F, .jitter = 0.5F, .shortening = 0.4F, .thinning = 0.4F, .unevenness = 0.4F, .pressure = {1, 1}}
        },
        hatch_family{.angle = 0.3F, .spacing = 1, .shift = 0.4F, .wander = 0.3F, .wave = 3, .marks = {.width = 0.5F}, .dashes = 2, .lengths = {2, -0.7F}},
        hatch_family{.angle = 0.3F, .spacing = 1, .shift = 0.4F, .wander = 0.3F, .wave = 3, .marks = {.width = 0.6F, .thinning = 0.7F}});
    CAPTURE(axis, least);
    with_image(side, side, [=](const Image& image) {
        const Scene scene{.image = image};
        const std::array sheets{
            viewport_sheet{.origin = {0.37, 1.9, -3.2}, .across = {0, 0, 1}, .up = {0, 1, 0}},
            viewport_sheet{.origin = {0.37, 1.9, -3.2}, .across = {1, 0, 0}, .up = {0, 0, 1}},
            viewport_sheet{.origin = {0.37, 1.9, -3.2}, .across = {1, 0, 0}, .up = {0, 1, 0}}
        };
        auto marks = laid(scene, least > 0 ? 0.1F : 0.4F);
        marks.paper = viewport_paper_model;
        marks.least = least;
        const std::vector rows{lines(family)};
        const auto drawn = [&](simd_double3 from) {
            const auto places = scene.plane(viewport_surface_role_positions,
                [&](float x, float y) { return std::array{static_cast<float>(10234 + double{x} - from.x), static_cast<float>(-7011 + double{y} - from.y), static_cast<float>(40 - from.z), 1.0F}; });
            const viewport_marking marking{.marks = marks, .rows = rows.data(), .sheets = &sheets[axis], .scene = {from.x, from.y, from.z}, .visible = 3.2, .sheet_count = 1, .reserved = 0};
            return scene.stage.picture(viewport_mark_plan, marking, viewport_mark_role_picture, {places});
        };
        const auto before = drawn({10235.3, -7011.7, 50.4});
        image.each_pixel(drawn({10231.9, -7006.6, 49.1}), [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel[3], Catch::Matchers::WithinAbs(before[(y * side) + x][3], 4e-3));
        });
    });
}

TEST_CASE("Lines of a site stand where the model puts them, kilometers from the origin of its world", "[gpu]") {
    const auto site = GENERATE(10'000.0, 4'000'000.0);
    const auto grown = GENERATE(false, true);
    const auto [parallel, visible] = GENERATE(table<bool, double>({{true, 3.2}, {true, 0.0}, {false, 0.0}}));
    CAPTURE(site, grown, parallel, visible);
    with_image(side, side, [=](const Image& image) {
        constexpr float away = 10;
        const Scene scene{.image = image};
        const hatch_family family{.angle = 0.7F, .spacing = 1, .marks = {.width = 0.5F}};
        auto marks = laid(scene, grown ? 0.5F : 2);
        marks.least = grown ? 20 : 0;
        auto& camera = marks.camera.camera;
        camera.lens.kind = parallel ? shading_camera_projection_orthographic : shading_camera_projection_rectilinear;
        camera.lens.size = {camera.lens.size.x / (parallel ? 1 : away), camera.lens.size.y / (parallel ? 1 : away)};
        camera.view_to_world.rows[3].z = parallel ? 0 : away;
        const std::vector rows{lines(family)};
        const viewport_sheet sheet{.origin = {1.25, -0.5, 0}, .across = {1, 0, 0}, .up = {0, 1, 0}};
        const viewport_marking marking{.marks = marks, .rows = rows.data(), .sheets = &sheet, .scene = {site, -site, 0}, .visible = visible, .sheet_count = 1, .reserved = 0};
        const auto actual = scene.stage.picture(viewport_mark_plan, marking, viewport_mark_role_picture, {scene.flat(parallel ? -away : 0)});
        const auto angle = double{family.angle};
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            const auto right = site + double{scene.surface().x(x)} - 1.25;
            const auto top = -site - double{scene.surface().x(y)} + 0.5;
            const auto place = ((top * std::cos(angle)) - (right * std::sin(angle))) / 2;
            const auto away = std::abs(place - std::round(place));
            CAPTURE(x, y, away);
            CHECK((std::abs(away - 0.25) < 0.045 || std::abs(texel[3] - (away < 0.25 ? 1.0F : 0.0F)) < 1e-3F));
        });
    });
}

TEST_CASE("Staggered dashes even out where a slanted plane crowds two rows into each pixel", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        const Scene scene{.image = image};
        constexpr float slant = 16;
        const float rise = std::sqrt((slant * slant) - 1);
        const auto slope = scene.placed([rise](float, float y) { return (rise * y) - 100; });
        auto marks = laid(scene, 0.8F);
        marks.frame = {.origin = {.x = 0, .y = 0, .z = -100}, .across = {.x = 1, .y = 0, .z = 0}, .up = {.x = 0, .y = 1 / slant, .z = rise / slant}};
        const hatch_family joints{.spacing = 1, .shift = 1, .marks = {.width = 0.5F}, .dashes = 2, .lengths = {1, -1}};
        image.each_pixel(marked(scene, marks, {lines(joints)}, {slope}), [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel[3], Catch::Matchers::WithinAbs(0.25, 0.03));
        });
    });
}

TEST_CASE("A family marks its own material and cut alone, over the ones before it", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        const Scene scene{.image = image};
        const hatch_family solid{.spacing = 1, .marks = {.width = 1}};
        const std::vector rows{
            viewport_mark{.family = solid, .ink = {1, 0, 0, 1}, .material = 7, .cut = viewport_every_surface},
            viewport_mark{.family = solid, .ink = {0, 1, 0, 1}, .material = viewport_every_surface, .cut = 2}
        };
        const auto names = scene.named([](NSUInteger x, NSUInteger y) static { return viewport_identity{.object = 1, .material = x < side / 2 ? 7U : 8U, .cut = y < side / 2 ? 2U : 0U}; });
        const auto actual = marked(scene, laid(scene, 1), rows, {scene.flat(), names});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            const bool cut = y < side / 2;
            const bool chosen = x < side / 2;
            CAPTURE(x, y);
            const auto expected = cut ? std::array{0.0F, 1.0F, 0.0F, 1.0F} : chosen ? std::array{1.0F, 0.0F, 0.0F, 1.0F} : std::array{0.0F, 0.0F, 0.0F, 0.0F};
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = 1e-4}));
        });
    });
}

TEST_CASE("A hatch lies in the plane that opened each cut", "[gpu]") {
    constexpr float diagonal = std::numbers::sqrt2_v<float> / 2;
    with_image(side, side, [](const Image& image) static {
        const Scene scene{.image = image};
        const std::vector cuts{
            viewport_plane{.origin = {.x = 0, .y = 0, .z = -10}, .across = {.x = 1, .y = 0, .z = 0}, .up = {.x = 0, .y = 1, .z = 0}},
            viewport_plane{.origin = {.x = 0.3F, .y = 0.1F, .z = -9.7F}, .across = {.x = diagonal, .y = 0, .z = diagonal}, .up = {.x = 0, .y = 1, .z = 0}}
        };
        const auto slope = scene.placed([](float x, float) static { return x - 10; });
        const auto names = scene.named([](NSUInteger, NSUInteger) static { return viewport_identity{.object = 1, .material = 1, .cut = 2}; });
        const auto row = lines({.angle = 1, .spacing = 1, .marks = {.width = 0.5F}, .dashes = 2, .lengths = {3, -1}});
        auto marks = laid(scene, 0.4F);
        marks.paper = viewport_paper_cut;
        const auto actual = marked(scene, marks, {row}, {slope, names}, cuts);
        marks.paper = viewport_paper_plane;
        marks.frame = cuts[1];
        const auto stated = marked(scene, marks, {row}, {slope});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(stated[(y * side) + x], test::Tolerance{.absolute = 1e-4}));
        });
        CHECK_THAT(mean(actual), Catch::Matchers::WithinAbs(0.5 * 0.75, 0.04));
    });
}

TEST_CASE("Ink follows the tone between its two ends, and a missing tone leaves the surface bare", "[gpu]") {
    const auto [tone, ink] = GENERATE(table<float, float>({{0.8F, 0}, {0.2F, 1}, {0.5F, 0.5F}, {std::numeric_limits<float>::quiet_NaN(), 0}}));
    CAPTURE(tone);
    with_image(side, side, [tone, ink](const Image& image) {
        const Scene scene{.image = image};
        auto marks = laid(scene, 0.001F);
        marks.tone = {0.8F, 0.2F};
        const auto actual = marked(scene, marks, {lines({.spacing = 1, .marks = {.width = 0.6F, .full = 1}})}, {scene.flat(), scene.even(viewport_mark_role_tone, {tone, 0, 0, 1})});
        CHECK_THAT(mean(actual), Catch::Matchers::WithinAbs(0.6 * ink, 1e-3));
    });
}

TEST_CASE("Units double to hold their least size, and lines stay where they were", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        const Scene scene{.image = image};
        const auto row = lines({.spacing = 1, .marks = {.width = 0.5F}});
        const auto drawn = [&](float unit, float least, float steps = std::numeric_limits<float>::infinity()) {
            auto marks = laid(scene, unit);
            marks.least = least;
            marks.steps = steps;
            return marked(scene, marks, {row}, {scene.flat()});
        };
        const auto grown = drawn(0.1F, 8);
        const auto stated = drawn(0.8F, 0);
        const auto limited = drawn(0.1F, 8, 2);
        const auto halfway = drawn(0.4F, 0);
        image.each_pixel(grown, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(stated[(y * side) + x], test::Tolerance{.absolute = 1e-3}));
            CHECK_THAT(limited[(y * side) + x], Catch::Matchers::RangeEquals(halfway[(y * side) + x], test::Tolerance{.absolute = 1e-3}));
        });
    });
}

TEST_CASE("A slope prints the same marks from its derived normal as from its stored normal, borders included", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        const Scene scene{.image = image};
        constexpr float across = 0.3F;
        constexpr float down = 0.6F;
        const auto slope = scene.placed([](float x, float y) static { return (across * x) + (down * y) - 10; });
        auto marks = laid(scene, 0.5F);
        marks.paper = viewport_paper_model;
        marks.sharpness = 4;
        const auto row = lines({.angle = 0.3F, .spacing = 1, .marks = {.width = 0.9F}, .dashes = 2, .lengths = {0, -1}});
        const float length = std::hypot(across, down, 1.0F);
        const auto derived = marked(scene, marks, {row}, {slope});
        const auto stored = marked(scene, marks, {row}, {slope, scene.even(viewport_surface_role_normals, {-across / length, -down / length, 1 / length, 0})});
        image.each_pixel(derived, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(stored[(y * side) + x], test::Tolerance{.absolute = 1e-3}));
        });
    });
}

TEST_CASE("Marks on a plane end where a surface stands in front of it", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        const Scene scene{.image = image};
        const auto steps = scene.placed([](float x, float) static { return x < 0 ? -5.0F : -15.0F; });
        auto marks = laid(scene, 1);
        marks.paper = viewport_paper_ground;
        marks.frame.origin = {.x = 0, .y = 0, .z = -10};
        const auto actual = marked(scene, marks, {lines({.spacing = 1, .marks = {.width = 1}})}, {steps});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK_THAT(texel[3], Catch::Matchers::WithinAbs(scene.surface().x(x) < 0 ? 0 : 1, 1e-4));
        });
    });
}

}
