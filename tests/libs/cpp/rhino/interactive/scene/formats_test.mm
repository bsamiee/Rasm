#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <limits>
#include <optional>
#include <ratio>
#include <span>
#include <string_view>
#include <utility>

#include "catch2/string_makers.hpp"
#include "rhino/headless_document.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/lettering.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::scene {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Piece {
    double radix;
    const wchar_t* separator;
};

struct Format_text {
    const wchar_t* suffix{L""};
    const wchar_t* unset{L""};
    std::span<const Piece> pieces{};
    std::span<const wchar_t* const> items{};
};

constexpr std::array clock_pieces{Piece{.radix = 60.0, .separator = L":"}, Piece{.radix = 60.0, .separator = L":"}};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto rows_of(rhino_format_kind kind, int digits, Format_text written = {}) -> Rows {
    Rows rows{};
    values::Text_rows encoding;
    auto first = 0U;
    const auto text = [&](const wchar_t* characters) {
        const auto units = encoding.try_units(std::wstring_view{characters});
        REQUIRE(units.has_value());
        const auto count = static_cast<std::uint32_t>(units->size());
        const rhino_range range{.first = first, .count = count};
        first += count;
        rows.strings.try_emplace(key_of(range), characters);
        return range;
    };
    rows.strings.try_emplace(key_of({}), ON_wString{});
    rows.pieces.reserve(written.pieces.size());
    std::ranges::for_each(written.pieces, [&](const Piece& piece) { rows.pieces.push_back({.radix = piece.radix, .separator = text(piece.separator), .padding = 2, .reserved = 0U}); });
    rows.texts.reserve(written.items.size());
    std::ranges::for_each(written.items, [&](const wchar_t* item) { rows.texts.push_back(text(item)); });
    rows.formats.push_back(
        {.factor = 1.0,
            .items = {.first = 0U, .count = static_cast<std::uint32_t>(rows.texts.size())},
            .pieces = {.first = 0U, .count = static_cast<std::uint32_t>(rows.pieces.size())},
            .suffix = text(written.suffix),
            .unset = text(written.unset),
            .digits = digits,
            .dimension = 0,
            .kind = kind,
            .angle = {},
            .reserved = {}});
    return rows;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Rounding an elapsed time carries into minutes and hours without leaving a negative zero", "[rhino][format]") {
    const int boundary = GENERATE(0, 30'000, 60'000, 3'600'000, 3'723'400, 90'000'000);
    const int offset = GENERATE(-51, -49, 0, 49, 51);
    const int sign = GENERATE(-1, 1);
    const std::chrono::milliseconds elapsed{sign * (boundary + offset)};
    const auto rounded = std::chrono::round<std::chrono::duration<int, std::deci>>(elapsed);
    const std::chrono::hh_mm_ss parts{rounded};
    const auto expected = std::format(L"{}{}:{:02}:{:02}.{}", parts.is_negative() ? L"-" : L"", parts.hours().count(), parts.minutes().count(), parts.seconds().count(), parts.subseconds().count());
    const auto rows = rows_of(rhino_format_kind_split, 1, {.unset = L"unset", .pieces = clock_pieces});
    const auto seconds = std::chrono::duration<double>{elapsed}.count();
    CAPTURE(seconds);
    const auto actual = format(rows, rows.formats.front(), seconds, std::nullopt);
    CHECK(values::view_of(actual) == expected);
}

TEST_CASE("Invalid split measurements display the designated unset value", "[rhino][format]") {
    const auto value = GENERATE(std::numeric_limits<double>::quiet_NaN(), std::numeric_limits<double>::infinity(), ON_UNSET_VALUE, 1e308);
    const auto rows = rows_of(rhino_format_kind_split, 1, {.unset = L"unset", .pieces = std::span{clock_pieces}.first<1>()});
    CAPTURE(value);
    const auto actual = format(rows, rows.formats.front(), value, std::nullopt);
    CHECK(values::view_of(actual) == L"unset");
}

