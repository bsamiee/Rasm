#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "rhino/display/lists.h"
#include "rhino/display/lists.hpp"
#include "rhino/display/state.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::display {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto units_of(std::optional<const CRhinoDoc&> document) -> ON_3dmUnitsAndTolerances {
    return document ? document->Properties().ModelUnitsAndTolerances() : ON_3dmUnitsAndTolerances::Millimeters;
}

auto dimstyle_of(std::optional<const CRhinoDoc&> document) -> const ON_DimStyle& {
    return document ? static_cast<const ON_DimStyle&>(document->m_dimstyle_table.CurrentDimStyle()) : ON_DimStyle::Default;
}

// --- [DIGITS]

auto decimal(double base) {
    return [base](int places) { return std::pow(base, -places); };
}

auto sexagesimal(int places) -> double { return places <= 0 ? 1.0 : places == 1 ? 1.0 / 60.0 : 1.0 / (3600.0 * std::pow(10.0, places - 2)); }

auto places_of(double value, int deepest, std::invocable<int> auto place) -> int {
    const auto rounded = [value, &place](int places) { return std::round(value / place(places)) * place(places); };
    const double exact = rounded(deepest);
    const double tolerance = std::max(0.5 * place(deepest), ON_SQRT_EPSILON * std::fabs(value));
    const auto places = std::views::iota(0, std::max(deepest, 0) + 1);
    const auto found = std::ranges::find_if(places, [&](int held) { return std::fabs(rounded(held) - exact) <= tolerance; });
    return found == places.end() ? std::max(deepest, 0) : *found;
}

auto arc_digits_of(ON_DimStyle::angle_format display, double step) -> int {
    switch (display) {
    case ON_DimStyle::angle_format::DecimalDegrees:
        return places_of(step * ON_RADIANS_TO_DEGREES, 6, decimal(10.0));
    case ON_DimStyle::angle_format::DegMinSec:
        return places_of(step * ON_RADIANS_TO_DEGREES, 6, sexagesimal);
    case ON_DimStyle::angle_format::Radians:
        return places_of(step, 6, decimal(10.0));
    case ON_DimStyle::angle_format::Grads:
        return places_of(step * 200.0 / ON_PI, 6, decimal(10.0));
    }
    unreachable_enumerator();
}

auto digits_of(const RasmRhinoFormat& shown, double step, std::optional<const CRhinoDoc&> document) -> int {
    switch (shown.kind) {
    case RasmRhinoFormatKindLength: {
        const ON::OBSOLETE_DistanceDisplayMode display = units_of(document).DistanceDisplayMode();
        return places_of(step, 7, decimal(shown.dimension <= 1 && display != ON::OBSOLETE_DistanceDisplayMode::Decimal ? 2.0 : 10.0));
    }
    case RasmRhinoFormatKindAngle:
        return arc_digits_of(ON_DimStyle::AngleFormatFromUnsigned(shown.angle), step);
    case RasmRhinoFormatKindNumber:
        return places_of(step * shown.factor, 7, decimal(10.0));
    case RasmRhinoFormatKindSplit:
        return places_of(step, 7, decimal(10.0));
    case RasmRhinoFormatKindItem:
        return shown.digits;
    }
    unreachable_enumerator();
}

// --- [NUMBERS]

auto number_text(double value, int digits, std::optional<const CRhinoDoc&> document) -> ON_wString {
    const bool stated = digits >= 0;
    ON_wString text;
    ON_TextContent::FormatLength(value,
                                 ON_DimStyle::LengthDisplay::ModelUnits,
                                 0.0,
                                 stated ? digits : units_of(document).DistanceDisplayPrecision(),
                                 stated ? ON_DimStyle::suppress_zero::None : ON_DimStyle::suppress_zero::SuppressTrailing,
                                 false,
                                 dimstyle_of(document).DecimalSeparator(),
                                 text);
    return text;
}

