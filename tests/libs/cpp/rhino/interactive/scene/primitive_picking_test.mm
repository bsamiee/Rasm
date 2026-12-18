#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cmath>
#include <cstdint>
#include <limits>
#include <numbers>
#include <optional>
#include <utility>
#include <vector>

#include "rhino/evaluated_list.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/top_view.hpp"

namespace rhino::interactive::scene {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr test::Top_view top{.port = {200, 200}, .pixels_per_unit = 10.0, .eye = 20.0, .depth = {1.0, 40.0}};
constexpr double pickbox_radius = 12.0;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto screen_of(const CRhinoViewport& viewport, const ON_3dPoint& target) -> ON_2dPoint {
    ON_Xform screen;
    REQUIRE(viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen));
    return ON_2dPoint{screen * target};
}

auto picked(const test::Placed_primitive& placed, const ON_3dPoint& target, const test::Evaluated_list& options = {}) -> std::optional<Hit> {
    CRhinoViewport viewport;
    REQUIRE(top.bind(viewport));
    const auto list = test::evaluated_list(viewport, pickbox_radius, std::array{placed}, options);
    REQUIRE(list.has_value());
    return pick(**list, viewport, screen_of(viewport, target), {}, Clock::time_point{});
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A refused top view leaves the native camera and pixel port intact", "[rhino][picking]") {
    constexpr auto invalid = std::numeric_limits<double>::quiet_NaN();
    const auto [scale, eye, front, back] = GENERATE_COPY(table<double, double, double, double>(
        {{top.pixels_per_unit, invalid, top.depth[0], top.depth[1]},
            {0.0, top.eye, top.depth[0], top.depth[1]},
            {top.pixels_per_unit, top.eye, top.depth[1] + 1.0, top.depth[1]},
            {top.pixels_per_unit, 3.0, 1.0, std::nextafter(1.0, 2.0)}}));
    CAPTURE(scale, eye, front, back);
    ON::Begin();
    CRhinoViewport viewport;
    REQUIRE(top.bind(viewport));
    const ON_Viewport before = viewport.VP();
    const test::Top_view replacement{.port = {360, 90}, .pixels_per_unit = scale, .eye = eye, .depth = {front, back}};
    CHECK_FALSE(replacement.bind(viewport));
    CHECK(viewport.VP().ViewProjectionContentHash() == before.ViewProjectionContentHash());
    CHECK(viewport.VP().ScreenPortWidth() == before.ScreenPortWidth());
    CHECK(viewport.VP().ScreenPortHeight() == before.ScreenPortHeight());
}

TEST_CASE("A ruler is picked only on the copy that draws it while a path is picked on every copy", "[rhino][picking]") {
    const auto [ruler, along, expected] = GENERATE(table<bool, double, bool>({{true, 0.5, true}, {true, 5.5, false}, {false, 5.5, true}}));
    CAPTURE(ruler, along);
    ON::Begin();
    const rhino_scalar end{.constant = 1.0, .program = {}};
    std::vector<rhino_scalar> line_coordinates{{}, {}, {}, end, {}, {}};
    const rhino_range line{.first = 0U, .count = static_cast<std::uint32_t>(line_coordinates.size())};
    rhino_rail ruler_rail{};
    ruler_rail.to = end;
    ruler_rail.places = line;
    ruler_rail.degree = 1;
    const auto measure = [&] {
        rhino_primitive primitive{};
        primitive.kind = rhino_primitive_kind_ruler;
        primitive.data.ruler.drawn_to = end;
        primitive.data.ruler.spacing = 1.0;
        primitive.data.ruler.tick_spacing = 1.0;
        return primitive;
    };
    const auto path = [&] {
        rhino_primitive primitive{};
        primitive.kind = rhino_primitive_kind_path;
        primitive.data.path.places = line;
        primitive.data.path.degree = 1;
        return primitive;
    };
    const auto primitive = ruler ? measure() : path();
    const auto hit = picked({.offset = ON_3dVector{5.0, 0.0, 0.0}, .primitive = primitive, .copies = 2U},
        ON_3dPoint{along, 0.0, 0.0},
        {.scalars = std::move(line_coordinates), .rails = ruler ? std::vector{ruler_rail} : std::vector<rhino_rail>{}});
    CHECK(hit.has_value() == expected);
}