TEST_CASE("A leading minus applies to every unit of a mixed measure", "[rhino][format]") {
    static constexpr std::array angles{Piece{.radix = 60.0, .separator = L"°"}, Piece{.radix = 60.0, .separator = L"′"}};
    static constexpr std::array lengths{Piece{.radix = 12.0, .separator = L"'"}};
    const auto [pieces, tail, written, magnitude] = GENERATE(table<std::span<const Piece>, const wchar_t*, const wchar_t*, double>(
        {{clock_pieces, L"", L"0:00:30.0", 30.0}, {angles, L"″", L"1°01′01.5″", 3600.0 + 60.0 + 1.5}, {lengths, L"\"", L"2'05.38\"", 2.0 * 12.0 + 5.38}}));
    const bool negative = GENERATE(false, true);
    const auto rows = rows_of(rhino_format_kind_split, 2, {.suffix = tail, .unset = L"unset", .pieces = pieces});
    const ON_wString text = ON_wString{negative ? L"-" : L""} + written;
    CAPTURE(written, negative);
    const auto parsed = parse(rows, rows.formats.front(), text, std::nullopt);
    REQUIRE(parsed.has_value());
    CHECK_THAT(*parsed, Catch::Matchers::WithinAbs(negative ? -magnitude : magnitude, 1e-10));
}

TEST_CASE("Split parsing refuses negative subparts, malformed numbers and overflow", "[rhino][format]") {
    const auto [radix, written] = GENERATE(table<double, const wchar_t*>({{60.0, L"1:-30"}, {60.0, L"1:abc"}, {60.0, L"1:NaN"}, {60.0, L"1:Inf"}, {1e308, L"2:30"}}));
    const auto rows = rows_of(rhino_format_kind_split, 1, {.unset = L"unset", .pieces = std::array{Piece{.radix = radix, .separator = L":"}}});
    CAPTURE(radix, written);
    CHECK(parse(rows, rows.formats.front(), ON_wString{written}, std::nullopt) == std::unexpected{Parse_error::invalid});
}

TEST_CASE("Division by zero remains distinguishable from a value outside the display scale", "[rhino][format]") {
    const auto [factor, written, reason] = GENERATE(table<double, const wchar_t*, Parse_error>({{100.0, L"7/0%", Parse_error::divide_by_zero}, {1e-300, L"10000000000%", Parse_error::invalid}}));
    CAPTURE(factor, written);
    auto rows = rows_of(rhino_format_kind_number, 0, {.suffix = L"%"});
    rows.formats.front().factor = factor;
    CHECK(parse(rows, rows.formats.front(), ON_wString{written}, std::nullopt) == std::unexpected{reason});
}

TEST_CASE("Regular graduations derive decimal precision from their physical step", "[rhino][format]") {
    const auto [step, digits] = GENERATE(table<double, int>({{2.0, 0}, {0.25, 2}, {0.01, 2}, {0.125, 3}}));
    const auto value = step * GENERATE(-3.0, 0.0, 6.0);
    const auto expected = std::format(L"{:.{}f}", value, digits);
    const auto rows = rows_of(rhino_format_kind_number, -1);
    CAPTURE(step, value);
    const auto actual = tick_writer_of(rows, {.step = step, .marks = {}, .format = 0U, .reserved = 0U}, std::nullopt)({.value = value, .index = 0.0});
    REQUIRE(values::view_of(actual) == expected);
}

TEST_CASE("Sexagesimal tick precision follows degree, minute and second graduations", "[rhino][format]") {
    const auto [units, value, resolution] = GENERATE(table<double, double, int>({{1.0, 15.0, 0}, {1.0 / 60.0, 15.0 + (7.0 / 60.0), 1}, {0.1 / 3600.0, 15.0 + (7.0 / 60.0) + (29.3 / 3600.0), 3}}));
    auto rows = rows_of(rhino_format_kind_angle, -1);
    rows.formats.front().angle = static_cast<rhino_angle_format>(ON_DimStyle::angle_format::DegMinSec);
    ON_DimStyle dimstyle{ON_DimStyle::Default};
    dimstyle.SetAngleFormat(ON_DimStyle::angle_format::DegMinSec);
    dimstyle.SetAngleResolution(resolution);
    ON_wString expected;
    const double angle = ON_RadiansFromDegrees(value);
    REQUIRE(ON_TextContent::FormatAngleMeasurement(angle, &dimstyle, nullptr, expected));
    CAPTURE(units, value, resolution);
    const auto actual = tick_writer_of(rows, {.step = ON_RadiansFromDegrees(units), .marks = {}, .format = 0U, .reserved = 0U}, std::nullopt)({.value = angle, .index = 0.0});
    REQUIRE(values::view_of(actual) == values::view_of(expected));
}

