#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "rhino/interactive/scene/formats.hpp"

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
#include <string_view>
#include <utility>
#include <vector>

#include "rhino/core/decoding.hpp"
#include "rhino/core/status.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"

namespace rasm::rhino::scene {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Split_state {
    std::wstring_view remaining;
    double magnitude{};
    double radix{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DOCUMENTS]

auto units_of(std::optional<const CRhinoDoc&> document) -> const ON_3dmUnitsAndTolerances& {
    return document ? document->Properties().ModelUnitsAndTolerances() : ON_3dmUnitsAndTolerances::Millimeters;
}

auto dimstyle_of(std::optional<const CRhinoDoc&> document) -> const ON_DimStyle& {
    return document ? static_cast<const ON_DimStyle&>(document->m_dimstyle_table.CurrentDimStyle()) : ON_DimStyle::Default;
}

// --- [DIGITS]

template <double Base>
auto decimal(int places) -> double {
    return std::pow(Base, -places);
}

auto sexagesimal(int places) -> double { return places <= 0 ? 1.0 : places == 1 ? 1.0 / 60.0 : 1.0 / (3600.0 * std::pow(10.0, places - 2)); }

auto digits_of(double value, int deepest, std::invocable<int> auto place) -> int {
    const auto rounded = [value, &place](int places) { return std::round(value / place(places)) * place(places); };
    const double exact = rounded(deepest);
    const double tolerance = std::max(0.5 * place(deepest), ON_SQRT_EPSILON * std::fabs(value));
    const auto places = std::views::iota(0, std::max(deepest, 0) + 1);
    const auto found = std::ranges::find_if(places, [&](int held) { return std::fabs(rounded(held) - exact) <= tolerance; });
    return found == places.end() ? std::max(deepest, 0) : *found;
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
    const int count = std::invoke(parser, text.Array(), length, &results, &value);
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
    return ON_wString{static_cast<wchar_t>(ON_UnicodeCodePoint::ON_Space)} + RhinoLocalizedUnitSystemName(false, false, true, units)
           + static_cast<wchar_t>(shown.dimension == 2 ? ON_UnicodeCodePoint::ON_Superscript2 : ON_UnicodeCodePoint::ON_Superscript3);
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
        return number_text(value, units.DistanceDisplayPrecision(), document) + power_of(shown, units.m_unit_system);
    }
    ON_wString text;
    RhinoFormatNumber(value, units, text, true);
    return text;
}

// --- [ANGLES]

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

auto angle_text(ON_DimStyle::angle_format display, int digits, double value, std::optional<const CRhinoDoc&> document) -> ON_wString {
    ON_DimStyle style{dimstyle_of(document)};
    const int resolution = digits >= 0 ? digits : style.AngleResolution();
    style.SetAngleFormat(display);
    style.SetAngleResolution(display == ON_DimStyle::angle_format::DegMinSec ? digits_of(value * ON_RADIANS_TO_DEGREES, resolution, sexagesimal) : resolution);
    ON_wString text;
    ON_TextContent::FormatAngleMeasurement(value, &style, nullptr, text);
    return text;
}

// --- [SPLITS]

auto split_text(const List_snapshot& list, const rasm_rhino_format& shown, double value) -> ON_wString {
    const Rows& rows = *list.rows;
    if (!std::isfinite(value)) {
        return text_of(rows, shown.unset);
    }
    const std::span<const rasm_rhino_piece> pieces = slice(rows.pieces, shown.pieces);
    const int places = std::clamp(shown.digits, 0, 15);
    const double scale = std::pow(10.0, places);
    const double whole = std::round(std::fabs(value) * scale) / scale;
    if (!std::isfinite(whole)) {
        return text_of(rows, shown.unset);
    }
    const auto [leading, parts] = std::ranges::fold_left(pieces | std::views::reverse, std::pair{whole, ON_wString{}}, [&](const std::pair<double, ON_wString>& held, const rasm_rhino_piece& piece) {
        const int decimals = &piece == &pieces.back() ? places : 0;
        const int padding = std::clamp(piece.padding, 0, 64);
        const ON_wString part{std::format(L"{:0{}.{}f}", std::fmod(held.first, piece.radix), padding + (decimals > 0 ? decimals + 1 : 0), decimals).c_str()};
        return std::pair{std::floor(held.first / piece.radix), text_of(rows, piece.separator) + part + held.second};
    });
    return ON_wString{std::format(L"{:.{}f}", std::copysign(leading, whole > 0.0 ? value : 1.0), pieces.empty() ? places : 0).c_str()} + parts;
}

auto split_value(const List_snapshot& list, const rasm_rhino_format& format, const ON_wString& text, const ON_ParseSettings& settings) -> std::expected<double, Parse_error> {
    using Split_outcome = std::expected<Split_state, std::optional<Parse_error>>;
    const Rows& rows = *list.rows;
    const std::span<const rasm_rhino_piece> pieces = slice(rows.pieces, format.pieces);
    if (pieces.empty()) {
        return number_value(text, settings);
    }
    const auto parse_chunk = [&settings](std::wstring_view chunk, double magnitude, double radix) -> std::expected<double, std::optional<Parse_error>> {
        return number_value(ON_wString{chunk.data(), static_cast<int>(chunk.size())}, settings)
            .transform_error([](Parse_error error) { return std::optional{error}; })
            .and_then([magnitude, radix](double value) -> std::expected<double, std::optional<Parse_error>> {
                return radix > 0.0 && value < 0.0 ? std::unexpected{std::optional{Parse_error::invalid}}
                                                  : std::expected<double, std::optional<Parse_error>>{radix > 0.0 ? (magnitude * radix) + value : std::fabs(value)};
            });
    };
    const Split_outcome prefix =
        std::ranges::fold_left(pieces,
                               Split_outcome{Split_state{.remaining = std::wstring_view{text.Array(), static_cast<std::size_t>(std::max(text.Length(), 0))}}},
                               [&](Split_outcome held, const rasm_rhino_piece& piece) -> Split_outcome {
                                   return held.and_then([&](const Split_state& state) -> Split_outcome {
                                       const ON_wString& separator = text_of(rows, piece.separator);
                                       const std::wstring_view delimiter{separator.Array(), static_cast<std::size_t>(std::max(separator.Length(), 0))};
                                       const std::size_t found = delimiter.empty() ? std::wstring_view::npos : state.remaining.find(delimiter);
                                       return found == std::wstring_view::npos
                                                  ? Split_outcome{std::unexpected{std::nullopt}}
                                                  : parse_chunk(state.remaining.substr(0U, found), state.magnitude, state.radix).transform([&](double magnitude) {
                                                        return Split_state{.remaining = state.remaining.substr(found + delimiter.size()), .magnitude = magnitude, .radix = piece.radix};
                                                    });
                                   });
                               });
    return prefix.and_then([&](const Split_state& state) { return parse_chunk(state.remaining, state.magnitude, state.radix); })
        .and_then([&text](double magnitude) -> std::expected<double, std::optional<Parse_error>> {
            const bool negative = text.Length() > 0 && text[0] == static_cast<wchar_t>(ON_UnicodeCodePoint::ON_HyphenMinus);
            return std::isfinite(magnitude) ? std::expected<double, std::optional<Parse_error>>{negative ? -magnitude : magnitude} : std::unexpected{std::optional{Parse_error::invalid}};
        })
        .or_else([&](std::optional<Parse_error> error) -> std::expected<double, Parse_error> { return error ? std::unexpected{*error} : number_value(text, settings); });
}

// --- [READOUTS]

auto displacement_of(const Reader& reader, std::optional<const CRhinoDoc&> document) -> ON_wString {
    const List_snapshot& list = reader.list();
    const Rows& rows = reader.rows();
    const std::span<const rasm_rhino_motion> motions =
        drag_slice(rows,
                   list.interaction.held().and_then([&rows, &reader](std::uint32_t pressed) { return rows.parts[pressed].group == reader.row().group ? std::optional{pressed} : std::nullopt; }),
                   rows.motions,
                   &rasm_rhino_drag::motions);
    const auto turns = [](const rasm_rhino_motion& motion) { return motion.kind == rasm_rhino_motion_kind_rotate && moves_plane(motion) && std::has_single_bit(motion.axes); };
    const auto held = motions
                      | std::views::filter(std::not_fn(turns))
                      | std::views::transform([](const rasm_rhino_motion& motion) { return indices_of(motion.components); })
                      | std::views::join
                      | std::ranges::to<std::flat_set<std::uint32_t>>();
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
        const double moved = list.values[component].current - list.values[component].initial;
        add(moved, format(reader.list(), rows.formats[rows.components[component].format], moved, document));
    }
    const ON_DimStyle& style = dimstyle_of(document);
    for (const rasm_rhino_motion& motion : motions | std::views::filter(turns)) {
        const std::span<const Value> values = slice(list.values, motion.components);
        const ON_Plane from = plane_at([values](std::size_t index) { return values[index].initial; });
        const ON_Plane to = plane_at([values](std::size_t index) { return values[index].current; });
        const std::array<ON_3dVector, 3> directions{from.xaxis, from.yaxis, from.zaxis};
        double angle = 0.0;
        ON_3dVector axis = ON_3dVector::ZeroVector;
        ON_Quaternion::Rotation(from, to).GetRotation(angle, axis);
        const double principal = std::remainder(angle, ON_2PI);
        const double turned = equal(principal, 0.0) ? 0.0 : axis * directions[static_cast<std::size_t>(std::countr_zero(motion.axes))] < 0.0 ? -principal : principal;
        add(turned, angle_text(style.AngleFormat(), style.AngleResolution(), turned, document));
    }
    return text;
}

}

