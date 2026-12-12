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
#include <iterator>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <tuple>
#include <utility>

#include "rhino/core/decoding.hpp"
#include "rhino/core/status.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"

namespace rasm::rhino::scene {

namespace {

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
    const double tolerance = std::max(0.5 * place(deepest), ON_SQRT_EPSILON * std::fabs(value));
    const auto coarse = [&rounded, tolerance, exact = rounded(deepest)](int places) { return std::fabs(rounded(places) - exact) > tolerance; };
    return static_cast<int>(std::ranges::distance(std::views::iota(0, std::max(deepest, 0)) | std::views::take_while(coarse)));
}

// --- [WRITING]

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

auto power_of(int dimension, const ON_UnitSystem& units) -> ON_wString { return ON_wString{L" "} + RhinoLocalizedUnitSystemName(false, false, true, units) + (dimension == 2 ? L"²" : L"³"); }

auto length_text(int dimension, int digits, double value, const CRhinoDoc& document) -> ON_wString {
    ON_3dmUnitsAndTolerances units = units_of(document);
    units.SetDistanceDisplayPrecision(digits >= 0 ? digits : units.DistanceDisplayPrecision());
    const auto linear = [&] {
        ON_wString text;
        RhinoFormatNumber(value, units, text, true);
        return text;
    };
    return dimension > 1 ? number_text(value, units.DistanceDisplayPrecision(), document) + power_of(dimension, units.m_unit_system) : linear();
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

auto split_text(const Rows& rows, std::span<const rasm_rhino_piece> pieces, int digits, double value) -> std::optional<ON_wString> {
    const int places = std::clamp(digits, 0, 15);
    const double scale = std::pow(10.0, places);
    const double whole = std::round(std::fabs(value) * scale) / scale;
    const auto [leading, decimals, parts] = std::ranges::fold_left(pieces | std::views::reverse, std::tuple{whole, places, std::wstring{}}, [&rows](const auto& held, const rasm_rhino_piece& piece) {
        const auto& [rest, precision, after] = held;
        const int width = std::clamp(piece.padding, 0, 64) + (precision > 0 ? precision + 1 : 0);
        return std::tuple{std::floor(rest / piece.radix), 0, std::format(L"{}{:0{}.{}f}{}", std::wstring_view{text_of(rows, piece.separator)}, std::fmod(rest, piece.radix), width, precision, after)};
    });
    return std::isfinite(whole) ? std::optional{ON_wString{std::format(L"{:.{}f}{}", std::copysign(leading, whole > 0.0 ? value : 1.0), decimals, parts).c_str()}} : std::nullopt;
}

auto text_with(const Rows& rows, const rasm_rhino_format& format, int digits, double value, std::optional<const CRhinoDoc&> document) -> ON_wString {
    const auto body = [&] -> std::optional<ON_wString> {
        switch (format.kind) {
        case rasm_rhino_format_kind_length:
            return document ? length_text(format.dimension, digits, value, *document) : number_text(value, digits, document);
        case rasm_rhino_format_kind_angle:
            return angle_text(ON_DimStyle::AngleFormatFromUnsigned(format.angle), digits, value, document);
        case rasm_rhino_format_kind_number:
            return number_text(value * format.factor, digits, document);
        case rasm_rhino_format_kind_split:
            return split_text(rows, slice(rows.pieces, format.pieces), digits, value);
        case rasm_rhino_format_kind_item: {
            const std::span<const rasm_rhino_range> items = slice(rows.texts, format.items);
            const double index = std::round(value);
            return index >= 0.0 && index < static_cast<double>(items.size()) ? std::optional{text_of(rows, items[static_cast<std::size_t>(index)])} : std::nullopt;
        }
        }
        unreachable_enumerator();
    };
    return (ON_IsValid(value) ? body() : std::nullopt).transform([&](const ON_wString& written) { return written + text_of(rows, format.suffix); }).value_or(text_of(rows, format.unset));
}

// --- [READING]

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

auto without(ON_wString text, ON_wString tail) -> ON_wString {
    text.TrimLeftAndRight();
    tail.TrimLeftAndRight();
    text = text.RemoveSuffix(static_cast<const wchar_t*>(tail), ON_Locale::Ordinal, false);
    text.TrimRight();
    return text;
}

auto parse_with(const ON_wString& text, std::invocable<const wchar_t*, int, ON_ParseSettings*, double*> auto parser) -> std::expected<double, Parse_error> {
    ON_ParseSettings results = ON_ParseSettings::FalseSettings;
    double value = ON_UNSET_VALUE;
    const bool whole = std::invoke(parser, static_cast<const wchar_t*>(text), text.Length(), &results, &value) == text.Length();
    const auto error = results.ParseDivideByZeroError() ? Parse_error::divide_by_zero : results.ParseOverflowError() ? Parse_error::overflow : Parse_error::invalid;
    return whole && !results.ParseError() ? std::expected<double, Parse_error>{value} : std::unexpected{error};
}

auto number_value(const ON_wString& text, const ON_ParseSettings& settings) -> std::expected<double, Parse_error> {
    return parse_with(
        text, [&settings](const wchar_t* characters, int count, ON_ParseSettings* results, double* value) { return ON_ParseNumberExpression(characters, count, settings, results, value); });
}

auto split_value(const Rows& rows, std::span<const rasm_rhino_piece> pieces, const ON_wString& text, const ON_ParseSettings& settings) -> std::expected<double, Parse_error> {
    struct Split {
        std::wstring_view remaining;
        std::expected<double, Parse_error> magnitude;
    };

    const std::wstring_view written{text};
    const bool negative = written.starts_with(L'-');
    const auto add = [&settings](const std::expected<double, Parse_error>& whole, std::wstring_view part, double radix) {
        return whole
            .and_then([&settings, part](double held) {
                return number_value(ON_wString{part.data(), static_cast<int>(part.size())}, settings).and_then([held](double value) {
                    return value >= 0.0 ? std::expected<double, Parse_error>{held + value} : std::unexpected{Parse_error::invalid};
                });
            })
            .transform([radix](double sum) { return sum * radix; });
    };
    const auto consume = [&rows, &add](const Split& held, const rasm_rhino_piece& piece) -> std::optional<Split> {
        const std::wstring_view separator{text_of(rows, piece.separator)};
        const std::size_t end = separator.empty() ? std::wstring_view::npos : held.remaining.find(separator);
        return end == std::wstring_view::npos ? std::nullopt
                                              : std::optional{Split{
                                                    .remaining = held.remaining.substr(end + separator.size()),
                                                    .magnitude = add(held.magnitude, held.remaining.substr(0U, end), piece.radix),
                                                }};
    };
    const auto split = std::ranges::fold_left(pieces,
        pieces.empty() ? std::nullopt : std::optional{Split{.remaining = written.substr(negative ? 1U : 0U), .magnitude = 0.0}},
        [&consume](const std::optional<Split>& held, const rasm_rhino_piece& piece) { return held.and_then(std::bind_back(consume, std::cref(piece))); });
    return split ? add(split->magnitude, split->remaining, negative ? -1.0 : 1.0) : number_value(text, settings);
}

// --- [DISPLACEMENTS]

auto displacement_of(const Reader& reader, std::optional<const CRhinoDoc&> document) -> ON_wString {
    const List_snapshot& list = reader.list();
    const Rows& rows = reader.rows();
    const std::span<const rasm_rhino_motion> motions = drag_slice(rows,
        list.interaction.held().and_then([&rows, &reader](std::uint32_t pressed) { return rows.parts[pressed].group == reader.row().group ? std::optional{pressed} : std::nullopt; }),
        rows.motions,
        &rasm_rhino_drag::motions);
    const auto turns = [](const rasm_rhino_motion& motion) { return motion.kind == rasm_rhino_motion_kind_rotate && moves_plane(motion) && std::has_single_bit(motion.axes); };
    const auto written = motions | std::views::filter(std::not_fn(turns)) | std::views::transform([](const rasm_rhino_motion& motion) {
        return indices_of(motion.components);
    }) | std::views::join | std::ranges::to<std::flat_set<std::uint32_t>>();
    const auto difference = [&reader, &list](std::uint32_t component) { return reader.value(component) - list.values[component].initial; };
    const auto moved = [&difference](std::uint32_t component) { return !equal(difference(component), 0.0); };
    const auto listed = [&written, &moved, still = std::ranges::none_of(written, moved)](std::uint32_t component) { return moved(component) || (still && component == *written.begin()); };
    const auto signed_text = [](double by, const ON_wString& shown) { return ON_wString{by > 0.0 ? L"+" : L""} + shown; };
    const auto slid = [&](std::uint32_t component) {
        const double by = moved(component) ? difference(component) : 0.0;
        return signed_text(by, format(rows, rows.formats[rows.components[component].format], by, document));
    };
    const auto turned = [&](const rasm_rhino_motion& motion) {
        const auto axes_at = [first = motion.components.first](const Reader& source) {
            const ON_Plane plane = plane_at([&source, first](std::size_t index) { return source.value(first + static_cast<std::uint32_t>(index)); });
            return std::array{plane.xaxis, plane.yaxis, plane.zaxis};
        };
        const auto from = axes_at(reader.at(Source::initial));
        const auto to = axes_at(reader);
        const auto axis = static_cast<std::size_t>(std::countr_zero(motion.axes));
        const std::size_t across = (axis + 1U) % from.size();
        const double angle = std::atan2(ON_CrossProduct(from[across], to[across]) * from[axis], from[across] * to[across]);
        const double by = equal(angle, 0.0) ? 0.0 : angle;
        return signed_text(by, angle_text(dimstyle_of(document).AngleFormat(), -1, by, document));
    };
    const auto joined = [](ON_wString text, const ON_wString& part) {
        text += text.IsEmpty() ? L"Δ " : L", ";
        text += part;
        return text;
    };
    return std::ranges::fold_left(
        motions | std::views::filter(turns) | std::views::transform(turned), std::ranges::fold_left(written | std::views::filter(listed) | std::views::transform(slid), ON_wString{}, joined), joined);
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

auto scale_of(const rasm_rhino_format& format) -> double {
    switch (format.kind) {
    case rasm_rhino_format_kind_angle:
        return ON::AngleUnitScale(ON::AngleUnitSystem::Radians, angle_unit_of(format));
    case rasm_rhino_format_kind_number:
        return format.factor;
    case rasm_rhino_format_kind_length:
    case rasm_rhino_format_kind_split:
    case rasm_rhino_format_kind_item:
        return 1.0;
    }
    unreachable_enumerator();
}

auto format(const Rows& rows, const rasm_rhino_format& format, double value, std::optional<const CRhinoDoc&> document) -> ON_wString { return text_with(rows, format, format.digits, value, document); }

auto parse(const Rows& rows, const rasm_rhino_format& format, const ON_wString& text, std::optional<const CRhinoDoc&> document) -> std::expected<double, Parse_error> {
    const ON_UnitSystem& units = units_of(document).m_unit_system;
    const ON_ParseSettings settings{units, angle_unit_of(format), RhinoApp().AppSettings().AppearanceSettings().m_language_identifier};
    const ON_wString bare = without(text, text_of(rows, format.suffix));
    const auto valid = [](double value) { return ON_IsValid(value) ? std::expected<double, Parse_error>{value} : std::unexpected{Parse_error::invalid}; };
    switch (format.kind) {
    case rasm_rhino_format_kind_length: {
        const auto length = [&](const wchar_t* characters, int count, ON_ParseSettings* results, double* value) {
            return ON_ParseLengthExpression(characters, count, settings, units, value, results, nullptr);
        };
        return (format.dimension > 1 ? number_value(without(bare, power_of(format.dimension, units)), settings) : parse_with(bare, length)).and_then(valid);
    }
    case rasm_rhino_format_kind_angle:
        return parse_with(bare, [&settings](const wchar_t* characters, int count, ON_ParseSettings* results, double* value) {
            return ON_ParseAngleExpression(characters, count, settings, ON::AngleUnitSystem::Radians, value, results, nullptr);
        }).and_then(valid);
    case rasm_rhino_format_kind_number:
        return number_value(bare, settings).and_then([&](double number) { return valid(number / format.factor); });
    case rasm_rhino_format_kind_split:
        return split_value(rows, slice(rows.pieces, format.pieces), bare, settings).and_then(valid);
    case rasm_rhino_format_kind_item: {
        const std::span<const rasm_rhino_range> items = slice(rows.texts, format.items);
        const auto found = std::ranges::find_if(items, [&](rasm_rhino_range item) { return ON_wString::EqualOrdinal(text_of(rows, item), bare, true); });
        return found != items.end() ? std::expected<double, Parse_error>{static_cast<double>(std::ranges::distance(items.begin(), found))} : std::unexpected{Parse_error::invalid};
    }
    }
    unreachable_enumerator();
}

// --- [GRADUATIONS]

auto graduation_digits(const rasm_rhino_format& stated, const rasm_rhino_graduation& graduation, ON::OBSOLETE_DistanceDisplayMode mode) -> int {
    const auto fewest = [step = graduation.step * scale_of(stated)](int deepest, auto place) { return digits_of(step, deepest, place); };
    const auto derived = [&] {
        switch (stated.kind) {
        case rasm_rhino_format_kind_length:
            return fewest(7, stated.dimension <= 1 && mode != ON::OBSOLETE_DistanceDisplayMode::Decimal ? decimal<2.0> : decimal<10.0>);
        case rasm_rhino_format_kind_angle:
            return fewest(6, ON_DimStyle::AngleFormatFromUnsigned(stated.angle) == ON_DimStyle::angle_format::DegMinSec ? sexagesimal : decimal<10.0>);
        case rasm_rhino_format_kind_number:
        case rasm_rhino_format_kind_split:
            return fewest(7, decimal<10.0>);
        case rasm_rhino_format_kind_item:
            return stated.digits;
        }
        unreachable_enumerator();
    };
    return stated.digits < 0 && graduation.marks.count == 0U ? derived() : stated.digits;
}

auto tick_label_of(const Rows& rows, const rasm_rhino_graduation& graduation, double value, double index, std::optional<const CRhinoDoc&> document) -> ON_wString {
    const rasm_rhino_format& stated = rows.formats[graduation.format];
    const double items = stated.items.count;
    const bool wraps = graduation.marks.count == 0U && stated.items.count > 0U;
    const double shown = stated.kind != rasm_rhino_format_kind_item ? value : wraps ? index - (items * std::floor(index / items)) : index;
    return text_with(rows, stated, graduation_digits(stated, graduation, units_of(document).DistanceDisplayMode()), shown, document);
}

// --- [READOUTS]

auto readout_text_of(const Reader& reader, rasm_rhino_range readout, std::optional<const CRhinoDoc&> document) -> ON_wString {
    const Rows& rows = reader.rows();
    return std::ranges::fold_left(slice(rows.readout_runs, readout), ON_wString{}, [&](const ON_wString& text, const rasm_rhino_readout_run& run) -> ON_wString {
        switch (run.kind) {
        case rasm_rhino_readout_kind_text:
            return text + text_of(rows, run.text);
        case rasm_rhino_readout_kind_value:
            return text + format(rows, rows.formats[run.format], evaluate(reader, run.value), document);
        case rasm_rhino_readout_kind_displacement:
            return text + displacement_of(reader, document);
        }
        unreachable_enumerator();
    });
}

}
