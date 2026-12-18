#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>
#include <ratio>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "catch2/string_makers.hpp"
#include "rhino/headless_document.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::scene {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr rhino_range separator{.first = 0U, .count = 1U};
constexpr rhino_range minute_separator{.first = 1U, .count = 1U};
constexpr rhino_range suffix{.first = 2U, .count = 1U};
constexpr rhino_range unset{.first = 3U, .count = 5U};

// --- [OPERATIONS] ----------------------------------------------------------------------

const auto measures = [](std::vector<double> radices, const wchar_t* first, const wchar_t* second, const wchar_t* tail) {
    Rows rows{};
    rows.pieces = std::views::zip(radices, std::array{separator, minute_separator}) | std::views::transform([](const auto& row) {
        const auto [radix, mark] = row;
        return rhino_piece{.radix = radix, .separator = mark, .padding = 2, .reserved = 0U};
    }) | std::ranges::to<std::vector>();
    rows.strings = {
        {key_of({}), ON_wString{}}, {key_of(separator), ON_wString{first}}, {key_of(minute_separator), ON_wString{second}}, {key_of(suffix), ON_wString{tail}}, {key_of(unset), ON_wString{L"unset"}}
    };
    return rows;
};

const auto split_format = [](std::uint32_t count, int digits) {
    return rhino_format{
        .factor = 1.0,
        .items = {},
        .pieces = {.first = 0U, .count = count},
        .suffix = suffix,
        .unset = unset,
        .digits = digits,
        .dimension = 0,
        .kind = rhino_format_kind_split,
        .angle = static_cast<rhino_angle_format>(0),
        .reserved = {}
    };
};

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
    const auto rows = measures({60.0, 60.0}, L":", L":", L"");
    const auto seconds = std::chrono::duration<double>{elapsed}.count();
    CAPTURE(seconds);
    CHECK(std::wstring{format(rows, split_format(2U, 1), seconds, std::nullopt).Array()} == expected);
}

TEST_CASE("Invalid split measurements display the designated unset value", "[rhino][format]") {
    const auto value = GENERATE(std::numeric_limits<double>::quiet_NaN(), std::numeric_limits<double>::infinity(), ON_UNSET_VALUE, 1e308);
    const auto rows = measures({60.0}, L":", L"", L"");
    CAPTURE(value);
    CHECK(std::wstring{format(rows, split_format(1U, 1), value, std::nullopt).Array()} == L"unset");
}

TEST_CASE("A leading minus applies to every unit of a mixed measure", "[rhino][format]") {
    const auto [radices, delimiter, inner, tail, written, magnitude] = GENERATE(table<std::vector<double>, const wchar_t*, const wchar_t*, const wchar_t*, const wchar_t*, double>(
        {{{60.0, 60.0}, L":", L":", L"", L"0:00:30.0", 30.0}, {{60.0, 60.0}, L"°", L"′", L"″", L"1°01′01.5″", 3600.0 + 60.0 + 1.5}, {{12.0}, L"'", L"", L"\"", L"2'05.38\"", 2.0 * 12.0 + 5.38}}));
    const bool negative = GENERATE(false, true);
    const auto rows = measures(radices, delimiter, inner, tail);
    const auto text = std::wstring{negative ? L"-" : L""} + written;
    CAPTURE(radices, text);
    const auto parsed = parse(rows, split_format(static_cast<std::uint32_t>(radices.size()), 2), ON_wString{text.c_str()}, std::nullopt);
    REQUIRE(parsed.has_value());
    CHECK_THAT(*parsed, Catch::Matchers::WithinAbs(negative ? -magnitude : magnitude, 1e-10));
}

TEST_CASE("Split parsing refuses negative subparts, malformed numbers and overflow", "[rhino][format]") {
    const auto [radix, written] = GENERATE(table<double, const wchar_t*>({{60.0, L"1:-30"}, {60.0, L"1:abc"}, {60.0, L"1:NaN"}, {60.0, L"1:Inf"}, {1e308, L"2:30"}}));
    const auto rows = measures({radix}, L":", L"", L"");
    CAPTURE(radix, written);
    CHECK(parse(rows, split_format(1U, 1), ON_wString{written}, std::nullopt) == std::unexpected{Parse_error::invalid});
}

TEST_CASE("Division by zero remains distinguishable from a value outside the display scale", "[rhino][format]") {
    const auto [factor, written, reason] = GENERATE(table<double, const wchar_t*, Parse_error>({{100.0, L"7/0%", Parse_error::divide_by_zero}, {1e-300, L"10000000000%", Parse_error::invalid}}));
    CAPTURE(factor, written);
    const auto rows = measures({}, L"", L"", L"%");
    rhino_format shown{};
    shown.factor = factor;
    shown.suffix = suffix;
    shown.kind = rhino_format_kind_number;
    CHECK(parse(rows, shown, ON_wString{written}, std::nullopt) == std::unexpected{reason});
}

TEST_CASE("Regular graduations derive decimal precision from their physical step", "[rhino][format]") {
    const auto [step, digits] = GENERATE(table<double, int>({{2.0, 0}, {0.25, 2}, {0.01, 2}, {0.125, 3}}));
    const auto value = step * GENERATE(-3.0, 0.0, 6.0);
    const auto expected = std::format(L"{:.{}f}", value, digits);
    Rows rows{};
    rows.formats = {
        {.factor = 1.0,
            .items = {},
            .pieces = {},
            .suffix = {},
            .unset = {},
            .digits = -1,
            .dimension = 0,
            .kind = rhino_format_kind_number,
            .angle = static_cast<rhino_angle_format>(0),
            .reserved = {}}
    };
    rows.strings = {{key_of({}), ON_wString{}}};
    CAPTURE(step, value);
    REQUIRE(std::wstring{tick_writer_of(rows, {step, {}, 0U, 0U}, std::nullopt)({.value = value, .index = 0.0}).Array()} == expected);
}

