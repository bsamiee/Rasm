#include <algorithm>
#include <array>
#include <chrono>
#include <cstdint>
#include <expected>
#include <format>
#include <limits>
#include <optional>
#include <ratio>
#include <span>
#include <utility>

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include "rhino/identities.h"
#include "rhino/text.hxx"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/rows.hxx"
#include "rhino/widgets/primitives/rulers.hxx"
#include "rhino/widgets/text/formats.hxx"
#include "rhino/widgets/text/lettering.hxx"
#include "rhino_host/headless_document.hxx"
#include "testing/string_makers.hxx"

namespace rhino::widgets {

namespace {

// --- [FIXTURES] ------------------------------------------------------------------------

struct Piece {
    double radix;
    const wchar_t* separator;
};

struct Shown {
    rhino_format_kind kind;
    int digits{1};
    double factor{1.0};
    const wchar_t* suffix{L""};
    std::span<const Piece> pieces{};
    std::span<const wchar_t* const> items{};
};

constexpr std::array clock_pieces{Piece{.radix = 60.0, .separator = L":"}, Piece{.radix = 60.0, .separator = L":"}};
constexpr std::span<const Piece> minute_pieces = std::span{clock_pieces}.first<1>();
constexpr std::array arc_pieces{Piece{.radix = 60.0, .separator = L"°"}, Piece{.radix = 60.0, .separator = L"′"}};
constexpr std::array foot_pieces{Piece{.radix = 12.0, .separator = L"'"}};
constexpr std::array overflowing_pieces{Piece{.radix = 1e308, .separator = L":"}};
constexpr std::array metals{L"Brass", L"Copper", L"Zinc"};

auto rows_of(const Shown& shown) -> Rows {
    Rows rows{};
    const auto text = [&rows](const wchar_t* characters) {
        const rhino_range range{.first = static_cast<std::uint32_t>(rows.strings.size()), .count = 1U};
        rows.strings.try_emplace(range_key(range), characters);
        return range;
    };
    std::ranges::for_each(shown.pieces, [&](const Piece& piece) { rows.pieces.push_back({.radix = piece.radix, .separator = text(piece.separator), .padding = 2}); });
    std::ranges::for_each(shown.items, [&](const wchar_t* item) { rows.texts.push_back(text(item)); });
    rows.formats.push_back(
        {.factor = shown.factor,
            .items = {.count = static_cast<std::uint32_t>(rows.texts.size())},
            .pieces = {.count = static_cast<std::uint32_t>(rows.pieces.size())},
            .suffix = text(shown.suffix),
            .unset = text(L"unset"),
            .digits = shown.digits,
            .kind = shown.kind});
    return rows;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [VALUES]

TEST_CASE("Rounding an elapsed time carries into minutes and hours without leaving a negative zero", "[rhino][format]") {
    const int boundary = GENERATE(0, 30'000, 60'000, 3'600'000, 3'723'400, 90'000'000);
    const int offset = GENERATE(-51, -49, 0, 49, 51);
    const int sign = GENERATE(-1, 1);
    const std::chrono::milliseconds elapsed{sign * (boundary + offset)};
    CAPTURE(elapsed.count());
    const std::chrono::hh_mm_ss parts{std::chrono::round<std::chrono::duration<int, std::deci>>(elapsed)};
    const auto expected = std::format(L"{}{}:{:02}:{:02}.{}", parts.is_negative() ? L"-" : L"", parts.hours().count(), parts.minutes().count(), parts.seconds().count(), parts.subseconds().count());
    const auto rows = rows_of({.kind = rhino_format_kind_split, .pieces = clock_pieces});
    const auto actual = format(rows, rows.formats.front(), std::chrono::duration<double>{elapsed}.count(), std::nullopt);
    CHECK(values::wide_view(actual) == expected);
}

TEST_CASE("A measurement without a value or past what can be rounded shows the unset text", "[rhino][format]") {
    const auto value = GENERATE(std::numeric_limits<double>::quiet_NaN(), std::numeric_limits<double>::infinity(), ON_UNSET_VALUE, 1e308);
    CAPTURE(value);
    const auto rows = rows_of({.kind = rhino_format_kind_split, .pieces = clock_pieces});
    const auto actual = format(rows, rows.formats.front(), value, std::nullopt);
    CHECK(values::wide_view(actual) == L"unset");
}

TEST_CASE("A leading minus applies to every unit of a mixed measure", "[rhino][format]") {
    const auto [suffix, pieces, written, magnitude] = GENERATE(table<const wchar_t*, std::span<const Piece>, const wchar_t*, double>(
        {{L"", clock_pieces, L"0:00:30.0", 30.0}, {L"″", arc_pieces, L"1°01′01.5″", 3600.0 + 60.0 + 1.5}, {L"\"", foot_pieces, L"2'05.38\"", 2.0 * 12.0 + 5.38}}));
    const bool negative = GENERATE(false, true);
    CAPTURE(written, negative);
    const auto rows = rows_of({.kind = rhino_format_kind_split, .digits = 2, .suffix = suffix, .pieces = pieces});
    const auto parsed = parse(rows, rows.formats.front(), ON_wString{negative ? L"-" : L""} + written, std::nullopt);
    REQUIRE(parsed.has_value());
    CHECK_THAT(*parsed, Catch::Matchers::WithinAbs(negative ? -magnitude : magnitude, 1e-10));
}

TEST_CASE("Text that states no value is refused with the reason its field shows", "[rhino][format]") {
    const auto [shown, written, reason] = GENERATE(table<Shown, const wchar_t*, Parse_error>(
        {{{.kind = rhino_format_kind_split, .pieces = minute_pieces}, L"1:-30", Parse_error::invalid},
            {{.kind = rhino_format_kind_split, .pieces = minute_pieces}, L"1:abc", Parse_error::invalid},
            {{.kind = rhino_format_kind_split, .pieces = minute_pieces}, L"1:NaN", Parse_error::invalid},
            {{.kind = rhino_format_kind_split, .pieces = minute_pieces}, L"1:Inf", Parse_error::invalid},
            {{.kind = rhino_format_kind_split, .pieces = overflowing_pieces}, L"2:30", Parse_error::invalid},
            {{.kind = rhino_format_kind_number, .factor = 100.0, .suffix = L"%"}, L"7/0%", Parse_error::divide_by_zero},
            {{.kind = rhino_format_kind_number, .factor = 1e-300, .suffix = L"%"}, L"10000000000%", Parse_error::invalid}}));
    CAPTURE(written);
    const auto rows = rows_of(shown);
    CHECK(parse(rows, rows.formats.front(), ON_wString{written}, std::nullopt) == std::unexpected{reason});
}

TEST_CASE("Item selection ignores letter case and refuses numeric indices", "[rhino][format]") {
    const auto rows = rows_of({.kind = rhino_format_kind_item, .items = metals});
    CHECK(parse(rows, rows.formats.front(), ON_wString{L"cOpPeR"}, std::nullopt) == 1.0);
    CHECK(parse(rows, rows.formats.front(), ON_wString{L"1"}, std::nullopt) == std::unexpected{Parse_error::invalid});
}

// --- [TICKS]

TEST_CASE("Regular graduations write as many decimals as their step has", "[rhino][format]") {
    const auto [step, digits] = GENERATE(table<double, int>({{2.0, 0}, {0.25, 2}, {0.01, 2}, {0.125, 3}}));
    const auto value = step * GENERATE(-3.0, 0.0, 6.0);
    CAPTURE(step, value);
    const auto rows = rows_of({.kind = rhino_format_kind_number, .digits = -1});
    const auto actual = tick_writer_of(rows, {.step = step}, std::nullopt)({.value = value, .index = 0.0});
    CHECK(values::wide_view(actual) == std::format(L"{:.{}f}", value, digits));
}

TEST_CASE("Sexagesimal tick precision follows degree, minute and second graduations", "[rhino][format]") {
    const auto [units, value, resolution] = GENERATE(table<double, double, int>({{1.0, 15.0, 0}, {1.0 / 60.0, 15.0 + (7.0 / 60.0), 1}, {0.1 / 3600.0, 15.0 + (7.0 / 60.0) + (29.3 / 3600.0), 3}}));
    CAPTURE(units, value, resolution);
    auto rows = rows_of({.kind = rhino_format_kind_angle, .digits = -1});
    rows.formats.front().angle = static_cast<rhino_angle_format>(ON_DimStyle::angle_format::DegMinSec);
    ON_DimStyle dimstyle{ON_DimStyle::Default};
    dimstyle.SetAngleFormat(ON_DimStyle::angle_format::DegMinSec);
    dimstyle.SetAngleResolution(resolution);
    ON_wString expected;
    const double angle = ON_RadiansFromDegrees(value);
    REQUIRE(ON_TextContent::FormatAngleMeasurement(angle, &dimstyle, nullptr, expected));
    const auto actual = tick_writer_of(rows, {.step = ON_RadiansFromDegrees(units)}, std::nullopt)({.value = angle, .index = 0.0});
    CHECK(values::wide_view(actual) == values::wide_view(expected));
}

TEST_CASE_METHOD(test::Headless_document, "Fractional labels retain the denominator of a binary step in displayed units", test::Headless_document::tags) {
    REQUIRE(ready());
    const auto [mode, model, step, value, rounded, fraction] = GENERATE(table<ON::OBSOLETE_DistanceDisplayMode, ON::LengthUnitSystem, double, double, double, const wchar_t*>(
        {{ON::OBSOLETE_DistanceDisplayMode::Fractional, ON::LengthUnitSystem::Inches, 1.0 / 8.0, 11.0 / 8.0, 11.0 / 8.0, L"1 3/8"},
            {ON::OBSOLETE_DistanceDisplayMode::Fractional, ON::LengthUnitSystem::Centimeters, 0.2, 0.6, 19.0 / 32.0, L"19/32"},
            {ON::OBSOLETE_DistanceDisplayMode::FeetInches, ON::LengthUnitSystem::Feet, 1.0 / 8.0, 5.24, 5.25, L"5 1/4"},
            {ON::OBSOLETE_DistanceDisplayMode::FeetInches, ON::LengthUnitSystem::Millimeters, 1.0 / 8.0, 5.24, 5.25, L"5 1/4"}}));
    CAPTURE(+std::to_underlying(model), step, value);
    const double scale = mode == ON::OBSOLETE_DistanceDisplayMode::FeetInches ? ON::UnitScale(ON::LengthUnitSystem::Inches, model) : 1.0;
    ON_3dmUnitsAndTolerances units{document()->Properties().ModelUnitsAndTolerances()};
    units.m_unit_system = model;
    units.SetDistanceDisplayMode(mode);
    document()->Properties().SetModelUnitsAndTolerances(units);
    auto rows = rows_of({.kind = rhino_format_kind_length, .digits = -1});
    rows.formats.front().dimension = 1;
    const ON_wString label = tick_writer_of(rows, {.step = step * scale}, *document())({.value = value * scale, .index = 0.0});
    CHECK(values::wide_view(label).contains(fraction));
    const auto parsed = parse(rows, rows.formats.front(), label, *document());
    REQUIRE(parsed.has_value());
    CHECK_THAT(*parsed, Catch::Matchers::WithinAbs(rounded * scale, ON_ZERO_TOLERANCE));
}

TEST_CASE("Only regularly spaced item labels wrap at the ends of the scale", "[rhino][format]") {
    const auto [marks, index, expected] = GENERATE(table<rhino_range, double, const wchar_t*>({{{}, -7.0, L"Zinc"}, {{}, 4.0, L"Copper"}, {{.count = 1U}, -1.0, L"unset"}}));
    CAPTURE(index, marks.count);
    auto rows = rows_of({.kind = rhino_format_kind_item, .digits = -1, .items = metals});
    rows.scalars = {{.constant = 1.0}};
    const auto actual = tick_writer_of(rows, {.step = 1.0, .marks = marks}, std::nullopt)({.value = 912.0, .index = index});
    CHECK(values::wide_view(actual) == expected);
}

}