template <std::invocable<const wchar_t*, int, ON_ParseSettings*, double*> Parser>
auto parse_with(const ON_wString& text, Parser parser) -> std::expected<double, ParseError> {
    ON_ParseSettings results = ON_ParseSettings::FalseSettings;
    double value = ON_UNSET_VALUE;
    const int length = text.Length();
    const int count = length == 0 ? 0 : std::invoke(parser, text.Array(), length, &results, &value);
    return results.ParseDivideByZeroError()                                                               ? std::unexpected{ParseError::DivideByZero}
           : results.ParseOverflowError()                                                                 ? std::unexpected{ParseError::Overflow}
           : results.ParseInvalidExpressionError() || count <= 0 || count != length || !ON_IsValid(value) ? std::unexpected{ParseError::Invalid}
                                                                                                          : std::expected<double, ParseError>{value};
}

auto number_value(const ON_wString& text, const ON_ParseSettings& settings) -> std::expected<double, ParseError> {
    return parse_with(text,
                      [&settings](const wchar_t* characters, int count, ON_ParseSettings* results, double* value) { return ON_ParseNumberExpression(characters, count, settings, results, value); });
}

auto without(ON_wString text, ON_wString tail) -> ON_wString {
    text.TrimLeftAndRight();
    tail.TrimLeftAndRight();
    text = text.RemoveSuffix(static_cast<const wchar_t*>(tail), ON_Locale::Ordinal, false);
    text.TrimRight();
    return text;
}

// --- [LENGTHS]

auto power_of(const RasmRhinoFormat& shown, const ON_UnitSystem& units) -> ON_wString {
    ON_wString text;
    text += static_cast<wchar_t>(ON_UnicodeCodePoint::ON_Space);
    text += RhinoLocalizedUnitSystemName(false, false, true, units);
    text += static_cast<wchar_t>(shown.dimension == 2 ? ON_UnicodeCodePoint::ON_Superscript2 : ON_UnicodeCodePoint::ON_Superscript3);
    return text;
}

auto length_text(const RasmRhinoFormat& shown, double value, std::optional<const CRhinoDoc&> document) -> ON_wString {
    if (!document) {
        return number_text(value, shown.digits, std::nullopt);
    }
    ON_3dmUnitsAndTolerances units = units_of(document);
    if (shown.digits >= 0) {
        units.SetDistanceDisplayPrecision(shown.digits);
    }
    if (shown.dimension > 1) {
        ON_wString text = number_text(value, units.DistanceDisplayPrecision(), document);
        text += power_of(shown, units.m_unit_system);
        return text;
    }
    ON_wString text;
    RhinoFormatNumber(value, units, text, true);
    return text;
}

// --- [ANGLES]

auto angle_text(ON_DimStyle::angle_format display, int digits, double value, std::optional<const CRhinoDoc&> document) -> ON_wString {
    ON_DimStyle style{dimstyle_of(document)};
    const int resolution = digits >= 0 ? digits : style.AngleResolution();
    style.SetAngleFormat(display);
    style.SetAngleResolution(display == ON_DimStyle::angle_format::DegMinSec ? places_of(value * ON_RADIANS_TO_DEGREES, resolution, sexagesimal) : resolution);
    ON_wString text;
    ON_TextContent::FormatAngleMeasurement(value, &style, nullptr, text);
    return text;
}

auto angle_unit_of(const RasmRhinoFormat& format) -> ON::AngleUnitSystem {
    switch (ON_DimStyle::AngleFormatFromUnsigned(format.angle)) {
    case ON_DimStyle::angle_format::DecimalDegrees:
    case ON_DimStyle::angle_format::DegMinSec:
        return ON::AngleUnitSystem::Degrees;
    case ON_DimStyle::angle_format::Radians:
        return ON::AngleUnitSystem::Radians;
    case ON_DimStyle::angle_format::Grads:
        return ON::AngleUnitSystem::Gradians;
    }
    unreachable_enumerator();
}

// --- [SPLITS]