TEST_CASE("A burst follows the top-left screen coordinates of a non-square viewport and reports the world point", "[rhino][picking]") {
    const auto origin = GENERATE(ON_3dPoint{0.5, -2.0, 3.0}, ON_3dPoint{-4.0, 1.0, 0.0});
    CAPTURE(origin.x, origin.y, origin.z);
    ON::Begin();
    constexpr test::Top_view wide{.port = {240, 120}, .pixels_per_unit = 8.0, .eye = 20.0, .depth = {1.0, 40.0}};
    CRhinoViewport viewport;
    REQUIRE(wide.bind(viewport));
    rhino_burst burst{};
    burst.at.x.constant = 1.0;
    burst.at.y.constant = 2.0;
    burst.span = 1.0;
    burst.count = 1U;
    const ON_3dPoint expected = origin + ON_3dVector{1.0, 2.0, 0.0};
    const auto list = test::evaluated_list(viewport,
        pickbox_radius,
        std::array{
            test::Placed_primitive{.origin = origin, .primitive = {.data = {.burst = burst}, .hatch_pitch = 0.0, .hatch_angle = 0.0, .fill = {}, .kind = rhino_primitive_kind_burst, .reserved = 0U}}
        });
    REQUIRE(list.has_value());
    const ON_2dPoint pointer{wide.port[0] / 2.0 + expected.x * wide.pixels_per_unit, wide.port[1] / 2.0 - expected.y * wide.pixels_per_unit};
    CHECK_FALSE(pick(**list, viewport, pointer + ON_2dVector{0.0, 2.0 * pickbox_radius}, {}, Clock::time_point{}));
    const auto hit = pick(**list, viewport, pointer, {}, Clock::time_point{});
    REQUIRE(hit.has_value());
    CHECK_THAT(hit->distance, Catch::Matchers::WithinAbs(0.0, 1.0e-8));
    CHECK_THAT(hit->selection_point.DistanceTo(expected), Catch::Matchers::WithinAbs(0.0, 1.0e-8));
}

TEST_CASE("Pointer distance takes precedence over camera depth when grips overlap", "[rhino][picking]") {
    const auto [first, second, winner] =
        GENERATE(table<ON_3dPoint, ON_3dPoint, std::uint32_t>({{ON_3dPoint{0.5, 0.0, 8.0}, ON_3dPoint{0.0, 0.0, 2.0}, 1U}, {ON_3dPoint{0.0, 0.0, 8.0}, ON_3dPoint{0.0, 0.0, 2.0}, 0U}}));
    CAPTURE(first.x, first.z, second.x, second.z, winner);
    ON::Begin();
    CRhinoViewport viewport;
    REQUIRE(top.bind(viewport));
    const std::array origins{first, second};
    const auto list = test::evaluated_list(viewport, pickbox_radius, std::array{test::Placed_primitive{.origin = first}, test::Placed_primitive{.origin = second}});
    REQUIRE(list.has_value());
    const auto hit = pick(**list, viewport, screen_of(viewport, ON_3dPoint::Origin), Selection{}, Clock::time_point{});
    REQUIRE(hit.has_value());
    CHECK(hit->part == winner);
    CHECK(hit->origin == origins[winner]);
    CHECK_THAT(hit->distance, Catch::Matchers::WithinAbs(0.0, 1.0e-8));
    CHECK_THAT(hit->depth, Catch::Matchers::WithinAbs(top.eye - origins[winner].z, 1.0e-8));
}

