#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cstdint>
#include <numbers>
#include <optional>
#include <span>

#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hxx"
#include "rhino/widgets/primitives/picking.hxx"
#include "rhino_host/evaluated_list.hxx"
#include "rhino_host/top_view.hxx"
#include "testing/string_makers.hxx"

namespace rhino::widgets {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr test::Top_view top{.port = {240, 120}, .pixels_per_unit = 8.0, .eye = 20.0, .depth = {1.0, 40.0}};
constexpr double pickbox_radius = 12.0;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto picked(std::span<const test::Placed_primitive> grips, const ON_3dPoint& target = ON_3dPoint::Origin, const test::Evaluated_list& options = {}) -> std::optional<Hit> {
    ON::Begin();
    CRhinoViewport viewport;
    REQUIRE(top.bind(viewport));
    const auto list = test::evaluated_list(viewport, pickbox_radius, grips, options);
    REQUIRE(list.has_value());
    const auto& [width, height] = top.port;
    const ON_2dPoint pixel{width / 2.0 + target.x * top.pixels_per_unit, height / 2.0 - target.y * top.pixels_per_unit};
    return pick(**list, viewport, pixel, {}, Clock::time_point{});
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Pointer distance takes precedence over camera depth when grips overlap", "[rhino][picking]") {
    const auto [first, second, winner] =
        GENERATE(table<ON_3dPoint, ON_3dPoint, std::uint32_t>({{ON_3dPoint{0.5, 0.0, 8.0}, ON_3dPoint{0.0, 0.0, 2.0}, 1U}, {ON_3dPoint{0.0, 0.0, 8.0}, ON_3dPoint{0.0, 0.0, 2.0}, 0U}}));
    CAPTURE(first.x, first.z, second.x, second.z);
    const std::array origins{first, second};
    const auto hit = picked(std::array{test::Placed_primitive{.origin = first}, test::Placed_primitive{.origin = second}});
    REQUIRE(hit.has_value());
    CHECK(hit->part == winner);
    CHECK(hit->origin == origins[winner]);
    CHECK_THAT(hit->distance, Catch::Matchers::WithinAbs(0.0, 1.0e-8));
    CHECK_THAT(hit->depth, Catch::Matchers::WithinAbs(top.eye - origins[winner].z, 1.0e-8));
}

TEST_CASE("An interactive grip within reach takes precedence over a passive grip under the pointer", "[rhino][picking]") {
    const auto [kind, winner] = GENERATE(table<rhino_input_kind, std::uint32_t>({{rhino_input_kind_passive, 1U}, {rhino_input_kind_press, 0U}}));
    CAPTURE(kind);
    const auto hit = picked(std::array{
        test::Placed_primitive{.origin = ON_3dPoint{0.0, 0.0, 8.0}, .input = test::Placed_primitive::command(kind)},
        test::Placed_primitive{.origin = ON_3dPoint{0.5, 0.0, 2.0}, .input = test::Placed_primitive::command(rhino_input_kind_press)}
    });
    REQUIRE(hit.has_value());
    CHECK(hit->part == winner);
    CHECK_FALSE(hit->passive);
}

TEST_CASE("A hidden or disabled grip yields the hit to the one behind it unless the entire list is hidden", "[rhino][picking]") {
    const auto [flags, visible, presence, expected] = GENERATE(table<rhino_part_flags, bool, rhino_presence_flags, std::optional<std::uint32_t>>(
        {{rhino_part_flags_none, false, rhino_presence_flags_none, 1U},
            {rhino_part_flags_disabled, true, rhino_presence_flags_none, 1U},
            {rhino_part_flags_disabled, true, rhino_presence_flags_hidden, std::nullopt}}));
    CAPTURE(flags, visible, presence);
    const std::array grips{test::Placed_primitive{.origin = ON_3dPoint{0.0, 0.0, 8.0}, .flags = flags, .visible = visible}, test::Placed_primitive{.origin = ON_3dPoint{0.0, 0.0, 2.0}}};
    const auto hit = picked(grips, ON_3dPoint::Origin, {.presence = presence});
    CHECK(hit.transform([](const Hit& held) static { return held.part; }) == expected);
}

TEST_CASE("A burst is picked within reach of its place and reports that place in the world", "[rhino][picking]") {
    const auto origin = GENERATE(ON_3dPoint{0.5, -2.0, 3.0}, ON_3dPoint{-4.0, 1.0, 0.0});
    CAPTURE(origin.x, origin.y, origin.z);
    const std::array grips{test::Placed_primitive{
        .origin = origin, .primitive = {.data = {.burst = {.at = {.x = {.constant = 1.0}, .y = {.constant = 2.0}}, .span = 1.0, .count = 1U}}, .kind = rhino_primitive_kind_burst}
    }};
    const ON_3dPoint place = origin + ON_3dVector{1.0, 2.0, 0.0};
    const auto hit = picked(grips, place);
    REQUIRE(hit.has_value());
    CHECK_THAT(hit->distance, Catch::Matchers::WithinAbs(0.0, 1.0e-8));
    CHECK_THAT(hit->selection_point.DistanceTo(place), Catch::Matchers::WithinAbs(0.0, 1.0e-8));
    CHECK_FALSE(picked(grips, place - ON_3dVector{0.0, 2.0 * pickbox_radius / top.pixels_per_unit, 0.0}));
}

TEST_CASE("A ruler is picked only on the copy that draws it while a path is picked on every copy", "[rhino][picking]") {
    const auto [ruler, along, expected] = GENERATE(table<bool, double, bool>({{true, 0.5, true}, {true, 5.5, false}, {false, 5.5, true}}));
    CAPTURE(ruler, along);
    constexpr rhino_scalar end{.constant = 1.0};
    constexpr rhino_curve line{.places = {.count = 6U}, .degree = 1};
    const rhino_primitive primitive{
        .data = ruler ? rhino_primitive_data{.ruler = {.drawn_to = end, .spacing = 1.0, .tick_spacing = 1.0}} : rhino_primitive_data{.path = {.curve = line}},
        .kind = ruler ? rhino_primitive_kind_ruler : rhino_primitive_kind_path
    };
    const std::array grips{test::Placed_primitive{.offset = ON_3dVector{5.0, 0.0, 0.0}, .primitive = primitive, .copies = 2U}};
    const auto hit = picked(grips, ON_3dPoint{along, 0.0, 0.0}, {.scalars = {{}, {}, {}, end, {}, {}}, .tracks = {{.to = end, .path = line}}});
    CHECK(hit.has_value() == expected);
}

TEST_CASE("Each copy of a repeated grip is turned about its part before it is moved", "[rhino][picking]") {
    const auto point = GENERATE(ON_3dVector{0.0, 4.0, 2.0}, ON_3dVector{3.0, 4.0, 4.0});
    CAPTURE(point.x, point.y, point.z);
    const ON_3dPoint origin{0.5, -2.0, 3.0};
    const std::array grips{test::Placed_primitive{
        .rotation = std::numbers::pi / 2.0,
        .origin = origin,
        .offset = ON_3dVector{2.0, 3.0, 2.0},
        .primitive = test::Placed_primitive::point_at({.x = {.constant = 1.0}, .y = {.constant = 2.0}}),
        .copies = 4U
    }};
    const auto hit = picked(grips, origin + point);
    REQUIRE(hit.has_value());
    CHECK(hit->part == 0U);
    CHECK_THAT(hit->distance, Catch::Matchers::WithinAbs(0.0, 1.0e-8));
    CHECK_THAT(hit->depth, Catch::Matchers::WithinAbs(top.eye - (origin.z + point.z), 1.0e-8));
}

}