auto split_text(const List& list, const RasmRhinoFormat& shown, double value) -> ON_wString {
    const std::span<const RasmRhinoPiece> pieces = slice(list.rows.pieces, shown.pieces);
    const int places = std::max(shown.digits, 0);
    const double scale = std::pow(10.0, places);
    const double whole = std::round(std::fabs(value) * scale) / scale;
    std::vector<double> parts(pieces.size());
    double leading = whole;
    for (const std::size_t index : std::views::indices(pieces.size()) | std::views::reverse) {
        parts[index] = std::fmod(leading, pieces[index].radix);
        leading = std::floor(leading / pieces[index].radix);
    }
    ON_wString text;
    if (value < 0.0 && whole > 0.0) {
        text += static_cast<wchar_t>(ON_UnicodeCodePoint::ON_HyphenMinus);
    }
    text += std::format(L"{:.{}f}", leading, pieces.empty() ? places : 0).c_str();
    for (const auto [index, piece, part] : std::views::zip(std::views::indices(pieces.size()), pieces, parts)) {
        const int decimals = index + 1U == pieces.size() ? places : 0;
        text += text_of(list.rows, piece.separator);
        text += std::format(L"{:0{}.{}f}", part, std::max(piece.padding, 0) + (decimals > 0 ? decimals + 1 : 0), decimals).c_str();
    }
    return text;
}

auto split_value(const List& list, const RasmRhinoFormat& format, const ON_wString& text, const ON_ParseSettings& settings) -> std::expected<double, ParseError> {
    const std::span<const RasmRhinoPiece> pieces = slice(list.rows.pieces, format.pieces);
    const auto separated = [&] -> std::optional<std::vector<ON_wString>> {
        std::vector<ON_wString> segments;
        int position = 0;
        for (const RasmRhinoPiece& piece : pieces) {
            const ON_wString& separator = text_of(list.rows, piece.separator);
            const int found = separator.IsEmpty() ? -1 : text.Find(separator.Array(), static_cast<std::size_t>(position));
            if (found < 0) {
                return std::nullopt;
            }
            segments.push_back(text.SubString(position, found - position));
            position = found + separator.Length();
        }
        segments.push_back(text.SubString(position));
        return segments;
    }();
    if (!separated) {
        return number_value(text, settings);
    }
    return decode_each(std::span<const ON_wString>{*separated}, [&settings](const ON_wString& segment) { return number_value(segment, settings); })
        .and_then([&pieces, &text](std::vector<double> numbers) -> std::expected<double, ParseError> {
            const bool negative = text[0] == static_cast<wchar_t>(ON_UnicodeCodePoint::ON_HyphenMinus);
            const double magnitude = std::ranges::fold_left(std::views::zip(pieces, numbers | std::views::drop(1)), std::fabs(numbers.front()), [](double held, const auto& pair) {
                const auto& [piece, part] = pair;
                return (held * piece.radix) + part;
            });
            return std::ranges::all_of(numbers | std::views::drop(1), [](double part) { return part >= 0.0; }) ? std::expected<double, ParseError>{negative ? -magnitude : magnitude}
                                                                                                               : std::unexpected{ParseError::Invalid};
        });
}

// --- [ITEMS]

auto item_text(const List& list, const RasmRhinoFormat& shown, double value) -> ON_wString {
    const std::span<const RasmRhinoRange> items = slice(list.rows.texts, shown.items);
    const double index = std::round(value);
    return index >= 0.0 && index < static_cast<double>(items.size()) ? text_of(list.rows, items[static_cast<std::size_t>(index)]) : text_of(list.rows, shown.unset);
}

auto item_value(const List& list, const RasmRhinoFormat& format, const ON_wString& text) -> std::expected<double, ParseError> {
    const std::span<const RasmRhinoRange> items = slice(list.rows.texts, format.items);
    const auto found = std::ranges::find_if(items, [&](RasmRhinoRange item) { return ON_wString::EqualOrdinal(text_of(list.rows, item), text, true); });
    return found == items.end() ? std::unexpected{ParseError::Invalid} : std::expected<double, ParseError>{static_cast<double>(std::ranges::distance(items.begin(), found))};
}

