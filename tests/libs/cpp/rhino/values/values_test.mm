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
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <vector>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/values/pixels.h"
#include "rhino/values/pixels.hpp"
#include "rhino/values/text.hpp"
#include "testing/string_makers.hpp"

// --- [VALUES] --------------------------------------------------------------------------

namespace {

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
    constexpr unsigned pixel_size = 3U;
    const auto bytes = static_cast<std::size_t>(width) * pixel_size;
    const auto stride = bytes + 2UZ;
    std::vector<std::byte> storage(stride * static_cast<std::size_t>(height), std::byte{0xFF});
    const rhino_pixels pixels{
        .data = storage.data(),
        .length = storage.size(),
        .stride = stride,
        .region = {.x = 0, .y = 0, .width = width, .height = height},
        .format = {},
        .pixel_size = pixel_size,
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
        CAPTURE(width, height, bottom, index);
        const auto pixels_and_padding = std::span{storage}.subspan(static_cast<std::size_t>(index) * stride, stride);
        const auto ink = static_cast<std::byte>(bottom ? height - 1 - index : index);
        CHECK_THAT(pixels_and_padding.first(bytes), Catch::Matchers::RangeEquals(std::views::repeat(ink, bytes)));
        CHECK_THAT(pixels_and_padding.subspan(bytes), Catch::Matchers::RangeEquals(std::views::repeat(std::byte{0xFF}, stride - bytes)));
    });
}

TEST_CASE("A final row lends exactly when the buffer reaches its last byte", "[rhino][values]") {
    const auto [length, expected] =
        GENERATE(table<std::size_t, std::expected<std::size_t, rhino::values::Rhino_error>>({{23UZ, std::unexpected{rhino::values::Rhino_error::out_of_range}}, {24UZ, 2UZ}}));
    std::vector<std::byte> storage(length);
    const rhino_pixels pixels{
        .data = storage.data(), .length = storage.size(), .stride = 12U, .region = {.x = 0, .y = 0, .width = 3, .height = 2}, .format = {}, .pixel_size = 4U, .bottom_up = true, .reserved = {}
    };
    CAPTURE(length);
    CHECK(rhino::values::rows_of(pixels).transform([](const auto& rows) static { return std::ranges::size(rows); }) == expected);
}

TEST_CASE("ARGB opacity complements Rhino transparency without permuting color channels", "[rhino][values]") {
    const auto alpha = GENERATE(0, 1, 127, 128, 254, 255);
    const auto argb = (static_cast<std::uint32_t>(alpha) << 24U) | 0x12AB34U;
    const auto color = rhino::values::color_of({.argb = argb});
    CHECK(std::array<int, 4>{color.Red(), color.Green(), color.Blue(), color.Alpha()} == std::array{18, 171, 52, 255 - alpha});
    CHECK(rhino::values::argb_of(ON_Color{18, 171, 52, 255 - alpha}) == argb);
}

TEST_CASE("A malformed code point loses only itself while earlier UTF-16 rows remain readable", "[rhino][values]") {
    rhino::values::Text_rows rows;
    ON_wString input{L"水?🦏"};
    input.SetAt(1, static_cast<wchar_t>(0x110000));
    const auto first = rows.try_view(input);
    REQUIRE(first.has_value());
    const std::wstring long_row(8192U, L'Ω');
    const auto later = rows.try_view(std::wstring_view{long_row});
    REQUIRE(later.has_value());
    REQUIRE(later->count == long_row.size());
    constexpr std::u16string_view repaired = u"水�🦏";
    const auto units = rhino::values::elements_of(first->units, first->count);
    REQUIRE(units.has_value());
    CHECK_THAT(*units, Catch::Matchers::RangeEquals(repaired));
    const auto decoded = rhino::values::wide_text(*first);
    REQUIRE(decoded.has_value());
    CHECK(rhino::values::view_of(*decoded) == L"水�🦏");
}

TEST_CASE("Counted text preserves zeros and terminated arguments reject them within the stated length", "[rhino][values]") {
    constexpr std::array<std::uint16_t, 3> units{u'a', u'\0', u'b'};
    const rhino_text text{.units = units.data(), .count = units.size()};
    const auto decoded = rhino::values::wide_text(text);
    REQUIRE(decoded.has_value());
    CHECK(rhino::values::view_of(*decoded) == std::wstring_view{L"a\0b", units.size()});
    CHECK(rhino::values::terminated_text({.units = units.data(), .count = 1UZ}) == ON_wString{L"a"});
    CHECK(rhino::values::terminated_text({.units = units.data(), .count = 2UZ}) == std::unexpected{rhino::values::Rhino_error::invalid});
    CHECK(rhino::values::terminated_text(text) == std::unexpected{rhino::values::Rhino_error::invalid});
}