TEST_CASE_METHOD(test::Headless_document, "Fractional labels retain the denominator of a binary step in displayed units", "[rhino][format]") {
    REQUIRE(ready());
    const auto [mode, model, step, value, rounded, fraction] = GENERATE(table<ON::OBSOLETE_DistanceDisplayMode, ON::LengthUnitSystem, double, double, double, const wchar_t*>(
        {{ON::OBSOLETE_DistanceDisplayMode::Fractional, ON::LengthUnitSystem::Inches, 1.0 / 8.0, 11.0 / 8.0, 11.0 / 8.0, L"1 3/8"},
            {ON::OBSOLETE_DistanceDisplayMode::Fractional, ON::LengthUnitSystem::Centimeters, 0.2, 0.6, 19.0 / 32.0, L"19/32"},
            {ON::OBSOLETE_DistanceDisplayMode::FeetInches, ON::LengthUnitSystem::Feet, 1.0 / 8.0, 5.24, 5.25, L"5 1/4"},
            {ON::OBSOLETE_DistanceDisplayMode::FeetInches, ON::LengthUnitSystem::Millimeters, 1.0 / 8.0, 5.24, 5.25, L"5 1/4"}}));
    const double scale = mode == ON::OBSOLETE_DistanceDisplayMode::FeetInches ? ON::UnitScale(ON::LengthUnitSystem::Inches, model) : 1.0;
    ON_3dmUnitsAndTolerances units{document()->Properties().ModelUnitsAndTolerances()};
    units.m_unit_system = model;
    units.SetDistanceDisplayMode(mode);
    document()->Properties().SetModelUnitsAndTolerances(units);
    auto rows = rows_of(rhino_format_kind_length, -1);
    rows.formats.front().dimension = 1;
    const ON_wString label = tick_writer_of(rows, {.step = step * scale, .marks = {}, .format = 0U, .reserved = 0U}, *document())({.value = value * scale, .index = 0.0});
    CAPTURE(step, value, ON_String{label.Array()}.Array());
    CHECK(values::view_of(label).contains(fraction));
    const auto parsed = parse(rows, rows.formats.front(), label, *document());
    REQUIRE(parsed.has_value());
    CHECK_THAT(*parsed, Catch::Matchers::WithinAbs(rounded * scale, ON_ZERO_TOLERANCE));
}

TEST_CASE("Only regularly spaced item labels wrap at the ends of the scale", "[rhino][format]") {
    const auto [marks, index, expected] = GENERATE(table<rhino_range, double, const wchar_t*>({{{}, -7.0, L"blue"}, {{}, 4.0, L"green"}, {{.first = 0U, .count = 1U}, -1.0, L"unset"}}));
    const std::array items{L"red", L"green", L"blue"};
    auto rows = rows_of(rhino_format_kind_item, -1, {.unset = L"unset", .items = items});
    rows.scalars = {{.constant = 1.0, .program = {}}};
    CAPTURE(index, marks.count);
    const auto actual = tick_writer_of(rows, {.step = 1.0, .marks = marks, .format = 0U, .reserved = 0U}, std::nullopt)({.value = 912.0, .index = index});
    REQUIRE(values::view_of(actual) == expected);
}

TEST_CASE("Item selection ignores letter case and refuses numeric indices", "[rhino][format]") {
    const std::array items{L"Brass", L"Copper"};
    const auto rows = rows_of(rhino_format_kind_item, 0, {.unset = L"unset", .items = items});
    const auto& shown = rows.formats.front();
    const auto parsed = parse(rows, shown, ON_wString{L"cOpPeR"}, std::nullopt);
    REQUIRE(parsed.has_value());
    REQUIRE_THAT(*parsed, Catch::Matchers::WithinAbs(1.0, 0.0));
    CHECK(parse(rows, shown, ON_wString{L"1"}, std::nullopt) == std::unexpected{Parse_error::invalid});
}

}
