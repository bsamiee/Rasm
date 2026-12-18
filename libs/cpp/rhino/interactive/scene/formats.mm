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

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::scene {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Stated {
    std::reference_wrapper<const Rows> rows;
    std::reference_wrapper<const rhino_format> format;
    std::optional<const CRhinoDoc&> document;
    int digits;
};

struct Angle_unit {
    ON_DimStyle::angle_format format;
    ON::AngleUnitSystem unit;
};

struct Length_display {
    ON_DimStyle::LengthDisplay display;
    ON::OBSOLETE_DistanceDisplayMode mode;
    std::optional<ON::LengthUnitSystem> output_unit;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DOCUMENTS]

auto units_of(std::optional<const CRhinoDoc&> document) -> ON_3dmUnitsAndTolerances {
    const auto unitless = [] {
        ON_3dmUnitsAndTolerances settings;
        settings.m_unit_system = ON_UnitSystem::None;
        return settings;
    };
    return document ? document->Properties().ModelUnitsAndTolerances() : unitless();
}

auto dimstyle_of(std::optional<const CRhinoDoc&> document) -> const ON_DimStyle& {
    return document ? static_cast<const ON_DimStyle&>(document->m_dimstyle_table.CurrentDimStyle()) : ON_DimStyle::Default;
}

auto power_of(int dimension, const ON_UnitSystem& units) -> ON_wString {
    constexpr std::array exponents{L"", L"", L"²", L"³"};
    const auto name = [&] { return units.IsCustomUnitSystem() ? units.UnitSystemName() : ON_wString{RhinoLocalizedUnitSystemName(false, false, true, units)}; };
    return units.IsSet() ? ON_wString{L" "} + name() + exponents[static_cast<std::size_t>(std::clamp(dimension, 1, 3))] : ON_wString{};
}

auto length_display_of(const ON_3dmUnitsAndTolerances& units, int dimension) -> Length_display {
    constexpr std::array displays{
        Length_display{.display = ON_DimStyle::LengthDisplay::ModelUnits, .mode = ON::OBSOLETE_DistanceDisplayMode::Decimal, .output_unit = std::nullopt},
        Length_display{.display = ON_DimStyle::LengthDisplay::InchesFractional, .mode = ON::OBSOLETE_DistanceDisplayMode::Fractional, .output_unit = std::nullopt},
        Length_display{.display = ON_DimStyle::LengthDisplay::FeetAndInches, .mode = ON::OBSOLETE_DistanceDisplayMode::FeetInches, .output_unit = ON::LengthUnitSystem::Feet}
    };
    static_assert(indexed(displays, &Length_display::mode));
    const auto mode = dimension > 1 ? ON::OBSOLETE_DistanceDisplayMode::Decimal : units.DistanceDisplayMode();
    const Length_display& shown = displays[std::to_underlying(mode)];
    return shown.output_unit && !units.m_unit_system.IsSet() ? displays.front() : shown;
}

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

auto measure_of(const Stated& stated, int digits, ON_DimStyle::LengthDisplay display) {
    return [places = digits >= 0 ? digits : units_of(stated.document).DistanceDisplayPrecision(),
               zeros = digits >= 0 ? ON_DimStyle::suppress_zero::None : ON_DimStyle::suppress_zero::SuppressTrailing,
               separator = dimstyle_of(stated.document).DecimalSeparator(),
               display](double value) {
        ON_wString text;
        const bool written = ON_TextContent::FormatLength(std::fabs(value), display, 0.0, places, zeros, false, separator, text);
        text.TrimLeft();
        return written ? std::optional{ON_wString{value < 0.0 ? L"-" : L""} + text} : std::nullopt;
    };
}

auto angle_text(ON_DimStyle style, int resolution, double value) -> std::optional<ON_wString> {
    style.SetAngleResolution(style.AngleFormat() == ON_DimStyle::angle_format::DegMinSec ? digits_of(value * ON_RADIANS_TO_DEGREES, resolution, sexagesimal) : resolution);
    ON_wString text;
    return ON_TextContent::FormatAngleMeasurement(value, &style, nullptr, text) ? std::optional{text} : std::nullopt;
}

auto length_writer(const Stated& stated) -> std::function<std::optional<ON_wString>(double)> {
    const ON_3dmUnitsAndTolerances units = units_of(stated.document);
    const int dimension = stated.format.get().dimension;
    const Length_display shown = length_display_of(units, dimension);
    return [write = measure_of(stated, stated.document && stated.digits < 0 ? units.DistanceDisplayPrecision() : stated.digits, shown.display),
               scale = shown.output_unit.transform([&units](ON::LengthUnitSystem unit) { return ON::UnitScale(units.m_unit_system, unit); }).value_or(1.0),
               named = shown.output_unit ? ON_wString{} : power_of(dimension, units.m_unit_system)](
               double value) { return write(value * scale).transform([&named](const ON_wString& text) { return text + named; }); };
}

auto angle_writer(const Stated& stated) -> std::function<std::optional<ON_wString>(double)> {
    ON_DimStyle style{dimstyle_of(stated.document)};
    style.SetAngleFormat(ON_DimStyle::AngleFormatFromUnsigned(stated.format.get().angle));
    const int resolution = stated.digits >= 0 ? stated.digits : style.AngleResolution();
    return [style, resolution](double value) { return angle_text(style, resolution, value); };
}

auto number_writer(const Stated& stated) -> std::function<std::optional<ON_wString>(double)> {
    return [write = measure_of(stated, stated.digits, ON_DimStyle::LengthDisplay::ModelUnits), factor = stated.format.get().factor](double value) { return write(value * factor); };
}

auto split_writer(const Stated& stated) -> std::function<std::optional<ON_wString>(double)> {
    struct Split {
        std::wstring after;
        double rest;
        int places;
    };

    const int places = std::clamp(stated.digits, 0, 15);
    return [stated, places, scale = std::pow(10.0, places)](double value) {
        const auto peel = [&stated, scale](const Split& held, const rhino_piece& piece) {
            const double unit = held.places > 0 ? scale : 1.0;
            const double part = std::fmod(held.rest, piece.radix);
            const double shown = std::round(part * unit) / unit;
            const bool carries = shown >= piece.radix;
            const int width = std::clamp(piece.padding, 0, 64) + (held.places > 0 ? held.places + 1 : 0);
            return Split{
                .after = std::format(L"{}{:0{}.{}f}{}", std::wstring_view{text_of(stated.rows, piece.separator)}, carries ? 0.0 : shown, width, held.places, held.after),
                .rest = std::round((held.rest - part) / piece.radix) + (carries ? 1.0 : 0.0),
                .places = 0
            };
        };
        const double whole = std::round(std::fabs(value) * scale) / scale;
        const auto written = [&] {
            const Split leading = std::ranges::fold_left(slice(stated.rows.get().pieces, stated.format.get().pieces) | std::views::reverse, Split{.after = {}, .rest = whole, .places = places}, peel);
            return ON_wString{std::format(L"{:.{}f}{}", std::copysign(leading.rest, whole > 0.0 ? value : 1.0), leading.places, leading.after).c_str()};
        };
        return std::isfinite(whole) ? std::optional{written()} : std::nullopt;
    };
}

auto item_writer(const Stated& stated) -> std::function<std::optional<ON_wString>(double)> {
    return [&rows = stated.rows.get(), items = slice(stated.rows.get().texts, stated.format.get().items)](double value) {
        const double index = std::round(value);
        return index >= 0.0 && index < static_cast<double>(items.size()) ? std::optional{text_of(rows, items[static_cast<std::size_t>(index)])} : std::nullopt;
    };
}

// --- [READING]

auto angle_unit_of(const rhino_format& format) -> ON::AngleUnitSystem {
    constexpr std::array units{
        Angle_unit{.format = ON_DimStyle::angle_format::DecimalDegrees, .unit = ON::AngleUnitSystem::Degrees},
        Angle_unit{.format = ON_DimStyle::angle_format::DegMinSec, .unit = ON::AngleUnitSystem::Degrees},
        Angle_unit{.format = ON_DimStyle::angle_format::Radians, .unit = ON::AngleUnitSystem::Radians},
        Angle_unit{.format = ON_DimStyle::angle_format::Grads, .unit = ON::AngleUnitSystem::Gradians}
    };
    static_assert(indexed(units, &Angle_unit::format));
    return units[std::to_underlying(ON_DimStyle::AngleFormatFromUnsigned(format.angle))].unit;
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

    const std::span<const rhino_piece> pieces = slice(stated.rows.get().pieces, stated.format.get().pieces);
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
    const auto consume = [&stated, &add](const Split& held, const rhino_piece& piece) -> std::optional<Split> {
        const std::wstring_view separator{text_of(stated.rows, piece.separator)};
        const std::size_t end = separator.empty() ? std::wstring_view::npos : held.remaining.find(separator);
        return end == std::wstring_view::npos
                   ? std::nullopt
                   : std::optional{Split{.remaining = held.remaining.substr(end + separator.size()), .magnitude = add(held.magnitude, held.remaining.substr(0U, end), piece.radix)}};
    };
    const auto split = std::ranges::fold_left(pieces,
        pieces.empty() ? std::nullopt : std::optional{Split{.remaining = written.substr(negative ? 1U : 0U), .magnitude = 0.0}},
        [&consume](const std::optional<Split>& held, const rhino_piece& piece) { return held.and_then([&](const Split& reached) { return consume(reached, piece); }); });
    return split ? add(split->magnitude, split->remaining, negative ? -1.0 : 1.0) : number_value(text, settings);
}

auto length_value(const Stated& stated, const ON_wString& text, const ON_ParseSettings& settings) -> std::expected<double, Parse_error> {
    const ON_UnitSystem units = units_of(stated.document).m_unit_system;
    const int dimension = stated.format.get().dimension;
    const ON_wString tail = dimension > 1 || units.IsCustomUnitSystem() ? power_of(dimension, units) : ON_wString{};
    const bool named = tail.IsNotEmpty() && std::wstring_view{text}.ends_with(std::wstring_view{tail});
    return dimension > 1 || !units.IsSet() || named ? number_value(text.Left(text.Length() - (named ? tail.Length() : 0)), settings)
                                                    : parse_with(text, [&](const wchar_t* characters, int, ON_ParseSettings* results, double* value) {
                                                          return ON_ParseLengthExpression(characters, -1, settings, units, value, results, nullptr);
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
    const std::span<const rhino_range> items = slice(stated.rows.get().texts, stated.format.get().items);
    const auto found = std::ranges::find_if(items, [&](rhino_range item) { return text_of(stated.rows, item).EqualOrdinal(text, true); });
    return found == items.end() ? std::unexpected{Parse_error::invalid} : std::expected<double, Parse_error>{static_cast<double>(found - items.begin())};
}

// --- [KINDS]

struct Kind {
    rhino_format_kind kind;
    auto (*writer)(const Stated& stated) -> std::function<std::optional<ON_wString>(double)>;
    auto (*read)(const Stated& stated, const ON_wString& text, const ON_ParseSettings& settings) -> std::expected<double, Parse_error>;
};

constexpr std::array kinds{
    Kind{.kind = rhino_format_kind_length, .writer = &length_writer, .read = &length_value},
    Kind{.kind = rhino_format_kind_angle, .writer = &angle_writer, .read = &angle_value},
    Kind{.kind = rhino_format_kind_number, .writer = &number_writer, .read = &factored_value},
    Kind{.kind = rhino_format_kind_split, .writer = &split_writer, .read = &split_value},
    Kind{.kind = rhino_format_kind_item, .writer = &item_writer, .read = &item_value}
};

static_assert(indexed(kinds, &Kind::kind));

auto writer_of(const Stated& stated) {
    return [write = kinds[stated.format.get().kind].writer(stated), &unset = text_of(stated.rows, stated.format.get().unset), &suffix = text_of(stated.rows, stated.format.get().suffix)](
               double value) { return (ON_IsValid(value) ? write(value) : std::nullopt).transform([&suffix](const ON_wString& written) { return written + suffix; }).value_or(unset); };
}

// --- [DISPLACEMENTS]

auto dragged_motions(const Reader& reader) -> std::span<const rhino_motion> {
    const Rows& rows = reader.rows();
    const auto pressed = reader.list().interaction.held().and_then([&rows, &reader](std::uint32_t held) { return rows.parts[held].group == reader.row().group ? std::optional{held} : std::nullopt; });
    return drag_slice(rows, pressed, rows.motions, &rhino_drag::motions);
}

auto displacement_of(const Reader& reader, std::optional<const CRhinoDoc&> document) -> ON_wString {
    const List_snapshot& list = reader.list();
    const Rows& rows = reader.rows();
    const std::span<const rhino_motion> motions = dragged_motions(reader);
    const auto turns = [](const rhino_motion& motion) { return motion.kind == rhino_motion_kind_rotate && moves_plane(motion) && std::has_single_bit(motion.axes); };
    const auto written = motions | std::views::filter(std::not_fn(turns)) | std::views::transform([](const rhino_motion& motion) {
        return indices_of(motion.components);
    }) | std::views::join | std::ranges::to<std::flat_set<std::uint32_t>>();
    const auto difference = [&reader, &list](std::uint32_t component) { return reader.value(component) - list.values[component].initial; };
    const auto moved = [&reader, &list](std::uint32_t component) { return !equal(reader.value(component), list.values[component].initial); };
    const auto listed = [&written, &moved, still = std::ranges::none_of(written, moved)](std::uint32_t component) { return moved(component) || (still && component == *written.begin()); };
    const auto signed_text = [](double by, const ON_wString& shown) { return ON_wString{by > 0.0 ? L"+" : L""} + shown; };
    const auto slid = [&](std::uint32_t component) {
        const double by = moved(component) ? difference(component) : 0.0;
        return signed_text(by, format(rows, rows.formats[rows.components[component].format], by, document));
    };
    const auto turned = [&](const rhino_motion& motion) {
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
        const ON_DimStyle& style = dimstyle_of(document);
        return angle_text(style, style.AngleResolution(), by).transform([&](const ON_wString& shown) { return signed_text(by, shown); });
    };
    const auto joined = [](ON_wString text, const ON_wString& part) {
        text += text.IsEmpty() ? L"Δ " : L", ";
        text += part;
        return text;
    };
    return std::ranges::fold_left(motions | std::views::filter(turns) | std::views::transform(turned) | std::views::join,
        std::ranges::fold_left(written | std::views::filter(listed) | std::views::transform(slid), ON_wString{}, joined),
        joined);
}

}

// --- [FORMATS]

auto formatting_of(std::optional<const CRhinoDoc&> document) -> Formatting {
    const ON_3dmUnitsAndTolerances units = units_of(document);
    return {.units = units.m_unit_system, .mode = units.DistanceDisplayMode(), .precision = units.DistanceDisplayPrecision(), .dimstyle = dimstyle_of(document).ContentHash()};
}

auto scale_of(const rhino_format& format) -> double {
    switch (format.kind) {
    case rhino_format_kind_angle:
        return ON::AngleUnitScale(ON::AngleUnitSystem::Radians, angle_unit_of(format));
    case rhino_format_kind_number:
        return format.factor;
    case rhino_format_kind_length:
    case rhino_format_kind_split:
    case rhino_format_kind_item:
        return 1.0;
    }
    __builtin_verbose_trap("scene", "format kind outside rhino_format_kind");
}

auto format(const Rows& rows, const rhino_format& format, double value, std::optional<const CRhinoDoc&> document) -> ON_wString {
    return writer_of({.rows = rows, .format = format, .document = document, .digits = format.digits})(value);
}

auto parse(const Rows& rows, const rhino_format& format, const ON_wString& text, std::optional<const CRhinoDoc&> document) -> std::expected<double, Parse_error> {
    ON_ParseSettings settings{units_of(document).m_unit_system, angle_unit_of(format), RhinoApp().AppSettings().AppearanceSettings().m_language_identifier};
    settings.SetParseCommaAsDecimalPoint(settings.ParseCommaAsDecimalPoint() || dimstyle_of(document).DecimalSeparator() == L',');
    const Stated stated{.rows = rows, .format = format, .document = document, .digits = format.digits};
    const ON_wString expression = without(text, text_of(rows, format.suffix));
    const std::wstring_view input{expression};
    const auto mixed = [&](std::size_t space) {
        const auto fraction = input.substr(space + 1U);
        const auto bar = std::ranges::find_if(fraction, [&](wchar_t character) { return settings.IsRationalNumberFractionBar(static_cast<ON__UINT32>(character)); });
        const auto digit = [&](wchar_t character) { return settings.IsDigit(static_cast<ON__UINT32>(character)) != 0; };
        return space != 0U && digit(input[space - 1U]) && bar != fraction.end() && bar != fraction.begin() && std::ranges::all_of(fraction.begin(), bar, digit);
    };
    const auto space = input.find(L' ');
    const bool fraction = (format.kind == rhino_format_kind_length || format.kind == rhino_format_kind_number) && space != std::wstring_view::npos && mixed(space);
    const auto normalized = fraction ? expression.Left(static_cast<int>(space)) + L"-" + expression.Mid(static_cast<int>(space + 1U)) : expression;
    return kinds[format.kind].read(stated, normalized, settings).and_then([](double value) {
        return ON_IsValid(value) ? std::expected<double, Parse_error>{value} : std::unexpected{Parse_error::invalid};
    });
}

// --- [GRADUATIONS]

auto tick_writer_of(const Rows& rows, const rhino_graduation& graduation, std::optional<const CRhinoDoc&> document) -> std::function<ON_wString(const Major&)> {
    const rhino_format& stated = rows.formats[graduation.format];
    const bool angular = stated.kind == rhino_format_kind_angle;
    const bool itemized = stated.kind == rhino_format_kind_item;
    const ON_3dmUnitsAndTolerances units = units_of(document);
    const Length_display length = length_display_of(units, stated.dimension);
    const bool fractional = stated.kind == rhino_format_kind_length && length.mode != ON::OBSOLETE_DistanceDisplayMode::Decimal;
    const double scale = fractional && length.output_unit ? ON::UnitScale(units.m_unit_system, ON::LengthUnitSystem::Inches) : scale_of(stated);
    auto& place = fractional ? positional<2.0> : angular && ON_DimStyle::AngleFormatFromUnsigned(stated.angle) == ON_DimStyle::angle_format::DegMinSec ? sexagesimal : positional<10.0>;
    const int digits = stated.digits >= 0 || graduation.marks.count != 0U || itemized ? stated.digits : digits_of(graduation.step * scale, angular ? 6 : 7, place);
    const double items = stated.items.count;
    const bool wraps = graduation.marks.count == 0U && stated.items.count > 0U;
    return [write = writer_of({.rows = rows, .format = stated, .document = document, .digits = digits}), items, itemized, wraps](const Major& major) {
        return write(!itemized ? major.value : wraps ? major.index - (items * std::floor(major.index / items)) : major.index);
    };
}

// --- [READOUTS]

auto readout_digest_of(const Reader& reader, rhino_range readout) -> std::uint64_t {
    const std::span<const rhino_readout_run> runs = slice(reader.rows().readout_runs, readout);
    const bool displaced = std::ranges::contains(runs, rhino_readout_kind_displacement, &rhino_readout_run::kind);
    auto components = (displaced ? dragged_motions(reader) : std::span<const rhino_motion>{})
                      | std::views::transform([](const rhino_motion& motion) static { return indices_of(motion.components); })
                      | std::views::join;
    return std::ranges::fold_left(components, digest_of(reader, runs), [&reader](std::uint64_t digest, std::uint32_t component) {
        const auto [from, to] = std::array{reader.list().values[component].initial, reader.value(component)};
        return mixed(mixed(mixed(digest, component), std::bit_cast<std::uint64_t>(from)), std::bit_cast<std::uint64_t>(to));
    });
}

auto readout_words_of(const Reader& reader, rhino_range readout, std::uint32_t font, std::optional<const CRhinoDoc&> document) -> std::vector<Word> {
    const Rows& rows = reader.rows();
    const auto stated = [&reader](const rhino_readout_run& run) { return !(evaluate(reader, run.unless) > 0.0); };
    const auto written = [&](const rhino_readout_run& run) {
        switch (run.kind) {
        case rhino_readout_kind_text:
            return text_of(rows, run.text);
        case rhino_readout_kind_value:
            return format(rows, rows.formats[run.format], evaluate(reader, run.value), document);
        case rhino_readout_kind_displacement:
            return displacement_of(reader, document);
        }
        __builtin_verbose_trap("scene", "readout kind outside rhino_readout_kind");
    };
    return slice(rows.readout_runs, readout) | std::views::filter(stated) | std::views::transform([&](const rhino_readout_run& run) {
        return Word{
            .text = written(run),
            .font = run.font.count == 0U ? font : run.font.first,
            .field = run.field,
            .format = run.format,
            .accelerator = run.accelerator,
            .refused = evaluate(reader, run.refused) > 0.0,
            .accent = evaluate(reader, run.accent) > 0.0,
            .tabular = run.kind != rhino_readout_kind_text,
            .size = evaluate(reader, run.size)
        };
    }) | std::ranges::to<std::vector>();
}

}
