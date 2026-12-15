#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <rhinoSdkPlugInDeclare.h>

#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <string_view>
#include <vector>

#include "catch2/matchers.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/values/pixels.hpp"
#include "rhino/values/text.hpp"

namespace {

using Catch::Matchers::RangeEquals;
using Catch::Matchers::WithinAbs;
using rasm::test::expected_refusal;
using rasm::test::expected_value;
using rhino::values::Rhino_error;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double pi = std::numbers::pi_v<double>;
constexpr double tolerance = 1e-12;
constexpr double nan = std::numeric_limits<double>::quiet_NaN();
constexpr double infinity = std::numeric_limits<double>::infinity();
constexpr rasm_rhino_plane displaced{
    .origin = {.x = 3.0, .y = -4.0, .z = 5.0},
    .xaxis = {.x = 0.0, .y = 1.0, .z = 0.0},
    .yaxis = {.x = 0.0, .y = 0.0, .z = 1.0},
    .zaxis = {.x = 1.0, .y = 0.0, .z = 0.0},
    .equation = {0.0, 0.0, 1.0, 100.0}
};
constexpr rasm_rhino_plane collinear{.origin = displaced.origin, .xaxis = displaced.xaxis, .yaxis = displaced.xaxis, .zaxis = displaced.zaxis, .equation = {}};
constexpr rasm_rhino_plane left_handed{.origin = displaced.origin, .xaxis = displaced.xaxis, .yaxis = displaced.yaxis, .zaxis = {.x = -1.0, .y = 0.0, .z = 0.0}, .equation = {}};
constexpr rasm_rhino_plane degenerate{.origin = displaced.origin, .xaxis = {}, .yaxis = displaced.yaxis, .zaxis = displaced.zaxis, .equation = {}};
constexpr rasm_rhino_point line_from{.x = 1.0, .y = -2.0, .z = 3.0};
constexpr rasm_rhino_point line_to{.x = 5.0, .y = 4.0, .z = -1.0};

constexpr auto discard = [](const auto&) static {};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("ARGB maps opacity to OpenNURBS transparency, keeps RGB channels, and round-trips", "[unit][rhino]") {
    const auto [argb, channels] = GENERATE(table<std::uint32_t, std::array<int, 4>>({{0xFF12AB34U, {18, 171, 52, 0}}, {0x008194F2U, {129, 148, 242, 255}}, {0x8042A713U, {66, 167, 19, 127}}}));
    CAPTURE(argb);
    const auto color = rhino::values::color_of({.argb = argb});
    CHECK(std::array{color.Red(), color.Green(), color.Blue(), color.Alpha()} == channels);
    CHECK(rhino::values::argb_of(color) == argb);
}

TEST_CASE("wide text becomes UTF-16 code units with surrogate pairs and no terminator", "[unit][rhino]") {
    const auto [text, want] = GENERATE(table<const wchar_t*, std::vector<std::uint16_t>>(
        {{L"", {}}, {L"Ω水é", {0x03A9, 0x6C34, 0x0065, 0x0301}}, {L"A\U0001F600\U00010000\U0010FFFDz", {0x0041, 0xD83D, 0xDE00, 0xD800, 0xDC00, 0xDBFF, 0xDFFD, 0x007A}}}));
    CAPTURE(want);
    rhino::values::Text_rows rows;
    const auto encoded = rows.view(text);
    CHECK_THAT(std::views::counted(encoded.units, static_cast<std::ptrdiff_t>(encoded.count)), RangeEquals(want));
}

TEST_CASE("wide text masks an illegal code point without losing its neighbours", "[unit][rhino]") {
    ON_wString text{L"A?z"};
    constexpr auto illegal = static_cast<wchar_t>(0x110000);
    text.SetAt(1, illegal);
    REQUIRE(text[1] == illegal);
    rhino::values::Text_rows rows;
    const auto encoded = rows.view(std::wstring_view{text.Array(), static_cast<std::size_t>(text.Length())});
    CHECK_THAT(std::views::counted(encoded.units, static_cast<std::ptrdiff_t>(encoded.count)), RangeEquals(std::array<std::uint16_t, 3>{0x0041, 0xFFFD, 0x007A}));
}

TEST_CASE("scalars inside the open sentinel bounds are valid, and only those above zero are positive", "[unit][rhino]") {
    const auto [input, valid, positive] = GENERATE(table<double, std::expected<double, Rhino_error>, std::expected<double, Rhino_error>>(
        {{-12.5, -12.5, std::unexpected{Rhino_error::out_of_range}},
            {-0.0, -0.0, std::unexpected{Rhino_error::out_of_range}},
            {std::numeric_limits<double>::denorm_min(), std::numeric_limits<double>::denorm_min(), std::numeric_limits<double>::denorm_min()},
            {std::nextafter(ON_UNSET_VALUE, 0.0), std::nextafter(ON_UNSET_VALUE, 0.0), std::unexpected{Rhino_error::out_of_range}},
            {std::nextafter(ON_UNSET_POSITIVE_VALUE, 0.0), std::nextafter(ON_UNSET_POSITIVE_VALUE, 0.0), std::nextafter(ON_UNSET_POSITIVE_VALUE, 0.0)},
            {ON_UNSET_VALUE, std::unexpected{Rhino_error::invalid}, std::unexpected{Rhino_error::invalid}},
            {ON_UNSET_POSITIVE_VALUE, std::unexpected{Rhino_error::invalid}, std::unexpected{Rhino_error::invalid}},
            {nan, std::unexpected{Rhino_error::invalid}, std::unexpected{Rhino_error::invalid}},
            {infinity, std::unexpected{Rhino_error::invalid}, std::unexpected{Rhino_error::invalid}}}));
    CAPTURE(input);
    CHECK_THAT(rhino::values::valid(input), expected_value(valid));
    CHECK_THAT(rhino::values::positive(input), expected_value(positive));
}

TEST_CASE("geometry decoders refuse a malformed shape as invalid", "[unit][rhino]") {
    const auto [shape, outcome] = GENERATE(table<std::string_view, std::expected<void, Rhino_error>>(
        {{"point with an unset coordinate", rhino::values::point_of({.x = 2.0, .y = -3.0, .z = ON_UNSET_VALUE}).transform(discard)},
            {"plane with collinear axes", rhino::values::plane_of(collinear).transform(discard)},
            {"left-handed plane", rhino::values::plane_of(left_handed).transform(discard)},
            {"line with coincident endpoints", rhino::values::line_of({.from = line_from, .to = line_from}).transform(discard)},
            {"circle with zero radius", rhino::values::circle_of({.plane = displaced, .radius = 0.0}).transform(discard)},
            {"circle on a degenerate frame", rhino::values::circle_of({.plane = degenerate, .radius = 2.5}).transform(discard)},
            {"sphere with negative radius", rhino::values::sphere_of({.plane = displaced, .radius = -2.5}).transform(discard)},
            {"arc with a reversed sweep", rhino::values::arc_of({.plane = displaced, .radius = 2.5, .angle = {.t0 = pi, .t1 = 0.0}}).transform(discard)}}));
    CAPTURE(shape);
    CHECK(outcome == std::unexpected{Rhino_error::invalid});
}

TEST_CASE("a plane takes its frame from the axes and recomputes a stale equation", "[unit][rhino]") {
    const auto plane = rhino::values::plane_of(displaced);
    REQUIRE(plane.has_value());
    CHECK_THAT(plane->PointAt(2.0, -3.0).DistanceTo(ON_3dPoint{3.0, -2.0, 2.0}), WithinAbs(0.0, tolerance));
    CHECK_THAT(plane->plane_equation.ValueAt(ON_3dPoint{3.0, 9.0, -2.0}), WithinAbs(0.0, tolerance));
    CHECK_THAT(plane->plane_equation.ValueAt(ON_3dPoint{8.0, -4.0, 5.0}), WithinAbs(5.0, tolerance));
}

TEST_CASE("a line keeps its direction from start to end", "[unit][rhino]") {
    const auto line = rhino::values::line_of({.from = line_from, .to = line_to});
    REQUIRE(line.has_value());
    CHECK_THAT(line->from.DistanceTo(ON_3dPoint{1.0, -2.0, 3.0}), WithinAbs(0.0, tolerance));
    CHECK_THAT(line->to.DistanceTo(ON_3dPoint{5.0, 4.0, -1.0}), WithinAbs(0.0, tolerance));
}

TEST_CASE("a circle and an arc follow the local axes, radius, and start angle", "[unit][rhino]") {
    const auto circle = rhino::values::circle_of({.plane = displaced, .radius = 2.5});
    REQUIRE(circle.has_value());
    CHECK_THAT(circle->PointAt(0.0).DistanceTo(ON_3dPoint{3.0, -1.5, 5.0}), WithinAbs(0.0, tolerance));
    CHECK_THAT(circle->PointAt(pi / 2.0).DistanceTo(ON_3dPoint{3.0, -4.0, 7.5}), WithinAbs(0.0, tolerance));

    const auto arc = rhino::values::arc_of({.plane = displaced, .radius = 2.5, .angle = {.t0 = pi / 2.0, .t1 = pi}});
    REQUIRE(arc.has_value());
    CHECK_THAT(arc->StartPoint().DistanceTo(ON_3dPoint{3.0, -4.0, 7.5}), WithinAbs(0.0, tolerance));
    CHECK_THAT(arc->EndPoint().DistanceTo(ON_3dPoint{3.0, -6.5, 5.0}), WithinAbs(0.0, tolerance));
}

TEST_CASE("cylinder heights keep their order, equal heights mean infinite, and decreasing heights are refused", "[unit][rhino]") {
    const auto [first, second, want] = GENERATE(table<double, double, std::expected<std::array<double, 2>, Rhino_error>>(
        {{-2.0, 7.0, std::array{-2.0, 7.0}}, {0.0, 0.0, std::array{0.0, 0.0}}, {7.0, -2.0, std::unexpected{Rhino_error::invalid}}, {nan, 7.0, std::unexpected{Rhino_error::invalid}}}));
    CAPTURE(first, second);
    const auto cylinder = rhino::values::cylinder_of({.circle{.plane = displaced, .radius = 2.5}, .height1 = first, .height2 = second});
    CHECK_THAT(cylinder.transform([](const ON_Cylinder& made) static { return std::array{made.height[0], made.height[1]}; }), expected_value(want));
}

TEST_CASE("geometry borrowing accepts a dynamic subtype and tells absent from mismatched geometry", "[unit][rhino]") {
    const ON_LineCurve line{ON_3dPoint{1.0, -2.0, 3.0}, ON_3dPoint{5.0, 4.0, -1.0}};
    const ON_Geometry* const geometry = &line;
    const auto curve = rhino::values::as<ON_Curve>(geometry);
    REQUIRE(curve.has_value());
    CHECK(&curve->get() == &line);
    CHECK_THAT(rhino::values::as<ON_Mesh>(line), expected_refusal(Rhino_error::mismatched));
    CHECK_THAT(rhino::values::as<ON_Curve>(nullptr), expected_refusal(Rhino_error::invalid));
}

TEST_CASE("SDK simple arrays hold each projected element in order", "[unit][rhino]") {
    constexpr std::array points{line_from, line_to, rasm_rhino_point{.x = -1.0, .y = 6.0, .z = 7.0}};
    constexpr std::array heights{3.0, -1.0, 7.0};
    const auto count = GENERATE(0UZ, 1UZ, 3UZ);
    CAPTURE(count);
    const auto projected = rhino::values::simple_array_of(std::span{points}.first(count), &rasm_rhino_point::z);
    REQUIRE(projected.has_value());
    REQUIRE(projected->UnsignedCount() == count);
    CHECK_THAT(std::views::indices(count) | std::views::transform([&](std::size_t index) { return (*projected)[index]; }), RangeEquals(std::span{heights}.first(count)));
}

TEST_CASE("SDK simple arrays refuse an extent beyond their signed count", "[unit][rhino]") {
    const auto values = std::views::indices(static_cast<std::size_t>(std::numeric_limits<int>::max()) + 1UZ);
    CHECK_THAT(rhino::values::simple_array_of(values, [](std::size_t value) static { return static_cast<std::uint8_t>(value); }), expected_refusal(Rhino_error::out_of_memory));
}

}