TEST_CASE("An interactive grip within reach takes precedence over a passive grip under the pointer", "[rhino][picking]") {
    const auto [kind, winner] = GENERATE(table<rhino_input_kind, std::uint32_t>({{rhino_input_kind_passive, 1U}, {rhino_input_kind_press, 0U}}));
    CAPTURE(kind, winner);
    ON::Begin();
    CRhinoViewport viewport;
    REQUIRE(top.bind(viewport));
    const std::array grips{
        test::Placed_primitive{.origin = ON_3dPoint{0.0, 0.0, 8.0}, .input = test::Placed_primitive::command(kind)},
        test::Placed_primitive{.origin = ON_3dPoint{0.5, 0.0, 2.0}, .input = test::Placed_primitive::command(rhino_input_kind_press)}
    };
    const auto list = test::evaluated_list(viewport, pickbox_radius, grips);
    REQUIRE(list.has_value());
    const auto hit = pick(**list, viewport, screen_of(viewport, ON_3dPoint::Origin), Selection{}, Clock::time_point{});
    REQUIRE(hit.has_value());
    CHECK(hit->part == winner);
    CHECK_FALSE(hit->passive);
}

TEST_CASE("A hidden or disabled grip yields the hit to the one behind it unless the entire list is hidden", "[rhino][picking]") {
    const auto [disabled, presence, expected] = GENERATE(table<bool, rhino_presence_flags, std::optional<std::uint32_t>>(
        {{false, rhino_presence_flags_none, 1U}, {true, rhino_presence_flags_none, 1U}, {true, rhino_presence_flags_hidden, std::nullopt}}));
    CAPTURE(disabled, presence);
    ON::Begin();
    CRhinoViewport viewport;
    REQUIRE(top.bind(viewport));
    const std::array grips{
        test::Placed_primitive{.origin = ON_3dPoint{0.0, 0.0, 8.0}, .flags = disabled ? rhino_part_flags_disabled : rhino_part_flags_none, .visible = disabled},
        test::Placed_primitive{.origin = ON_3dPoint{0.0, 0.0, 2.0}}
    };
    const auto built = test::evaluated_list(viewport, pickbox_radius, grips, {.presence = presence});
    REQUIRE(built.has_value());
    const ON_2dPoint above = screen_of(viewport, ON_3dPoint::Origin);
    const auto part = pick(**built, viewport, above, {}, Clock::time_point{}).transform([](const Hit& hit) static { return hit.part; });
    CHECK(part == expected);
}

TEST_CASE("Picking a repeated grip applies its rotation before the translation", "[rhino][picking]") {
    const auto [copy, point] = GENERATE(table<std::uint32_t, ON_3dPoint>({{1U, ON_3dPoint{0.0, 4.0, 2.0}}, {2U, ON_3dPoint{3.0, 4.0, 4.0}}}));
    CAPTURE(copy);
    ON::Begin();
    const ON_3dPoint origin{0.5, -2.0, 3.0};
    const rhino_place place{.x = {.constant = 1.0, .program = {}}, .y = {.constant = 2.0, .program = {}}, .z = {}};
    const auto hit = picked({.rotation = std::numbers::pi / 2.0,
                                .origin = origin,
                                .offset = ON_3dVector{2.0, 3.0, 2.0},
                                .primitive = {.data = {.point = place}, .hatch_pitch = 0.0, .hatch_angle = 0.0, .fill = {}, .kind = rhino_primitive_kind_point, .reserved = 0U},
                                .copies = 4U},
        origin + ON_3dVector{point});
    REQUIRE(hit.has_value());
    CHECK(hit->part == 0U);
    CHECK_THAT(hit->distance, Catch::Matchers::WithinAbs(0.0, 1.0e-8));
    CHECK_THAT(hit->depth, Catch::Matchers::WithinAbs(top.eye - (origin.z + point.z), 1.0e-8));
}

}
