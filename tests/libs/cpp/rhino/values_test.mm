#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <rhinoSdkPlugInDeclare.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <numbers>
#include <ranges>
#include <string>
#include <string_view>
#include <vector>

#include "rhino/errors.hpp"
#include "rhino/geometry.h"
#include "rhino/geometry.hpp"
#include "rhino/pixels.h"
#include "rhino/pixels.hpp"
#include "rhino/text.hpp"
#include "testing/string_makers.hpp"

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr rhino_plane displaced{
    .origin = {.x = 3.0, .y = -4.0, .z = 5.0},
    .xaxis = {.x = 0.0, .y = 1.0, .z = 0.0},
    .yaxis = {.x = 0.0, .y = 0.0, .z = 1.0},
    .zaxis = {.x = 1.0, .y = 0.0, .z = 0.0},
    .equation = {0.0, 0.0, 1.0, 100.0}
};

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [PIXELS]

TEST_CASE("Rows of a picture start at its origin, leave their padding alone and end at its last byte", "[rhino][values]") {
    const auto [bottom_up, expected] = GENERATE(table<bool, std::array<std::uint8_t, 9>>({{false, {0, 0, 0, 0, 255, 1, 1, 1, 1}}, {true, {1, 1, 1, 1, 255, 0, 0, 0, 0}}}));
    CAPTURE(bottom_up);
    std::array<std::uint8_t, 9> storage{};
    storage.fill(255);
    rhino_pixels pixels{.data = storage.data(), .length = storage.size(), .stride = 5UZ, .region = {.x = 0, .y = 0, .width = 2, .height = 2}, .pixel_size = 2U, .bottom_up = bottom_up};
    auto rows = rhino::values::rows_of(pixels);
    REQUIRE(rows.has_value());
    std::ranges::for_each(std::views::enumerate(*rows), [](auto entry) static {
        const auto [index, row] = entry;
        std::ranges::fill(row, static_cast<std::byte>(index));
    });
    CHECK(storage == expected);
    --pixels.length;
    CHECK(rhino::values::rows_of(pixels).transform([](const auto& lent) static { return std::ranges::size(lent); }) == std::unexpected{rhino::values::Rhino_error::out_of_range});
}

TEST_CASE("ARGB opacity complements Rhino transparency without permuting color channels", "[rhino][values]") {
    const auto alpha = GENERATE(0, 100, 255);
    const auto argb = (static_cast<std::uint32_t>(alpha) << 24U) | 0x12AB34U;
    const auto color = rhino::values::color_of({.argb = argb});
    CHECK(std::array<int, 4>{color.Red(), color.Green(), color.Blue(), color.Alpha()} == std::array{18, 171, 52, 255 - alpha});
    CHECK(rhino::values::argb_of(ON_Color{18, 171, 52, 255 - alpha}) == argb);
}

// --- [TEXT]

TEST_CASE("Rhino's text encodes as UTF-16 with the surrogate halves of its macOS calls joined and a malformed code point replaced alone", "[rhino][values]") {
    const auto [wide, expected] = GENERATE(table<std::wstring, std::u16string>(
        {{L"a🦏水", u"a🦏水"}, {std::wstring{wchar_t{0xD83E}, wchar_t{0xDD8F}}, u"🦏"}, {std::wstring{L'水', static_cast<wchar_t>(0x110000), L'🦏'}, u"水\uFFFD🦏"}, {L"", u""}}));
    rhino::values::Text_rows rows;
    const auto encoded = rows.try_units(std::wstring_view{wide});
    REQUIRE(encoded.has_value());
    CHECK_THAT(*encoded, Catch::Matchers::RangeEquals(expected));
}

TEST_CASE("UTF-16 decodes for its stated length, zeros included, with a lone surrogate replaced alone", "[rhino][values]") {
    const auto [units, expected] = GENERATE(table<std::vector<std::uint16_t>, std::wstring>(
        {{{u'a', 0xD83EU, 0xDD8FU, u'水'}, L"a🦏水"}, {{u'a', 0xD83DU, u'b'}, L"a\uFFFDb"}, {{u'a', u'\0', u'b'}, std::wstring{L'a', L'\0', L'b'}}, {std::vector<std::uint16_t>{}, L""}}));
    const auto decoded = rhino::values::wide_text({.units = units.data(), .count = units.size()});
    CHECK(decoded.transform([](const ON_wString& text) static { return std::wstring{rhino::values::view_of(text)}; }) == expected);
}

TEST_CASE("Text rows stay readable as later ones are added, and an empty row differs from an absent one", "[rhino][values]") {
    rhino::values::Text_rows rows;
    const auto first = rows.try_view(std::wstring_view{L"水"});
    const auto empty = rows.try_view(std::wstring_view{});
    const std::wstring longer(8192U, L'Ω');
    REQUIRE(rows.try_view(std::wstring_view{longer}).has_value());
    CHECK(first.and_then(rhino::values::wide_text) == ON_wString{L"水"});
    REQUIRE(empty.has_value());
    CHECK(empty->units != nullptr);
    CHECK(empty->count == 0UZ);
}

// --- [GEOMETRY]

TEST_CASE("An arc follows its local sweep on a displaced plane even with a stale equation", "[rhino][values]") {
    constexpr double radius = 3.0;
    constexpr double tolerance = 1.0e-12;
    const auto start = GENERATE(-std::numbers::pi / 2.0, std::numbers::pi / 3.0);
    const auto sweep = GENERATE(std::numbers::pi / 6.0, 1.5 * std::numbers::pi);
    const auto arc = rhino::values::arc_of({.plane = displaced, .radius = radius, .angle_radians = {.t0 = start, .t1 = start + sweep}});
    REQUIRE(arc.has_value());
    CHECK_THAT(arc->Length(), Catch::Matchers::WithinAbs(radius * sweep, tolerance));
    const auto middle = start + sweep / 2.0;
    const ON_3dPoint point{3.0, -4.0 + radius * std::cos(middle), 5.0 + radius * std::sin(middle)};
    CHECK_THAT(arc->MidPoint().DistanceTo(point), Catch::Matchers::WithinAbs(0.0, tolerance));
    CHECK_THAT(arc->plane.plane_equation.ValueAt(point), Catch::Matchers::WithinAbs(0.0, tolerance));
}

TEST_CASE("A cylinder keeps the order of its heights, equal ones included, and refuses them reversed", "[rhino][values]") {
    const auto [heights, decoded] = GENERATE(table<std::array<double, 2>, std::expected<std::array<double, 2>, rhino::values::Rhino_error>>(
        {{{3.0, 3.0}, std::array{3.0, 3.0}}, {{-1.0, 3.0}, std::array{-1.0, 3.0}}, {{3.0, -1.0}, std::unexpected{rhino::values::Rhino_error::invalid}}}));
    CAPTURE(heights);
    const auto cylinder = rhino::values::cylinder_of({.circle = {.plane = displaced, .radius = 2.5}, .height1 = heights[0], .height2 = heights[1]});
    CHECK(cylinder.transform([](const ON_Cylinder& held) static { return std::array{held.height[0], held.height[1]}; }) == decoded);
}