// --- [READOUTS]

auto turns(const RasmRhinoMotion& motion) -> bool { return motion.kind == RasmRhinoMotionKindRotate && moves_plane(motion) && std::has_single_bit(motion.axes); }

auto turn_of(const List& list, const RasmRhinoMotion& motion) -> double {
    const std::span<const Value> values = slice(list.values, motion.components);
    const ON_Plane from = plane_at([values](std::size_t index) { return values[index].initial; });
    const ON_Plane to = plane_at([values](std::size_t index) { return values[index].current; });
    const std::array<ON_3dVector, 3> directions{from.xaxis, from.yaxis, from.zaxis};
    double angle = 0.0;
    ON_3dVector axis = ON_3dVector::ZeroVector;
    static_cast<void>(ON_Quaternion::Rotation(from, to).GetRotation(angle, axis));
    const double turned = std::remainder(angle, 2.0 * ON_PI);
    return equal(turned, 0.0) ? 0.0 : axis * directions[static_cast<std::size_t>(std::countr_zero(motion.axes))] < 0.0 ? -turned : turned;
}

auto displacement_of(const List& list, std::uint32_t part, std::optional<const CRhinoDoc&> document) -> ON_wString {
    const std::optional<std::uint32_t> pressed = list.interaction.pressed.transform([](const Press& press) { return press.part; });
    if (!pressed || list.rows.parts[*pressed].group != list.rows.parts[part].group || list.rows.parts[*pressed].input.kind != RasmRhinoInputKindHold) {
        return ON_wString{};
    }
    const std::span<const RasmRhinoMotion> motions = slice(list.rows.motions, list.rows.drags[list.rows.parts[*pressed].input.drag].motions);
    std::vector<std::uint32_t> held = motions | std::views::filter(std::not_fn(turns)) | std::views::transform([](const RasmRhinoMotion& motion) { return indices_of(motion.components); })
                                      | std::views::join | std::ranges::to<std::vector>();
    std::ranges::sort(held);
    held.erase(std::ranges::unique(held).begin(), held.end());
    const auto moved = [&list](std::uint32_t component) { return list.values[component].current - list.values[component].initial; };
    const std::vector<std::uint32_t> changed =
        held | std::views::filter([&list](std::uint32_t component) { return !equal(list.values[component].current, list.values[component].initial); }) | std::ranges::to<std::vector>();
    const std::span<const std::uint32_t> listed = changed.empty() ? std::span<const std::uint32_t>{held}.first(std::min<std::size_t>(held.size(), 1U)) : std::span<const std::uint32_t>{changed};
    ON_wString text;
    const auto add = [&text](double by, const ON_wString& shown) {
        text += text.IsEmpty() ? L"Δ " : L", ";
        text += by > 0.0 ? L"+" : L"";
        text += shown;
    };
    for (const std::uint32_t component : listed) {
        add(moved(component), format(list, list.rows.formats[list.rows.components[component].format], moved(component), document));
    }
    const ON_DimStyle& style = dimstyle_of(document);
    for (const RasmRhinoMotion& motion : motions | std::views::filter(turns)) {
        const double turned = turn_of(list, motion);
        add(turned, angle_text(style.AngleFormat(), style.AngleResolution(), turned, document));
    }
    return text;
}

}

// --- [FORMATS]

auto format(const List& list, const RasmRhinoFormat& format, double value, std::optional<const CRhinoDoc&> document) -> ON_wString {
    if (!ON_IsValid(value)) {
        return text_of(list.rows, format.unset);
    }
    ON_wString text = [&] {
        switch (format.kind) {
        case RasmRhinoFormatKindLength:
            return length_text(format, value, document);
        case RasmRhinoFormatKindAngle:
            return angle_text(ON_DimStyle::AngleFormatFromUnsigned(format.angle), format.digits, value, document);
        case RasmRhinoFormatKindNumber:
            return number_text(value * format.factor, format.digits, document);
        case RasmRhinoFormatKindSplit:
            return split_text(list, format, value);
        case RasmRhinoFormatKindItem:
            return item_text(list, format, value);
        }
        unreachable_enumerator();
    }();
    text += text_of(list.rows, format.suffix);
    return text;
}

