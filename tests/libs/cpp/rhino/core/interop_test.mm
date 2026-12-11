#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <rhinoSdkPlugInDeclare.h>

#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "catch2/matchers.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"

namespace {

using Catch::Generators::table;
using Catch::Matchers::RangeEquals;
using Catch::Matchers::WithinAbs;
using rasm::rhino::arc_of;
using rasm::rhino::circle_of;
using rasm::rhino::color_of;
using rasm::rhino::cylinder_of;
using rasm::rhino::geometry_of;
using rasm::rhino::line_of;
using rasm::rhino::plane_of;
using rasm::rhino::point_of;
using rasm::rhino::points_of;
using rasm::rhino::positive;
using rasm::rhino::Refusal;
using rasm::rhino::simple_array_of;
using rasm::rhino::sphere_of;
using rasm::rhino::utf16_of;
using rasm::rhino::valid;
using rasm::test::expected_refusal;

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
    .equation = {0.0, 0.0, 1.0, 100.0},
};
constexpr std::array points{
    rasm_rhino_point{.x = 2.0, .y = -3.0, .z = 5.0},
    rasm_rhino_point{.x = 7.0, .y = 1.0, .z = -2.0},
    rasm_rhino_point{.x = -1.0, .y = 6.0, .z = 3.0},
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("ARGB preserves RGB channels and maps opacity to OpenNURBS transparency", "[unit][rhino]") {
    const auto [argb, red, green, blue, transparency] =
        GENERATE(table<std::uint32_t, int, int, int, int>({{0xFF12AB34U, 18, 171, 52, 0}, {0x008194F2U, 129, 148, 242, 255}, {0x8042A713U, 66, 167, 19, 127}}));
    CAPTURE(argb);
    const auto color = color_of({.argb = argb});
    CHECK(std::array{color.Red(), color.Green(), color.Blue(), color.Alpha()} == std::array{red, green, blue, transparency});
}

TEST_CASE("wide text becomes ordered UTF-16 code units without a trailing terminator", "[unit][rhino]") {
    const auto [text, want] = GENERATE(table<const wchar_t*, std::vector<std::uint16_t>>({
        {L"", {}},
        {L"Az9", {0x0041, 0x007A, 0x0039}},
        {L"\u03A9\u6C34e\u0301", {0x03A9, 0x6C34, 0x0065, 0x0301}},
        {L"A\U0001F600\U00010000\U0010FFFDz", {0x0041, 0xD83D, 0xDE00, 0xD800, 0xDC00, 0xDBFF, 0xDFFD, 0x007A}},
    }));
    CAPTURE(want);
    CHECK_THAT(utf16_of(ON_wString{text}), RangeEquals(want));
}

TEST_CASE("wide text masks an illegal Unicode code point without losing surrounding characters", "[unit][rhino]") {
    ON_wString text{L"A?z"};
    constexpr auto illegal = static_cast<wchar_t>(0x110000);
    text.SetAt(1, illegal);
    REQUIRE(text.Length() == 3);
    REQUIRE(text[1] == illegal);
    CHECK_THAT(utf16_of(text), RangeEquals(std::array<std::uint16_t, 3>{0x0041, 0xFFFD, 0x007A}));
}

TEST_CASE("positive and nonpositive numbers inside sentinel bounds decode without changing value or sign", "[unit][rhino]") {
    using Outcome = std::expected<double, Refusal>;
    const auto [input, want] = GENERATE(table<double, std::optional<double>>({
        {-12.5, std::nullopt},
        {-0.0, std::nullopt},
        {0.0, std::nullopt},
        {4.25, 4.25},
        {std::numeric_limits<double>::denorm_min(), std::numeric_limits<double>::denorm_min()},
        {-std::numeric_limits<double>::denorm_min(), std::nullopt},
        {std::nextafter(ON_UNSET_VALUE, 0.0), std::nullopt},
        {std::nextafter(ON_UNSET_POSITIVE_VALUE, 0.0), std::nextafter(ON_UNSET_POSITIVE_VALUE, 0.0)},
    }));
    CAPTURE(input);
    const auto decoded = valid(input);
    REQUIRE(decoded.has_value());
    CHECK(std::bit_cast<std::uint64_t>(*decoded) == std::bit_cast<std::uint64_t>(input));
    const auto actual = positive(input);
    const auto expected = want ? Outcome{*want} : Outcome{std::unexpect, Refusal::out_of_range};
    CAPTURE(actual, expected);
    const bool matched = actual == expected;
    CHECK(matched);
}

TEST_CASE("invalid numbers including both finite sentinel bounds are refused before positivity", "[unit][rhino]") {
    const double input = GENERATE(nan, -infinity, infinity, ON_UNSET_VALUE, ON_UNSET_POSITIVE_VALUE, -std::numeric_limits<double>::max(), std::numeric_limits<double>::max());
    CAPTURE(input);
    CHECK_THAT(valid(input), expected_refusal(Refusal::invalid));
    CHECK_THAT(positive(input), expected_refusal(Refusal::invalid));
}

TEST_CASE("a point refuses an invalid component on any coordinate axis", "[unit][rhino]") {
    const double invalid = GENERATE(nan, infinity, -infinity, ON_UNSET_VALUE, ON_UNSET_POSITIVE_VALUE);
    const auto axis = GENERATE(&rasm_rhino_point::x, &rasm_rhino_point::y, &rasm_rhino_point::z);
    auto point = points.front();
    point.*axis = invalid;
    CAPTURE(point.x, point.y, point.z);
    CHECK_THAT(point_of(point), expected_refusal(Refusal::invalid));
}

TEST_CASE("point batches preserve count and order for empty, singleton and longer ranges", "[unit][rhino]") {
    const auto count = GENERATE(0UZ, 1UZ, points.size());
    CAPTURE(count);
    const auto decoded = points_of(std::span{points}.first(count));
    REQUIRE(decoded.has_value());
    const auto coordinates = *decoded | std::views::transform([](const ON_3dPoint& point) { return std::array{point.x, point.y, point.z}; });
    constexpr std::array want{std::array{2.0, -3.0, 5.0}, std::array{7.0, 1.0, -2.0}, std::array{-1.0, 6.0, 3.0}};
    CHECK_THAT(coordinates, RangeEquals(std::span{want}.first(count)));
}

TEST_CASE("a point batch refuses an invalid point at the start, middle or end", "[unit][rhino]") {
    const auto at = GENERATE(Catch::Generators::from_range(std::views::iota(0UZ, points.size())));
    CAPTURE(at);
    auto malformed = points;
    malformed[at].z = ON_UNSET_VALUE;
    CHECK_THAT(points_of(malformed), expected_refusal(Refusal::invalid));
}

TEST_CASE("a displaced orthonormal plane reconstructs its equation and local coordinate frame", "[unit][rhino]") {
    const auto plane = plane_of(displaced);
    REQUIRE(plane.has_value());
    CHECK_THAT(plane->PointAt(2.0, -3.0).DistanceTo(ON_3dPoint{3.0, -2.0, 2.0}), WithinAbs(0.0, tolerance));
    CHECK_THAT(plane->plane_equation.ValueAt(ON_3dPoint{3.0, 9.0, -2.0}), WithinAbs(0.0, tolerance));
    CHECK_THAT(plane->plane_equation.ValueAt(ON_3dPoint{8.0, -4.0, 5.0}), WithinAbs(5.0, tolerance));
}

TEST_CASE("a plane refuses zero, collinear, skew and nonunit axes", "[unit][rhino]") {
    const auto [yaxis_y, yaxis_z] = GENERATE(table<double, double>({{0.0, 0.0}, {1.0, 0.0}, {0.6, 0.8}, {0.0, 2.0}}));
    CAPTURE(yaxis_y, yaxis_z);
    auto malformed = displaced;
    malformed.yaxis = {.x = 0.0, .y = yaxis_y, .z = yaxis_z};
    CHECK_THAT(plane_of(malformed), expected_refusal(Refusal::invalid));
}

TEST_CASE("a plane refuses inverted handedness and invalid origins", "[unit][rhino]") {
    auto malformed = displaced;
    malformed.zaxis = {.x = -1.0, .y = 0.0, .z = 0.0};
    CHECK_THAT(plane_of(malformed), expected_refusal(Refusal::invalid));
    malformed = displaced;
    malformed.origin.x = nan;
    CHECK_THAT(plane_of(malformed), expected_refusal(Refusal::invalid));
}

TEST_CASE("a line preserves directed endpoints and interpolates the expected landmark", "[unit][rhino]") {
    const auto line = line_of({.from = {.x = 1.0, .y = -2.0, .z = 3.0}, .to = {.x = 5.0, .y = 4.0, .z = -1.0}});
    REQUIRE(line.has_value());
    CHECK_THAT(line->PointAt(0.0).DistanceTo(ON_3dPoint{1.0, -2.0, 3.0}), WithinAbs(0.0, tolerance));
    CHECK_THAT(line->PointAt(0.25).DistanceTo(ON_3dPoint{2.0, -0.5, 2.0}), WithinAbs(0.0, tolerance));
    CHECK_THAT(line->PointAt(1.0).DistanceTo(ON_3dPoint{5.0, 4.0, -1.0}), WithinAbs(0.0, tolerance));
    CHECK_THAT(line->Length(), WithinAbs(std::sqrt(68.0), tolerance));
}

TEST_CASE("a line refuses coincident and invalid endpoints", "[unit][rhino]") {
    const auto [px, py, pz] = GENERATE(table<double, double, double>({{2.0, -3.0, 5.0}, {nan, 2.0, 3.0}, {1.0, infinity, 3.0}, {1.0, 2.0, ON_UNSET_VALUE}}));
    CAPTURE(px, py, pz);
    CHECK_THAT(line_of({.from = points.front(), .to = {.x = px, .y = py, .z = pz}}), expected_refusal(Refusal::invalid));
}

TEST_CASE("a circle follows its local axes and prescribed radius", "[unit][rhino]") {
    const auto circle = circle_of({.plane = displaced, .radius = 2.5});
    REQUIRE(circle.has_value());
    CHECK_THAT(circle->PointAt(0.0).DistanceTo(ON_3dPoint{3.0, -1.5, 5.0}), WithinAbs(0.0, tolerance));
    CHECK_THAT(circle->PointAt(pi / 2.0).DistanceTo(ON_3dPoint{3.0, -4.0, 7.5}), WithinAbs(0.0, tolerance));
    CHECK_THAT(circle->Circumference(), WithinAbs(5.0 * pi, tolerance));
}

TEST_CASE("an arc follows its nonzero start angle and sweep", "[unit][rhino]") {
    const auto arc = arc_of({.plane = displaced, .radius = 2.5, .angle = {.t0 = pi / 2.0, .t1 = pi}});
    REQUIRE(arc.has_value());
    CHECK_THAT(arc->StartPoint().DistanceTo(ON_3dPoint{3.0, -4.0, 7.5}), WithinAbs(0.0, tolerance));
    CHECK_THAT(arc->EndPoint().DistanceTo(ON_3dPoint{3.0, -6.5, 5.0}), WithinAbs(0.0, tolerance));
    CHECK_THAT(arc->Length(), WithinAbs(1.25 * pi, tolerance));

    const auto full = arc_of({.plane = displaced, .radius = 2.5, .angle = {.t0 = 0.0, .t1 = 2.0 * pi}});
    REQUIRE(full.has_value());
    CHECK_THAT(full->Length(), WithinAbs(5.0 * pi, tolerance));
}

TEST_CASE("an arc refuses invalid angular intervals", "[unit][rhino]") {
    const auto [start, end] = GENERATE(table<double, double>({{0.0, 0.0}, {pi, 0.0}, {0.0, 3.0 * pi}, {nan, pi}, {0.0, infinity}}));
    CAPTURE(start, end);
    CHECK_THAT(arc_of({.plane = displaced, .radius = 2.5, .angle = {.t0 = start, .t1 = end}}), expected_refusal(Refusal::invalid));
}

TEST_CASE("a sphere follows its displaced equatorial frame and radius", "[unit][rhino]") {
    const auto sphere = sphere_of({.plane = displaced, .radius = 2.5});
    REQUIRE(sphere.has_value());
    CHECK_THAT(sphere->NorthPole().DistanceTo(ON_3dPoint{5.5, -4.0, 5.0}), WithinAbs(0.0, tolerance));
    CHECK_THAT(sphere->SouthPole().DistanceTo(ON_3dPoint{0.5, -4.0, 5.0}), WithinAbs(0.0, tolerance));
    CHECK_THAT(sphere->PointAt(0.0, 0.0).DistanceTo(ON_3dPoint{3.0, -1.5, 5.0}), WithinAbs(0.0, tolerance));
    CHECK_THAT(sphere->Diameter(), WithinAbs(5.0, tolerance));
}

TEST_CASE("a finite cylinder places both ends at their signed heights from the base plane", "[unit][rhino]") {
    const auto cylinder = cylinder_of({.circle{.plane = displaced, .radius = 2.5}, .height1 = -2.0, .height2 = 7.0});
    REQUIRE(cylinder.has_value());
    REQUIRE(cylinder->IsFinite());
    CHECK_THAT(cylinder->Height(), WithinAbs(9.0, tolerance));
    const auto end_line = cylinder->LineAt(0.0);
    CHECK_THAT(end_line.PointAt(0.0).DistanceTo(ON_3dPoint{1.0, -1.5, 5.0}), WithinAbs(0.0, tolerance));
    CHECK_THAT(end_line.PointAt(1.0).DistanceTo(ON_3dPoint{10.0, -1.5, 5.0}), WithinAbs(0.0, tolerance));
}

TEST_CASE("equal cylinder heights describe an infinite cylinder", "[unit][rhino]") {
    const auto cylinder = cylinder_of({.circle{.plane = displaced, .radius = 2.5}, .height1 = 0.0, .height2 = 0.0});
    REQUIRE(cylinder.has_value());
    CHECK_FALSE(cylinder->IsFinite());
    CHECK_THAT(cylinder->PointAt(pi / 2.0, -5.0).DistanceTo(ON_3dPoint{-2.0, -4.0, 7.5}), WithinAbs(0.0, tolerance));
}

TEST_CASE("radial shapes refuse invalid radii", "[unit][rhino]") {
    const double radius = GENERATE(0.0, -2.5, nan, infinity, ON_UNSET_POSITIVE_VALUE);
    CAPTURE(radius);
    CHECK_THAT(circle_of({.plane = displaced, .radius = radius}), expected_refusal(Refusal::invalid));
    CHECK_THAT(arc_of({.plane = displaced, .radius = radius, .angle = {.t0 = 0.0, .t1 = pi}}), expected_refusal(Refusal::invalid));
    CHECK_THAT(sphere_of({.plane = displaced, .radius = radius}), expected_refusal(Refusal::invalid));
    CHECK_THAT(cylinder_of({.circle{.plane = displaced, .radius = radius}, .height1 = 0.0, .height2 = 7.0}), expected_refusal(Refusal::invalid));
}

TEST_CASE("radial shapes refuse invalid frames rather than silently using a world plane", "[unit][rhino]") {
    auto malformed = displaced;
    malformed.xaxis = {.x = 0.0, .y = 0.0, .z = 0.0};
    CHECK_THAT(circle_of({.plane = malformed, .radius = 2.5}), expected_refusal(Refusal::invalid));
    CHECK_THAT(arc_of({.plane = malformed, .radius = 2.5, .angle = {.t0 = 0.0, .t1 = pi}}), expected_refusal(Refusal::invalid));
    CHECK_THAT(sphere_of({.plane = malformed, .radius = 2.5}), expected_refusal(Refusal::invalid));
    CHECK_THAT(cylinder_of({.circle{.plane = malformed, .radius = 2.5}, .height1 = 0.0, .height2 = 7.0}), expected_refusal(Refusal::invalid));
}

TEST_CASE("a finite cylinder refuses invalid or reversed heights", "[unit][rhino]") {
    const auto [first, second] = GENERATE(table<double, double>({{7.0, -2.0}, {nan, 7.0}, {-2.0, infinity}, {-2.0, ON_UNSET_POSITIVE_VALUE}}));
    CAPTURE(first, second);
    CHECK_THAT(cylinder_of({.circle{.plane = displaced, .radius = 2.5}, .height1 = first, .height2 = second}), expected_refusal(Refusal::invalid));
}

TEST_CASE("geometry borrowing accepts its dynamic subtype and distinguishes absent and mismatched geometry", "[unit][rhino]") {
    const ON_LineCurve line{ON_3dPoint{1.0, -2.0, 3.0}, ON_3dPoint{5.0, 4.0, -1.0}};
    const ON_Geometry* const geometry = &line;
    const auto cast_line = geometry_of<ON_LineCurve>(geometry);
    REQUIRE(cast_line.has_value());
    CHECK(&cast_line->get() == &line);
    const auto curve = geometry_of<ON_Curve>(geometry);
    REQUIRE(curve.has_value());
    CHECK(&curve->get() == &line);
    CHECK_THAT(geometry_of<ON_Mesh>(geometry), expected_refusal(Refusal::mismatched));
    CHECK_THAT(geometry_of<ON_Curve>(nullptr), expected_refusal(Refusal::invalid));
}

TEST_CASE("SDK simple arrays preserve the extent, projected values and ordering", "[unit][rhino]") {
    const auto count = GENERATE(0UZ, 1UZ, points.size());
    CAPTURE(count);
    const auto selected = std::span{points}.first(count);
    const auto projected = simple_array_of(selected, &rasm_rhino_point::z);
    REQUIRE(projected.has_value());
    REQUIRE(projected->UnsignedCount() == count);
    constexpr std::array want{5.0, -2.0, 3.0};
    CHECK_THAT(std::views::iota(0UZ, count) | std::views::transform([&](std::size_t index) { return (*projected)[index]; }), RangeEquals(std::span{want}.first(count)));

    constexpr std::array values{13, -7, 21};
    const auto copied = simple_array_of(std::span{values}.first(count));
    REQUIRE(copied.has_value());
    REQUIRE(copied->UnsignedCount() == count);
    CHECK_THAT(std::views::iota(0UZ, count) | std::views::transform([&](std::size_t index) { return (*copied)[index]; }), RangeEquals(std::span{values}.first(count)));
}

TEST_CASE("SDK simple arrays refuse an extent outside their signed integer count range", "[unit][rhino]") {
    constexpr auto too_many = static_cast<std::size_t>(std::numeric_limits<int>::max()) + 1UZ;
    const auto values = std::views::iota(0UZ, too_many);
    CHECK_THAT(simple_array_of(values, [](std::size_t value) { return static_cast<std::uint8_t>(value); }), expected_refusal(Refusal::out_of_memory));
}

}
