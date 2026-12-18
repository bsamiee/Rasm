#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <rhinoSdkPlugInDeclare.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <vector>

#include "catch2/string_makers.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/pixels.h"

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double tolerance = 1e-12;
constexpr rhino_plane displaced{
    .origin = {.x = 3.0, .y = -4.0, .z = 5.0},
    .xaxis = {.x = 0.0, .y = 1.0, .z = 0.0},
    .yaxis = {.x = 0.0, .y = 0.0, .z = 1.0},
    .zaxis = {.x = 1.0, .y = 0.0, .z = 0.0},
    .equation = {0.0, 0.0, 1.0, 100.0}
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Writing logical pixel rows respects the image origin without changing padding", "[rhino][values]") {
    const auto width = GENERATE(1, 3, 17);
    const auto height = GENERATE(2, 5);
    const auto bottom = GENERATE(false, true);
    const auto bytes = static_cast<std::size_t>(width) * 3UZ;
    const auto stride = bytes + 2UZ;
    std::vector<std::byte> storage(stride * static_cast<std::size_t>(height), std::byte{0xFF});
    const rhino_pixels pixels{
        .data = storage.data(),
        .length = storage.size(),
        .stride = stride,
        .region = {.x = 0, .y = 0, .width = width, .height = height},
        .format = {},
        .pixel_size = 3U,
        .bottom_up = bottom,
        .reserved = {}
    };
    auto rows = rhino::values::rows_of(pixels);
    REQUIRE(rows.has_value());
    std::ranges::for_each(std::views::enumerate(*rows), [](auto entry) static {
        const auto [index, row] = entry;
        std::ranges::fill(row, static_cast<std::byte>(index));
    });
    std::ranges::for_each(std::views::indices(height), [&](int index) {
        const auto pixels_and_padding = std::span{storage}.subspan(static_cast<std::size_t>(index) * stride, stride);
        const auto ink = static_cast<std::byte>(bottom ? height - 1 - index : index);
        CHECK(std::ranges::count(pixels_and_padding.first(bytes), ink) == static_cast<std::ptrdiff_t>(bytes));
        CHECK(std::ranges::count(pixels_and_padding.last(2), std::byte{0xFF}) == 2);
    });
}

TEST_CASE("A final row one byte beyond the buffer cannot be lent to a writer", "[rhino][values]") {
    std::array<std::byte, 23> storage{};
    const rhino_pixels pixels{
        .data = storage.data(), .length = storage.size(), .stride = 12U, .region = {.x = 0, .y = 0, .width = 3, .height = 2}, .format = {}, .pixel_size = 4U, .bottom_up = true, .reserved = {}
    };
    CHECK(rhino::values::rows_of(pixels) == std::unexpected{rhino::values::Rhino_error::out_of_range});
}

TEST_CASE("ARGB opacity complements Rhino transparency without permuting color channels", "[rhino][values]") {
    const auto alpha = GENERATE(range(0, 256));
    const auto argb = (static_cast<std::uint32_t>(alpha) << 24U) | 0x12AB34U;
    const auto color = rhino::values::color_of({.argb = argb});
    CHECK(std::array<int, 4>{color.Red(), color.Green(), color.Blue(), color.Alpha()} == std::array{18, 171, 52, 255 - alpha});
    CHECK(rhino::values::argb_of(ON_Color{18, 171, 52, 255 - alpha}) == argb);
}

TEST_CASE("A malformed code point loses only itself while earlier UTF-16 rows remain readable", "[rhino][values]") {
    rhino::values::Text_rows rows;
    ON_wString input{L"水?🦏"};
    input.SetAt(1, static_cast<wchar_t>(0x110000));
    const auto first = rows.view(input);
    const std::wstring long_row(8192U, L'Ω');
    const auto later = rows.view(std::wstring_view{long_row});
    REQUIRE(later.count == long_row.size());
    constexpr std::u16string_view repaired = u"水�🦏";
    CHECK(rhino::values::elements_of(first.units, first.count).transform([&](auto units) { return std::ranges::equal(units, repaired); }).value_or(false));
    const auto decoded = rhino::values::wide_text(first);
    REQUIRE(decoded.has_value());
    CHECK(std::wstring_view{decoded->Array(), static_cast<std::size_t>(decoded->Length())} == L"水�🦏");
}