auto parse(const List& list, const RasmRhinoFormat& format, const ON_wString& text, std::optional<const CRhinoDoc&> document) -> std::expected<double, ParseError> {
    const ON_UnitSystem& units = document ? document->Properties().ModelUnitsAndTolerances().m_unit_system : ON_3dmUnitsAndTolerances::Millimeters.m_unit_system;
    const ON::AngleUnitSystem angles = angle_unit_of(format);
    const ON_ParseSettings settings{units, angles, RhinoApp().AppSettings().AppearanceSettings().m_language_identifier};
    const ON_wString bare = without(text, text_of(list.rows, format.suffix));
    switch (format.kind) {
    case RasmRhinoFormatKindLength:
        return format.dimension > 1 ? number_value(without(bare, power_of(format, units)), settings)
                                    : parse_with(bare, [&](const wchar_t* characters, int count, ON_ParseSettings* results, double* value) {
                                          return ON_ParseLengthExpression(characters, count, settings, units, value, results, nullptr);
                                      });
    case RasmRhinoFormatKindAngle:
        return parse_with(bare, [&settings, angles](const wchar_t* characters, int count, ON_ParseSettings* results, double* value) {
            return ON_ParseAngleExpression(characters, count, settings, angles, value, results, nullptr);
        });
    case RasmRhinoFormatKindNumber:
        return number_value(bare, settings);
    case RasmRhinoFormatKindSplit:
        return split_value(list, format, bare, settings);
    case RasmRhinoFormatKindItem:
        return item_value(list, format, bare);
    }
    unreachable_enumerator();
}

auto typed_value(const RasmRhinoFormat& format, double number) -> double {
    switch (format.kind) {
    case RasmRhinoFormatKindAngle:
        return number * ON::AngleUnitScale(angle_unit_of(format), ON::AngleUnitSystem::Radians);
    case RasmRhinoFormatKindNumber:
        return number / format.factor;
    case RasmRhinoFormatKindLength:
    case RasmRhinoFormatKindSplit:
    case RasmRhinoFormatKindItem:
        return number;
    }
    unreachable_enumerator();
}

auto tick_label_of(const List& list, const RasmRhinoGraduation& graduation, double value, double index, std::optional<const CRhinoDoc&> document) -> ON_wString {
    const bool regular = graduation.marks.count == 0U;
    const RasmRhinoFormat& stated = list.rows.formats[graduation.format];
    RasmRhinoFormat shown = stated;
    shown.digits = stated.digits < 0 && regular ? digits_of(stated, graduation.step, document) : stated.digits;
    const auto items = static_cast<double>(shown.items.count);
    const double item = regular && items > 0.0 ? std::fmod(std::fmod(index, items) + items, items) : index;
    return format(list, shown, shown.kind == RasmRhinoFormatKindItem ? item : value, document);
}

auto readout_text_of(const List& list, Evaluation& evaluation, std::uint32_t part, RasmRhinoRange readout, std::optional<const CRhinoDoc&> document) -> ON_wString {
    ON_wString text;
    for (const RasmRhinoReadoutRun& run : slice(list.rows.readout_runs, readout)) {
        text += [&] -> ON_wString {
            switch (run.kind) {
            case RasmRhinoReadoutKindText:
                return text_of(list.rows, run.text);
            case RasmRhinoReadoutKindValue:
                return format(list, list.rows.formats[run.format], evaluate(list, evaluation, part, run.value), document);
            case RasmRhinoReadoutKindDisplacement:
                return displacement_of(list, part, document);
            }
            unreachable_enumerator();
        }();
    }
    return text;
}

}
