#include "rhino/interactive/scene/formats.hpp"

#include <magic_enum/magic_enum.hpp>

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
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "rhino/core/decoding.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"

namespace rasm::rhino::scene {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Stated {
    std::reference_wrapper<const Rows> rows;
    std::reference_wrapper<const rasm_rhino_format> format;
    std::optional<const CRhinoDoc&> document;
    int digits;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DOCUMENTS]

auto units_of(std::optional<const CRhinoDoc&> document) -> const ON_3dmUnitsAndTolerances& {
    return document ? document->Properties().ModelUnitsAndTolerances() : ON_3dmUnitsAndTolerances::Millimeters;
}

auto dimstyle_of(std::optional<const CRhinoDoc&> document) -> const ON_DimStyle& {
    return document ? static_cast<const ON_DimStyle&>(document->m_dimstyle_table.CurrentDimStyle()) : ON_DimStyle::Default;
}

auto power_of(int dimension, const ON_UnitSystem& units) -> ON_wString { return ON_wString{L" "} + RhinoLocalizedUnitSystemName(false, false, true, units) + (dimension == 2 ? L"²" : L"³"); }

// --- [DIGITS]

template <double Base>
auto positional(int places) -> double {
    return std::pow(Base, -places);
}

auto sexagesimal(int places) -> double { return places <= 1 ? std::pow(60.0, -std::max(places, 0)) : positional<10.0>(places - 2) / 3600.0; }

auto digits_of(double value, int deepest, double (&place)(int)) -> int {
    const auto rounded = [value, &place](int places) {
        const double unit = place(places);
        return std::round(value / unit) * unit;
    };
    const double tolerance = std::max(0.5 * place(deepest), ON_SQRT_EPSILON * std::fabs(value));
    const auto coarse = [&rounded, tolerance, exact = rounded(deepest)](int places) { return std::fabs(rounded(places) - exact) > tolerance; };
    return static_cast<int>(std::ranges::distance(std::views::indices(std::max(deepest, 0)) | std::views::take_while(coarse)));
}

// --- [WRITING]

auto texts_of(const Stated& stated, std::span<const double> values, std::invocable<double> auto write) -> std::vector<ON_wString> {
    return values | std::views::transform([&, &suffix = text_of(stated.rows, stated.format.get().suffix)](double value) {
        return (ON_IsValid(value) ? std::optional<ON_wString>{write(value)} : std::nullopt)
            .transform([&suffix](ON_wString written) {
                written += suffix;
                return written;
            })
            .value_or(text_of(stated.rows, stated.format.get().unset));
    }) | std::ranges::to<std::vector>();
}

auto decimal_of(const Stated& stated, int digits) {
    return [places = digits >= 0 ? digits : units_of(stated.document).DistanceDisplayPrecision(),
               zeros = digits >= 0 ? ON_DimStyle::suppress_zero::None : ON_DimStyle::suppress_zero::SuppressTrailing,
               separator = dimstyle_of(stated.document).DecimalSeparator()](double value) {
        ON_wString text;
        ON_TextContent::FormatLength(value, ON_DimStyle::LengthDisplay::ModelUnits, 0.0, places, zeros, false, separator, text);
        return text;
    };
}

auto angle_text(ON_DimStyle& style, int resolution, double value) -> ON_wString {
    style.SetAngleResolution(style.AngleFormat() == ON_DimStyle::angle_format::DegMinSec ? digits_of(value * ON_RADIANS_TO_DEGREES, resolution, sexagesimal) : resolution);
    ON_wString text;
    ON_TextContent::FormatAngleMeasurement(value, &style, nullptr, text);
    return text;
}

auto length_texts(const Stated& stated, std::span<const double> values) -> std::vector<ON_wString> {
    ON_3dmUnitsAndTolerances units = units_of(stated.document);
    units.SetDistanceDisplayPrecision(stated.digits >= 0 ? stated.digits : units.DistanceDisplayPrecision());
    const auto linear = [&units](double value) {
        ON_wString text;
        RhinoFormatNumber(value, units, text, true);
        return text;
    };
    const auto powered = [&] {
        return texts_of(stated, values, [write = decimal_of(stated, units.DistanceDisplayPrecision()), power = power_of(stated.format.get().dimension, units.m_unit_system)](double value) {
            return write(value) + power;
        });
    };
    return !stated.document ? texts_of(stated, values, decimal_of(stated, stated.digits)) : stated.format.get().dimension > 1 ? powered() : texts_of(stated, values, linear);
}

auto angle_texts(const Stated& stated, std::span<const double> values) -> std::vector<ON_wString> {
    ON_DimStyle style{dimstyle_of(stated.document)};
    style.SetAngleFormat(ON_DimStyle::AngleFormatFromUnsigned(stated.format.get().angle));
    return texts_of(stated, values, [&style, resolution = stated.digits >= 0 ? stated.digits : style.AngleResolution()](double value) { return angle_text(style, resolution, value); });
}

auto number_texts(const Stated& stated, std::span<const double> values) -> std::vector<ON_wString> {
    return texts_of(stated, values, [write = decimal_of(stated, stated.digits), factor = stated.format.get().factor](double value) { return write(value * factor); });
}

auto split_texts(const Stated& stated, std::span<const double> values) -> std::vector<ON_wString> {
    struct Split {
        std::wstring after;
        double rest;
        int places;
    };

    const int places = std::clamp(stated.digits, 0, 15);
    const double scale = std::pow(10.0, places);
    const auto peel = [&](const Split& held, const rasm_rhino_piece& piece) {
        const double unit = held.places > 0 ? scale : 1.0;
        const double part = std::fmod(held.rest, piece.radix);
        const double shown = std::round(part * unit) / unit;
        const bool carries = shown >= piece.radix;
        const int width = std::clamp(piece.padding, 0, 64) + (held.places > 0 ? held.places + 1 : 0);
        return Split{
            .after = std::format(L"{}{:0{}.{}f}{}", std::wstring_view{text_of(stated.rows, piece.separator)}, carries ? 0.0 : shown, width, held.places, held.after),
            .rest = std::round((held.rest - part) / piece.radix) + (carries ? 1.0 : 0.0),
            .places = 0,
        };
    };
    return texts_of(stated, values, [&](double value) {
        const double whole = std::round(std::fabs(value) * scale) / scale;
        const auto written = [&] {
            const Split leading = std::ranges::fold_left(slice(stated.rows.get().pieces, stated.format.get().pieces) | std::views::reverse, Split{.after = {}, .rest = whole, .places = places}, peel);
            return ON_wString{std::format(L"{:.{}f}{}", std::copysign(leading.rest, whole > 0.0 ? value : 1.0), leading.places, leading.after).c_str()};
        };
        return std::isfinite(whole) ? std::optional{written()} : std::nullopt;
    });
}

auto item_texts(const Stated& stated, std::span<const double> values) -> std::vector<ON_wString> {
    return texts_of(stated, values, [&, items = slice(stated.rows.get().texts, stated.format.get().items)](double value) {
        const double index = std::round(value);
        return index >= 0.0 && index < static_cast<double>(items.size()) ? std::optional{text_of(stated.rows, items[static_cast<std::size_t>(index)])} : std::nullopt;
    });
}

// --- [READING]

auto angle_unit_of(const rasm_rhino_format& format) -> ON::AngleUnitSystem {
    constexpr std::array units{ON::AngleUnitSystem::Degrees, ON::AngleUnitSystem::Degrees, ON::AngleUnitSystem::Radians, ON::AngleUnitSystem::Gradians};
    static_assert(units.size() == magic_enum::enum_count<ON_DimStyle::angle_format>());
    return units[std::to_underlying(ON_DimStyle::AngleFormatFromUnsigned(format.angle))];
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

auto split_value(const Stated& stated, const ON_wString& text, const ON_ParseSettings& settings) -> std::expected<double, Parse_error> {
    struct Split {
        std::wstring_view remaining;
        std::expected<double, Parse_error> magnitude;
    };

    const std::span<const rasm_rhino_piece> pieces = slice(stated.rows.get().pieces, stated.format.get().pieces);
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
    const auto consume = [&stated, &add](const Split& held, const rasm_rhino_piece& piece) -> std::optional<Split> {
        const std::wstring_view separator{text_of(stated.rows, piece.separator)};
        const std::size_t end = separator.empty() ? std::wstring_view::npos : held.remaining.find(separator);
        return end == std::wstring_view::npos ? std::nullopt
                                              : std::optional{Split{
                                                    .remaining = held.remaining.substr(end + separator.size()),
                                                    .magnitude = add(held.magnitude, held.remaining.substr(0U, end), piece.radix),
                                                }};
    };
    const auto split = std::ranges::fold_left(pieces,
        pieces.empty() ? std::nullopt : std::optional{Split{.remaining = written.substr(negative ? 1U : 0U), .magnitude = 0.0}},
        [&consume](const std::optional<Split>& held, const rasm_rhino_piece& piece) { return held.and_then([&](const Split& reached) { return consume(reached, piece); }); });
    return split ? add(split->magnitude, split->remaining, negative ? -1.0 : 1.0) : number_value(text, settings);
}

auto length_value(const Stated& stated, const ON_wString& text, const ON_ParseSettings& settings) -> std::expected<double, Parse_error> {
    const ON_UnitSystem& units = units_of(stated.document).m_unit_system;
    const int dimension = stated.format.get().dimension;
    return dimension > 1 ? number_value(without(text, power_of(dimension, units)), settings) : parse_with(text, [&](const wchar_t* characters, int count, ON_ParseSettings* results, double* value) {
        return ON_ParseLengthExpression(characters, count, settings, units, value, results, nullptr);
    });
}

auto angle_value(const Stated&, const ON_wString& text, const ON_ParseSettings& settings) -> std::expected<double, Parse_error> {
    return parse_with(text, [&settings](const wchar_t* characters, int count, ON_ParseSettings* results, double* value) {
        return ON_ParseAngleExpression(characters, count, settings, ON::AngleUnitSystem::Radians, value, results, nullptr);
    });
}

auto factored_value(const Stated& stated, const ON_wString& text, const ON_ParseSettings& settings) -> std::expected<double, Parse_error> {
    return number_value(text, settings).transform([&stated](double number) { return number / stated.format.get().factor; });
}

auto item_value(const Stated& stated, const ON_wString& text, const ON_ParseSettings&) -> std::expected<double, Parse_error> {
    const std::span<const rasm_rhino_range> items = slice(stated.rows.get().texts, stated.format.get().items);
    const auto found = std::ranges::find_if(items, [&](rasm_rhino_range item) { return text_of(stated.rows, item).EqualOrdinal(text, true); });
    return found == items.end() ? std::unexpected{Parse_error::invalid} : std::expected<double, Parse_error>{static_cast<double>(found - items.begin())};
}

// --- [KINDS]

struct Kind {
    auto (*write)(const Stated& stated, std::span<const double> values) -> std::vector<ON_wString>;
    auto (*read)(const Stated& stated, const ON_wString& text, const ON_ParseSettings& settings) -> std::expected<double, Parse_error>;
};

constexpr std::array kinds{
    Kind{.write = &length_texts, .read = &length_value},
    Kind{.write = &angle_texts, .read = &angle_value},
    Kind{.write = &number_texts, .read = &factored_value},
    Kind{.write = &split_texts, .read = &split_value},
    Kind{.write = &item_texts, .read = &item_value},
};

static_assert(kinds.size() == magic_enum::enum_count<rasm_rhino_format_kind>());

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
        ON_DimStyle style{dimstyle_of(document)};
        return signed_text(by, angle_text(style, style.AngleResolution(), by));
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
    return format.kind == rasm_rhino_format_kind_angle ? ON::AngleUnitScale(ON::AngleUnitSystem::Radians, angle_unit_of(format)) : format.kind == rasm_rhino_format_kind_number ? format.factor : 1.0;
}

auto format(const Rows& rows, const rasm_rhino_format& format, double value, std::optional<const CRhinoDoc&> document) -> ON_wString {
    return kinds[format.kind].write({.rows = rows, .format = format, .document = document, .digits = format.digits}, std::array{value}).front();
}

auto parse(const Rows& rows, const rasm_rhino_format& format, const ON_wString& text, std::optional<const CRhinoDoc&> document) -> std::expected<double, Parse_error> {
    const ON_ParseSettings settings{units_of(document).m_unit_system, angle_unit_of(format), RhinoApp().AppSettings().AppearanceSettings().m_language_identifier};
    const Stated stated{.rows = rows, .format = format, .document = document, .digits = format.digits};
    return kinds[format.kind].read(stated, without(text, text_of(rows, format.suffix)), settings).and_then([](double value) {
        return ON_IsValid(value) ? std::expected<double, Parse_error>{value} : std::unexpected{Parse_error::invalid};
    });
}

// --- [GRADUATIONS]

auto graduation_digits(const rasm_rhino_format& stated, const rasm_rhino_graduation& graduation, ON::OBSOLETE_DistanceDisplayMode mode) -> int {
    const bool angular = stated.kind == rasm_rhino_format_kind_angle;
    const bool fractional = stated.kind == rasm_rhino_format_kind_length && stated.dimension <= 1 && mode != ON::OBSOLETE_DistanceDisplayMode::Decimal;
    auto& place = fractional ? positional<2.0> : angular && ON_DimStyle::AngleFormatFromUnsigned(stated.angle) == ON_DimStyle::angle_format::DegMinSec ? sexagesimal : positional<10.0>;
    return stated.digits >= 0 || graduation.marks.count != 0U || stated.kind == rasm_rhino_format_kind_item ? stated.digits : digits_of(graduation.step * scale_of(stated), angular ? 6 : 7, place);
}

auto tick_labels_of(const Rows& rows, const rasm_rhino_graduation& graduation, std::span<const Major> majors, std::optional<const CRhinoDoc&> document) -> std::vector<ON_wString> {
    const rasm_rhino_format& stated = rows.formats[graduation.format];
    const double items = stated.items.count;
    const bool itemized = stated.kind == rasm_rhino_format_kind_item;
    const bool wraps = graduation.marks.count == 0U && stated.items.count > 0U;
    const std::vector<double> values = majors | std::views::transform([&](const Major& major) {
        return !itemized ? major.value : wraps ? major.index - (items * std::floor(major.index / items)) : major.index;
    }) | std::ranges::to<std::vector>();
    return kinds[stated.kind].write({.rows = rows, .format = stated, .document = document, .digits = graduation_digits(stated, graduation, units_of(document).DistanceDisplayMode())}, values);
}

auto tick_label_of(const Rows& rows, const rasm_rhino_graduation& graduation, double value, double index, std::optional<const CRhinoDoc&> document) -> ON_wString {
    return tick_labels_of(rows, graduation, std::array{Major{.value = value, .index = index}}, document).front();
}

// --- [READOUTS]

auto readout_text_of(const Reader& reader, rasm_rhino_range readout, std::optional<const CRhinoDoc&> document) -> ON_wString {
    const Rows& rows = reader.rows();
    const auto written = [&](const rasm_rhino_readout_run& run) {
        return run.kind == rasm_rhino_readout_kind_text    ? text_of(rows, run.text)
               : run.kind == rasm_rhino_readout_kind_value ? format(rows, rows.formats[run.format], evaluate(reader, run.value), document)
                                                           : displacement_of(reader, document);
    };
    return std::ranges::fold_left(slice(rows.readout_runs, readout) | std::views::transform(written), ON_wString{}, [](ON_wString text, const ON_wString& part) {
        text += part;
        return text;
    });
}

}
