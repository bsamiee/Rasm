#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_set>
#include <format>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/display/lists.h"
#include "rhino/display/lists.hpp"
#include "rhino/display/state.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::display {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto units_of(std::optional<const CRhinoDoc&> document) -> ON_3dmUnitsAndTolerances { return document ? document->Properties().ModelUnitsAndTolerances() : ON_3dmUnitsAndTolerances::Millimeters; }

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

auto angle_unit_of(const rasm_rhino_format& format) -> ON::AngleUnitSystem {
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

auto digits_of(const rasm_rhino_format& shown, double step, std::optional<const CRhinoDoc&> document) -> int {
    switch (shown.kind) {
    case rasm_rhino_format_kind_length: {
        const ON::OBSOLETE_DistanceDisplayMode display = units_of(document).DistanceDisplayMode();
        return places_of(step, 7, decimal(shown.dimension <= 1 && display != ON::OBSOLETE_DistanceDisplayMode::Decimal ? 2.0 : 10.0));
    }
    case rasm_rhino_format_kind_angle: {
        const double turned = step * ON::AngleUnitScale(ON::AngleUnitSystem::Radians, angle_unit_of(shown));
        return ON_DimStyle::AngleFormatFromUnsigned(shown.angle) == ON_DimStyle::angle_format::DegMinSec ? places_of(turned, 6, sexagesimal) : places_of(turned, 6, decimal(10.0));
    }
    case rasm_rhino_format_kind_number:
        return places_of(step * shown.factor, 7, decimal(10.0));
    case rasm_rhino_format_kind_split:
        return places_of(step, 7, decimal(10.0));
    case rasm_rhino_format_kind_item:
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
auto parse_with(const ON_wString& text, Parser parser) -> std::expected<double, Parse_error> {
    ON_ParseSettings results = ON_ParseSettings::FalseSettings;
    double value = ON_UNSET_VALUE;
    const int length = text.Length();
    const int count = length == 0 ? 0 : std::invoke(parser, text.Array(), length, &results, &value);
    return results.ParseDivideByZeroError()                                                               ? std::unexpected{Parse_error::divide_by_zero}
           : results.ParseOverflowError()                                                                 ? std::unexpected{Parse_error::overflow}
           : results.ParseInvalidExpressionError() || count <= 0 || count != length || !ON_IsValid(value) ? std::unexpected{Parse_error::invalid}
                                                                                                          : std::expected<double, Parse_error>{value};
}

auto number_value(const ON_wString& text, const ON_ParseSettings& settings) -> std::expected<double, Parse_error> {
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

auto power_of(const rasm_rhino_format& shown, const ON_UnitSystem& units) -> ON_wString {
    ON_wString text;
    text += static_cast<wchar_t>(ON_UnicodeCodePoint::ON_Space);
    text += RhinoLocalizedUnitSystemName(false, false, true, units);
    text += static_cast<wchar_t>(shown.dimension == 2 ? ON_UnicodeCodePoint::ON_Superscript2 : ON_UnicodeCodePoint::ON_Superscript3);
    return text;
}

auto length_text(const rasm_rhino_format& shown, double value, std::optional<const CRhinoDoc&> document) -> ON_wString {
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

// --- [SPLITS]

auto split_text(const List& list, const rasm_rhino_format& shown, double value) -> ON_wString {
    const std::span<const rasm_rhino_piece> pieces = slice(list.rows.pieces, shown.pieces);
    const int places = std::max(shown.digits, 0);
    const double scale = std::pow(10.0, places);
    const double whole = std::round(std::fabs(value) * scale) / scale;
    std::vector<double> parts(pieces.size());
    double leading = whole;
    for (const std::size_t index : std::views::indices(pieces.size()) | std::views::reverse) {
        parts[index] = std::fmod(leading, pieces[index].radix);
        leading = std::floor(leading / pieces[index].radix);
    }
    ON_wString text{std::format(L"{:.{}f}", std::copysign(leading, whole > 0.0 ? value : 1.0), pieces.empty() ? places : 0).c_str()};
    for (const auto [index, piece, part] : std::views::zip(std::views::indices(pieces.size()), pieces, parts)) {
        const int decimals = index + 1U == pieces.size() ? places : 0;
        text += text_of(list.rows, piece.separator);
        text += std::format(L"{:0{}.{}f}", part, std::max(piece.padding, 0) + (decimals > 0 ? decimals + 1 : 0), decimals).c_str();
    }
    return text;
}

auto split_value(const List& list, const rasm_rhino_format& format, const ON_wString& text, const ON_ParseSettings& settings) -> std::expected<double, Parse_error> {
    const std::span<const rasm_rhino_piece> pieces = slice(list.rows.pieces, format.pieces);
    const auto separated = [&] -> std::optional<std::vector<ON_wString>> {
        std::vector<ON_wString> segments;
        int position = 0;
        for (const rasm_rhino_piece& piece : pieces) {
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
    return decode_each(*separated, [&settings](const ON_wString& segment) { return number_value(segment, settings); })
        .and_then([&pieces, &text](std::vector<double> numbers) -> std::expected<double, Parse_error> {
            const bool negative = text[0] == static_cast<wchar_t>(ON_UnicodeCodePoint::ON_HyphenMinus);
            const double magnitude = std::ranges::fold_left(std::views::zip(pieces, numbers | std::views::drop(1)), std::fabs(numbers.front()), [](double held, const auto& pair) {
                const auto& [piece, part] = pair;
                return (held * piece.radix) + part;
            });
            return std::ranges::all_of(numbers | std::views::drop(1), [](double part) { return part >= 0.0; }) ? std::expected<double, Parse_error>{negative ? -magnitude : magnitude}
                                                                                                               : std::unexpected{Parse_error::invalid};
        });
}

// --- [ITEMS]

auto item_text(const List& list, const rasm_rhino_format& shown, double value) -> ON_wString {
    const std::span<const rasm_rhino_range> items = slice(list.rows.texts, shown.items);
    const double index = std::round(value);
    return index >= 0.0 && index < static_cast<double>(items.size()) ? text_of(list.rows, items[static_cast<std::size_t>(index)]) : text_of(list.rows, shown.unset);
}

auto item_value(const List& list, const rasm_rhino_format& format, const ON_wString& text) -> std::expected<double, Parse_error> {
    const std::span<const rasm_rhino_range> items = slice(list.rows.texts, format.items);
    const auto found = std::ranges::find_if(items, [&](rasm_rhino_range item) { return ON_wString::EqualOrdinal(text_of(list.rows, item), text, true); });
    return found == items.end() ? std::unexpected{Parse_error::invalid} : std::expected<double, Parse_error>{static_cast<double>(std::ranges::distance(items.begin(), found))};
}

// --- [READOUTS]

auto turns(const rasm_rhino_motion& motion) -> bool { return motion.kind == rasm_rhino_motion_kind_rotate && moves_plane(motion) && std::has_single_bit(motion.axes); }

auto turn_of(const List& list, const rasm_rhino_motion& motion) -> double {
    const std::span<const Value> values = slice(list.values, motion.components);
    const ON_Plane from = plane_at([values](std::size_t index) { return values[index].initial; });
    const ON_Plane to = plane_at([values](std::size_t index) { return values[index].current; });
    const std::array<ON_3dVector, 3> directions{from.xaxis, from.yaxis, from.zaxis};
    double angle = 0.0;
    ON_3dVector axis = ON_3dVector::ZeroVector;
    ON_Quaternion::Rotation(from, to).GetRotation(angle, axis);
    const double turned = std::remainder(angle, 2.0 * ON_PI);
    return equal(turned, 0.0) ? 0.0 : axis * directions[static_cast<std::size_t>(std::countr_zero(motion.axes))] < 0.0 ? -turned : turned;
}

auto displacement_of(const Reader& reader, std::optional<const CRhinoDoc&> document) -> ON_wString {
    const List& list = reader.list();
    const std::optional<std::uint32_t> pressed = list.interaction.held();
    if (!pressed || list.rows.parts[*pressed].group != reader.row().group || list.rows.parts[*pressed].input.kind != rasm_rhino_input_kind_hold) {
        return ON_wString{};
    }
    const std::span<const rasm_rhino_motion> motions = slice(list.rows.motions, list.rows.drags[list.rows.parts[*pressed].input.drag].motions);
    const auto held = motions
                      | std::views::filter(std::not_fn(turns))
                      | std::views::transform([](const rasm_rhino_motion& motion) { return indices_of(motion.components); })
                      | std::views::join
                      | std::ranges::to<std::flat_set<std::uint32_t>>();
    const auto moved = [&list](std::uint32_t component) { return list.values[component].current - list.values[component].initial; };
    std::vector<std::uint32_t> listed =
        held | std::views::filter([&list](std::uint32_t component) { return !equal(list.values[component].current, list.values[component].initial); }) | std::ranges::to<std::vector>();
    if (listed.empty()) {
        listed.append_range(held | std::views::take(1));
    }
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
    for (const rasm_rhino_motion& motion : motions | std::views::filter(turns)) {
        const double turned = turn_of(list, motion);
        add(turned, angle_text(style.AngleFormat(), style.AngleResolution(), turned, document));
    }
    return text;
}

}

// --- [FORMATS]

auto formatting_of(std::optional<const CRhinoDoc&> document) -> ON_SHA1_Hash {
    const ON_3dmUnitsAndTolerances units = units_of(document);
    ON_SHA1 sha1;
    sha1.AccumulateUnitSystem(units.m_unit_system);
    sha1.AccumulateInteger32(std::to_underlying(units.DistanceDisplayMode()));
    sha1.AccumulateInteger32(units.DistanceDisplayPrecision());
    sha1.AccumulateSubHash(dimstyle_of(document).ContentHash());
    return sha1.Hash();
}

auto format(const List& list, const rasm_rhino_format& format, double value, std::optional<const CRhinoDoc&> document) -> ON_wString {
    if (!ON_IsValid(value)) {
        return text_of(list.rows, format.unset);
    }
    ON_wString text = [&] {
        switch (format.kind) {
        case rasm_rhino_format_kind_length:
            return length_text(format, value, document);
        case rasm_rhino_format_kind_angle:
            return angle_text(ON_DimStyle::AngleFormatFromUnsigned(format.angle), format.digits, value, document);
        case rasm_rhino_format_kind_number:
            return number_text(value * format.factor, format.digits, document);
        case rasm_rhino_format_kind_split:
            return split_text(list, format, value);
        case rasm_rhino_format_kind_item:
            return item_text(list, format, value);
        }
        unreachable_enumerator();
    }();
    text += text_of(list.rows, format.suffix);
    return text;
}

auto parse(const List& list, const rasm_rhino_format& format, const ON_wString& text, std::optional<const CRhinoDoc&> document) -> std::expected<double, Parse_error> {
    const ON_UnitSystem& units = document ? document->Properties().ModelUnitsAndTolerances().m_unit_system : ON_3dmUnitsAndTolerances::Millimeters.m_unit_system;
    const ON::AngleUnitSystem angles = angle_unit_of(format);
    const ON_ParseSettings settings{units, angles, RhinoApp().AppSettings().AppearanceSettings().m_language_identifier};
    const ON_wString bare = without(text, text_of(list.rows, format.suffix));
    switch (format.kind) {
    case rasm_rhino_format_kind_length:
        return format.dimension > 1 ? number_value(without(bare, power_of(format, units)), settings)
                                    : parse_with(bare, [&](const wchar_t* characters, int count, ON_ParseSettings* results, double* value) {
                                          return ON_ParseLengthExpression(characters, count, settings, units, value, results, nullptr);
                                      });
    case rasm_rhino_format_kind_angle:
        return parse_with(bare, [&settings, angles](const wchar_t* characters, int count, ON_ParseSettings* results, double* value) {
            return ON_ParseAngleExpression(characters, count, settings, angles, value, results, nullptr);
        });
    case rasm_rhino_format_kind_number:
        return number_value(bare, settings);
    case rasm_rhino_format_kind_split:
        return split_value(list, format, bare, settings);
    case rasm_rhino_format_kind_item:
        return item_value(list, format, bare);
    }
    unreachable_enumerator();
}

auto typed_value(const rasm_rhino_format& format, double number) -> double {
    switch (format.kind) {
    case rasm_rhino_format_kind_angle:
        return number * ON::AngleUnitScale(angle_unit_of(format), ON::AngleUnitSystem::Radians);
    case rasm_rhino_format_kind_number:
        return number / format.factor;
    case rasm_rhino_format_kind_length:
    case rasm_rhino_format_kind_split:
    case rasm_rhino_format_kind_item:
        return number;
    }
    unreachable_enumerator();
}

auto tick_label_of(const List& list, const rasm_rhino_graduation& graduation, double value, double index, std::optional<const CRhinoDoc&> document) -> ON_wString {
    const bool regular = graduation.marks.count == 0U;
    const rasm_rhino_format& stated = list.rows.formats[graduation.format];
    rasm_rhino_format shown = stated;
    shown.digits = stated.digits < 0 && regular ? digits_of(stated, graduation.step, document) : stated.digits;
    const double items = shown.items.count;
    const double item = regular && items > 0.0 ? std::fmod(std::fmod(index, items) + items, items) : index;
    return format(list, shown, shown.kind == rasm_rhino_format_kind_item ? item : value, document);
}

auto readout_text_of(const Reader& reader, rasm_rhino_range readout, std::optional<const CRhinoDoc&> document) -> ON_wString {
    ON_wString text;
    for (const rasm_rhino_readout_run& run : slice(reader.rows().readout_runs, readout)) {
        text += [&] -> ON_wString {
            switch (run.kind) {
            case rasm_rhino_readout_kind_text:
                return text_of(reader.rows(), run.text);
            case rasm_rhino_readout_kind_value:
                return format(reader.list(), reader.rows().formats[run.format], evaluate(reader, run.value), document);
            case rasm_rhino_readout_kind_displacement:
                return displacement_of(reader, document);
            }
            unreachable_enumerator();
        }();
    }
    return text;
}

}