TEST_CASE("Sexagesimal tick precision follows degree, minute and second graduations", "[rhino][format]") {
    const auto [units, value, resolution] = GENERATE(table<double, double, int>({{1.0, 15.0, 0}, {1.0 / 60.0, 15.0 + (7.0 / 60.0), 1}, {0.1 / 3600.0, 15.0 + (7.0 / 60.0) + (29.3 / 3600.0), 3}}));
    Rows rows{};
    rows.formats = {
        {.factor = 1.0,
            .items = {},
            .pieces = {},
            .suffix = {},
            .unset = {},
            .digits = -1,
            .dimension = 0,
            .kind = rhino_format_kind_angle,
            .angle = static_cast<rhino_angle_format>(ON_DimStyle::angle_format::DegMinSec),
            .reserved = {}}
    };
    rows.strings = {{key_of({}), ON_wString{}}};
    ON_DimStyle dimstyle{ON_DimStyle::Default};
    dimstyle.SetAngleFormat(ON_DimStyle::angle_format::DegMinSec);
    dimstyle.SetAngleResolution(resolution);
    ON_wString expected;
    REQUIRE(ON_TextContent::FormatAngleMeasurement(value * std::numbers::pi / 180.0, &dimstyle, nullptr, expected));
    CAPTURE(units, value, resolution);
    REQUIRE(std::wstring{tick_writer_of(rows, {units * std::numbers::pi / 180.0, {}, 0U, 0U}, std::nullopt)({.value = value * std::numbers::pi / 180.0, .index = 0.0}).Array()}
            == std::wstring{expected.Array()});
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
    Rows rows{};
    rows.formats = {
        {.factor = 1.0,
            .items = {},
            .pieces = {},
            .suffix = {},
            .unset = {},
            .digits = -1,
            .dimension = 1,
            .kind = rhino_format_kind_length,
            .angle = static_cast<rhino_angle_format>(0),
            .reserved = {}}
    };
    rows.strings = {{key_of({}), ON_wString{}}};
    const ON_wString label = tick_writer_of(rows, {.step = step * scale, .marks = {}, .format = 0U, .reserved = 0U}, *document())({.value = value * scale, .index = 0.0});
    CAPTURE(step, value, ON_String{label.Array()}.Array());
    CHECK(std::wstring_view{label}.contains(fraction));
    const auto parsed = parse(rows, rows.formats.front(), label, *document());
    REQUIRE(parsed.has_value());
    CHECK_THAT(*parsed, Catch::Matchers::WithinAbs(rounded * scale, ON_ZERO_TOLERANCE));
}

TEST_CASE("Only regularly spaced item labels wrap at the ends of the scale", "[rhino][format]") {
    const auto [marks, index, expected] = GENERATE(table<rhino_range, double, const wchar_t*>({{{}, -7.0, L"blue"}, {{}, 4.0, L"green"}, {{.first = 0U, .count = 1U}, -1.0, L"unset"}}));
    constexpr rhino_range red{.first = 8U, .count = 3U};
    constexpr rhino_range green{.first = 11U, .count = 5U};
    constexpr rhino_range blue{.first = 16U, .count = 4U};
    Rows rows{};
    rows.formats = {
        {.factor = 1.0,
            .items = {.first = 0U, .count = 3U},
            .pieces = {},
            .suffix = {},
            .unset = unset,
            .digits = -1,
            .dimension = 0,
            .kind = rhino_format_kind_item,
            .angle = static_cast<rhino_angle_format>(0),
            .reserved = {}}
    };
    rows.scalars = {{.constant = 1.0, .program = {}}};
    rows.texts = {red, green, blue};
    rows.strings = {{key_of({}), ON_wString{}}, {key_of(red), ON_wString{L"red"}}, {key_of(green), ON_wString{L"green"}}, {key_of(blue), ON_wString{L"blue"}}, {key_of(unset), ON_wString{L"unset"}}};
    CAPTURE(index, marks.count);
    REQUIRE(std::wstring{tick_writer_of(rows, {1.0, marks, 0U, 0U}, std::nullopt)({.value = 912.0, .index = index}).Array()} == expected);
}

TEST_CASE("Item selection ignores letter case and refuses numeric indices", "[rhino][format]") {
    constexpr rhino_range brass{.first = 0U, .count = 5U};
    constexpr rhino_range copper{.first = 5U, .count = 6U};
    const rhino_format shown{
        .factor = 1.0,
        .items = {.first = 0U, .count = 2U},
        .pieces = {},
        .suffix = {},
        .unset = unset,
        .digits = 0,
        .dimension = 0,
        .kind = rhino_format_kind_item,
        .angle = static_cast<rhino_angle_format>(0),
        .reserved = {}
    };
    Rows rows{};
    rows.texts = {brass, copper};
    rows.strings = {{key_of({}), ON_wString{}}, {key_of(brass), ON_wString{L"Brass"}}, {key_of(copper), ON_wString{L"Copper"}}, {key_of(unset), ON_wString{L"unset"}}};
    const auto parsed = parse(rows, shown, ON_wString{L"cOpPeR"}, std::nullopt);
    REQUIRE(parsed.has_value());
    REQUIRE_THAT(*parsed, Catch::Matchers::WithinAbs(1.0, 0.0));
    CHECK(parse(rows, shown, ON_wString{L"1"}, std::nullopt) == std::unexpected{Parse_error::invalid});
}

}