TEST_CASE("UTF-16 rows round-trip Rhino wide text, join the surrogate halves its macOS calls return and keep empty rows addressable", "[rhino][values]") {
    rhino::values::Text_rows rows;
    const ON_wString source{L"a🦏水"};
    const auto encoded = rows.try_view(source);
    REQUIRE(encoded.has_value());
    const auto units = rhino::values::elements_of(encoded->units, encoded->count);
    REQUIRE(units.has_value());
    CHECK_THAT(*units, Catch::Matchers::RangeEquals(std::u16string_view{u"a🦏水"}));
    CHECK(rhino::values::wide_text(*encoded) == source);
    constexpr std::array<wchar_t, 2> halves{0xD83E, 0xDD8F};
    CHECK(rows.try_units(std::wstring_view{halves.data(), halves.size()}).transform([](std::span<const std::uint16_t> joined) static { return std::ranges::equal(joined, std::u16string_view{u"🦏"}); })
          == true);
    const auto empty = rows.try_view(std::wstring_view{});
    REQUIRE(empty.has_value());
    CHECK(empty->units != nullptr);
    CHECK(empty->count == 0UZ);
    CHECK(rhino::values::wide_text(*empty) == ON_wString{});
}

TEST_CASE("A lone surrogate from managed text decodes to one replacement character", "[rhino][values]") {
    constexpr std::array<std::uint16_t, 3> units{u'a', 0xD83DU, u'b'};
    const auto decoded = rhino::values::wide_text({.units = units.data(), .count = units.size()});
    REQUIRE(decoded.has_value());
    CHECK(rhino::values::view_of(*decoded) == L"a\uFFFDb");
}

TEST_CASE("A refusal thrown inside a boundary reaches the caller as its own status", "[rhino][values]") {
    const auto refusal = GENERATE(rhino::values::Rhino_error::declined, rhino::values::Rhino_error::out_of_range, rhino::values::Rhino_error::out_of_memory);
    CAPTURE(refusal);
    const auto status = rhino::values::boundary([refusal] [[noreturn]] -> std::expected<void, rhino::values::Rhino_error> { throw std::bad_expected_access<rhino::values::Rhino_error>{refusal}; });
    CHECK(status == rhino::values::status_of(refusal));
}

TEST_CASE("Invalid radii and finite nonpositive lengths report different reasons", "[rhino][values]") {
    const auto [value, expected] = GENERATE(table<double, std::expected<double, rhino::values::Rhino_error>>(
        {{ON_UNSET_VALUE, std::unexpected{rhino::values::Rhino_error::invalid}},
            {ON_UNSET_POSITIVE_VALUE, std::unexpected{rhino::values::Rhino_error::invalid}},
            {std::numeric_limits<double>::quiet_NaN(), std::unexpected{rhino::values::Rhino_error::invalid}},
            {-0.0, std::unexpected{rhino::values::Rhino_error::out_of_range}},
            {std::nextafter(ON_UNSET_VALUE, 0.0), std::unexpected{rhino::values::Rhino_error::out_of_range}},
            {std::numeric_limits<double>::denorm_min(), std::numeric_limits<double>::denorm_min()}}));
    CHECK(rhino::values::positive(value) == expected);
}

TEST_CASE("An arc follows its local sweep on a displaced plane even with a stale equation", "[rhino][values]") {
    constexpr double radius = 3.0;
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

TEST_CASE("Cylinder heights cross in their stated order, equal ones included, while a reversed interval is invalid", "[rhino][values]") {
    const auto [heights, decoded] = GENERATE(table<std::array<double, 2>, std::expected<std::array<double, 2>, rhino::values::Rhino_error>>(
        {{{3.0, 3.0}, std::array{3.0, 3.0}}, {{-1.0, 3.0}, std::array{-1.0, 3.0}}, {{3.0, -1.0}, std::unexpected{rhino::values::Rhino_error::invalid}}}));
    CAPTURE(heights);
    const auto cylinder = rhino::values::cylinder_of({.circle = {.plane = displaced, .radius = 2.5}, .height1 = heights[0], .height2 = heights[1]});
    CHECK(cylinder.transform([](const ON_Cylinder& held) static { return std::array{held.height[0], held.height[1]}; }) == decoded);
}

TEST_CASE("An oversized conversion stops before the SDK count can wrap", "[unit][rhino]") {
    const auto values = std::views::indices(static_cast<std::size_t>(std::numeric_limits<int>::max()) + 1UZ);
    CHECK(rhino::values::simple_array_of(values, [](std::size_t value) static { return static_cast<std::uint8_t>(value); }) == std::unexpected{rhino::values::Rhino_error::out_of_range});
}