TEST_CASE("A text whose units hold a NUL is refused before a terminated Rhino string can truncate it", "[rhino][values]") {
    constexpr std::array<std::uint16_t, 3> units{u'a', u'\0', u'b'};
    const auto split = GENERATE(1UZ, 2UZ, 3UZ);
    const rhino_text text{.units = units.data(), .count = split};
    CHECK(rhino::values::wide_text(text) == (split == 1UZ ? std::expected<ON_wString, rhino::values::Rhino_error>{L"a"} : std::unexpected{rhino::values::Rhino_error::invalid}));
}

TEST_CASE("Invalid radii and finite nonpositive lengths report different reasons", "[rhino][values]") {
    const auto [value, reason] = GENERATE(table<double, rhino::values::Rhino_error>(
        {{ON_UNSET_VALUE, rhino::values::Rhino_error::invalid},
            {ON_UNSET_POSITIVE_VALUE, rhino::values::Rhino_error::invalid},
            {std::numeric_limits<double>::quiet_NaN(), rhino::values::Rhino_error::invalid},
            {-0.0, rhino::values::Rhino_error::out_of_range},
            {std::nextafter(ON_UNSET_VALUE, 0.0), rhino::values::Rhino_error::out_of_range}}));
    CHECK(rhino::values::positive(value) == std::unexpected{reason});
}

TEST_CASE("An arc follows its local sweep on a displaced plane even with a stale equation", "[rhino][values]") {
    const auto radius = GENERATE(0.25, 3.0, 29.0);
    const auto start = GENERATE(-std::numbers::pi / 2.0, 0.0, std::numbers::pi / 3.0);
    const auto sweep = GENERATE(std::numbers::pi / 6.0, std::numbers::pi, 1.5 * std::numbers::pi);
    const auto arc = rhino::values::arc_of({.plane = displaced, .radius = radius, .angle = {.t0 = start, .t1 = start + sweep}});
    REQUIRE(arc.has_value());
    CHECK_THAT(arc->Length(), Catch::Matchers::WithinAbs(radius * sweep, tolerance));
    const auto middle = start + sweep / 2.0;
    const ON_3dPoint point{3.0, -4.0 + radius * std::cos(middle), 5.0 + radius * std::sin(middle)};
    CHECK_THAT(arc->MidPoint().DistanceTo(point), Catch::Matchers::WithinAbs(0.0, tolerance));
    CHECK_THAT(arc->plane.plane_equation.ValueAt(point), Catch::Matchers::WithinAbs(0.0, tolerance));
}

TEST_CASE("Equal cylinder heights denote an infinite surface while a reversed interval is invalid", "[rhino][values]") {
    const auto equal = rhino::values::cylinder_of({.circle = {.plane = displaced, .radius = 2.5}, .height1 = 3.0, .height2 = 3.0});
    REQUIRE(equal.has_value());
    CHECK_FALSE(equal->IsFinite());
    CHECK(rhino::values::cylinder_of({.circle = {.plane = displaced, .radius = 2.5}, .height1 = 3.0, .height2 = -1.0}) == std::unexpected{rhino::values::Rhino_error::invalid});
}

TEST_CASE("An oversized conversion stops before the SDK count can wrap", "[unit][rhino]") {
    const auto values = std::views::indices(static_cast<std::size_t>(std::numeric_limits<int>::max()) + 1UZ);
    CHECK(rhino::values::simple_array_of(values, [](std::size_t value) static { return static_cast<std::uint8_t>(value); }) == std::unexpected{rhino::values::Rhino_error::out_of_memory});
}