// --- [FORMATS]

auto formatting_of(std::optional<const CRhinoDoc&> document) -> ON_SHA1_Hash {
    const ON_3dmUnitsAndTolerances& units = units_of(document);
    ON_SHA1 sha1;
    sha1.AccumulateUnitSystem(units.m_unit_system);
    sha1.AccumulateInteger32(std::to_underlying(units.DistanceDisplayMode()));
    sha1.AccumulateInteger32(units.DistanceDisplayPrecision());
    sha1.AccumulateSubHash(dimstyle_of(document).ContentHash());
    return sha1.Hash();
}

auto format(const List_snapshot& list, const rasm_rhino_format& format, double value, std::optional<const CRhinoDoc&> document) -> ON_wString {
    const Rows& rows = *list.rows;
    if (!ON_IsValid(value)) {
        return text_of(rows, format.unset);
    }
    return [&] -> ON_wString {
        switch (format.kind) {
        case rasm_rhino_format_kind_length:
            return length_text(format, value, document);
        case rasm_rhino_format_kind_angle:
            return angle_text(ON_DimStyle::AngleFormatFromUnsigned(format.angle), format.digits, value, document);
        case rasm_rhino_format_kind_number:
            return number_text(value * format.factor, format.digits, document);
        case rasm_rhino_format_kind_split:
            return split_text(list, format, value);
        case rasm_rhino_format_kind_item: {
            const std::span<const rasm_rhino_range> items = slice(rows.texts, format.items);
            const double index = std::round(value);
            return text_of(rows, index >= 0.0 && index < static_cast<double>(items.size()) ? items[static_cast<std::size_t>(index)] : format.unset);
        }
        }
        unreachable_enumerator();
    }() + text_of(rows, format.suffix);
}

auto parse(const List_snapshot& list, const rasm_rhino_format& format, const ON_wString& text, std::optional<const CRhinoDoc&> document) -> std::expected<double, Parse_error> {
    const Rows& rows = *list.rows;
    const ON_UnitSystem& units = units_of(document).m_unit_system;
    const ON::AngleUnitSystem angles = angle_unit_of(format);
    const ON_ParseSettings settings{units, angles, RhinoApp().AppSettings().AppearanceSettings().m_language_identifier};
    const ON_wString bare = without(text, text_of(rows, format.suffix));
    switch (format.kind) {
    case rasm_rhino_format_kind_length:
        return format.dimension > 1 ? number_value(without(bare, power_of(format, units)), settings)
                                    : parse_with(bare, [&](const wchar_t* characters, int count, ON_ParseSettings* results, double* value) {
                                          return ON_ParseLengthExpression(characters, count, settings, units, value, results, nullptr);
                                      });
    case rasm_rhino_format_kind_angle:
        return parse_with(bare, [&settings](const wchar_t* characters, int count, ON_ParseSettings* results, double* value) {
            return ON_ParseAngleExpression(characters, count, settings, ON::AngleUnitSystem::Radians, value, results, nullptr);
        });
    case rasm_rhino_format_kind_number:
        return number_value(bare, settings).and_then([&format](double number) -> std::expected<double, Parse_error> {
            const double scaled = number / format.factor;
            return std::isfinite(scaled) ? std::expected<double, Parse_error>{scaled} : std::unexpected{Parse_error::invalid};
        });
    case rasm_rhino_format_kind_split:
        return split_value(list, format, bare, settings);
    case rasm_rhino_format_kind_item: {
        const std::span<const rasm_rhino_range> items = slice(rows.texts, format.items);
        const auto found = std::ranges::find_if(items, [&](rasm_rhino_range item) { return ON_wString::EqualOrdinal(text_of(rows, item), bare, true); });
        return found == items.end() ? std::unexpected{Parse_error::invalid} : std::expected<double, Parse_error>{static_cast<double>(std::ranges::distance(items.begin(), found))};
    }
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

auto graduation_digits(const rasm_rhino_format& stated, const rasm_rhino_graduation& graduation, ON::OBSOLETE_DistanceDisplayMode mode) -> int {
    return stated.digits >= 0 || graduation.marks.count != 0U ? stated.digits : [&] {
        switch (stated.kind) {
        case rasm_rhino_format_kind_length:
            return digits_of(
                graduation.step, 7, stated.dimension <= 1 && !ON_DimStyle::LengthDisplayIsDecimal(ON_DimStyle::LengthDisplayFromUnsigned(std::to_underlying(mode))) ? decimal<2.0> : decimal<10.0>);
        case rasm_rhino_format_kind_angle:
            return digits_of(graduation.step * ON::AngleUnitScale(ON::AngleUnitSystem::Radians, angle_unit_of(stated)),
                             6,
                             ON_DimStyle::AngleFormatFromUnsigned(stated.angle) == ON_DimStyle::angle_format::DegMinSec ? sexagesimal : decimal<10.0>);
        case rasm_rhino_format_kind_number:
            return digits_of(graduation.step * stated.factor, 7, decimal<10.0>);
        case rasm_rhino_format_kind_split:
            return digits_of(graduation.step, 7, decimal<10.0>);
        case rasm_rhino_format_kind_item:
            return stated.digits;
        }
        unreachable_enumerator();
    }();
}

auto tick_label_of(const List_snapshot& list, const rasm_rhino_graduation& graduation, double value, double index, std::optional<const CRhinoDoc&> document) -> ON_wString {
    rasm_rhino_format shown = list.rows->formats[graduation.format];
    shown.digits = graduation_digits(shown, graduation, units_of(document).DistanceDisplayMode());
    const bool regular = graduation.marks.count == 0U;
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
