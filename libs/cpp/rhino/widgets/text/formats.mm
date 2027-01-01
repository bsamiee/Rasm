#include "formats.hxx"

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
#include <vector>

#import <Foundation/NSCharacterSet.h>

#include "rhino/identities.h"
#include "rhino/identities.hxx"
#include "rhino/widgets/drawing/views.hxx"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hxx"
#include "rhino/widgets/lists/evaluations.hxx"
#include "rhino/widgets/lists/motions.hxx"
#include "rhino/widgets/lists/rows.hxx"
#include "rhino/widgets/lists/scalars.hxx"
#include "rhino/widgets/primitives/rulers.hxx"

#include "lettering.hxx"

namespace rhino::widgets {

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr std::array arabic_zeros{L'\u0660', L'\u06F0'};

}

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Stated {
    std::reference_wrapper<const Rows> rows;
    std::reference_wrapper<const rhino_format> format;
    std::optional<const ON_3dmUnitsAndTolerances&> units;
    std::reference_wrapper<const ON_DimStyle> dimensions;
    int digits;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DOCUMENTS]

auto units_of(std::optional<const CRhinoDoc&> document, ON::active_space space) -> std::optional<const ON_3dmUnitsAndTolerances&> {
    return document.transform([space](const CRhinoDoc& held) -> const ON_3dmUnitsAndTolerances& { return values::units_in(held, space); });
}

auto unit_system_of(std::optional<const ON_3dmUnitsAndTolerances&> units) -> const ON_UnitSystem& { return units ? units->m_unit_system : ON_UnitSystem::None; }

auto dimstyle_of(std::optional<const CRhinoDoc&> document) -> const ON_DimStyle& {
    return document ? static_cast<const ON_DimStyle&>(document->m_dimstyle_table.CurrentDimStyle()) : ON_DimStyle::Default;
}

auto stated_of(const Rows& rows, const rhino_format& format, std::optional<const CRhinoDoc&> document, ON::active_space space) -> Stated {
    return {.rows = rows, .format = format, .units = units_of(document, space), .dimensions = dimstyle_of(document), .digits = format.digits};
}

auto power_of(int dimension, const ON_UnitSystem& units) -> ON_wString {
    constexpr std::array exponents{L"", L"", L"²", L"³"};
    const ON_wString name = !units.IsSet() ? ON_wString{} : units.IsCustomUnitSystem() ? units.UnitSystemName() : ON_wString{RhinoLocalizedUnitSystemName(false, false, true, units)};
    return name.IsNotEmpty() ? ON_wString{L" "} + name + exponents[static_cast<std::size_t>(std::clamp(dimension, 1, 3))] : ON_wString{};
}

auto length_display_of(const ON_3dmUnitsAndTolerances& units, int dimension) -> ON_DimStyle::LengthDisplay {
    switch (dimension > 1 ? ON::OBSOLETE_DistanceDisplayMode::Decimal : units.DistanceDisplayMode()) {
    case ON::OBSOLETE_DistanceDisplayMode::Decimal:
        return ON_DimStyle::LengthDisplay::ModelUnits;
    case ON::OBSOLETE_DistanceDisplayMode::Fractional:
        return ON_DimStyle::LengthDisplay::InchesFractional;
    case ON::OBSOLETE_DistanceDisplayMode::FeetInches:
        return units.m_unit_system.IsSet() ? ON_DimStyle::LengthDisplay::FeetAndInches : ON_DimStyle::LengthDisplay::ModelUnits;
    }
    __builtin_verbose_trap("drawing", "display mode outside OBSOLETE_DistanceDisplayMode");
}

// --- [WRITING]

template <double Base>
auto positional(int places) -> double {
    return std::pow(Base, -places);
}

auto sexagesimal(int places) -> double { return places <= 1 ? std::pow(60.0, -std::max(places, 0)) : positional<10.0>(places - 2) / 3600.0; }

auto digits_of(double value, int deepest, double (&place)(int)) -> int {
    const int limit = std::max(deepest, 0);
    const auto rounded = [value, &place](int places) {
        const double unit = place(places);
        return std::round(value / unit) * unit;
    };
    const double tolerance = std::max(0.5 * place(limit), ON_SQRT_EPSILON * std::fabs(value));
    const auto coarse = [&rounded, tolerance, exact = rounded(limit)](int places) { return std::fabs(rounded(places) - exact) > tolerance; };
    return static_cast<int>(std::ranges::distance(std::views::indices(limit) | std::views::take_while(coarse)));
}

auto first_digit_of(std::uint16_t zero) -> wchar_t { return zero == 0U ? L'0' : static_cast<wchar_t>(zero); }

auto is_digit_of(wchar_t first, wchar_t character) -> bool { return character >= first && character - first < 10; }

auto in_digits(std::wstring_view text, std::uint16_t zero, wchar_t separator) -> std::wstring {
    const wchar_t first = first_digit_of(zero);
    const wchar_t point = std::ranges::contains(arabic_zeros, first) ? L'\u066B' : separator;
    const auto written = [=](wchar_t character) { return is_digit_of(L'0', character) ? static_cast<wchar_t>(first + (character - L'0')) : character == separator ? point : character; };
    return text | std::views::transform(written) | std::ranges::to<std::wstring>();
}

auto has_nonzero_digit(const ON_wString& text, std::uint16_t zero = 0U) -> bool {
    const wchar_t first = first_digit_of(zero);
    return std::ranges::any_of(std::wstring_view{text}, [first](wchar_t character) { return character != first && is_digit_of(first, character); });
}

auto measure_of(const Stated& stated, int digits, ON_DimStyle::LengthDisplay display) {
    return [places = digits >= 0 ? digits : stated.units.transform(&ON_3dmUnitsAndTolerances::DistanceDisplayPrecision).value_or(ON_3dmUnitsAndTolerances::Millimeters.DistanceDisplayPrecision()),
               zeros = digits >= 0 ? ON_DimStyle::suppress_zero::None : ON_DimStyle::suppress_zero::SuppressTrailing,
               separator = stated.dimensions.get().DecimalSeparator(),
               zero = stated.format.get().zero,
               display](double value) {
        ON_wString text;
        const bool written = ON_TextContent::FormatLength(std::fabs(value), display, 0.0, places, zeros, false, separator, text);
        text.TrimLeft();
        const bool negative = value < 0.0 && has_nonzero_digit(text);
        return written ? std::optional{ON_wString{negative ? L"-" : L""} + in_digits(std::wstring_view{text}, zero, separator).c_str()} : std::nullopt;
    };
}

auto angle_text(ON_DimStyle style, int resolution, std::uint16_t zero, double value) -> std::optional<ON_wString> {
    style.SetAngleRoundOff(0.0);
    style.SetAngleResolution(style.AngleFormat() == ON_DimStyle::angle_format::DegMinSec ? digits_of(value * ON_RADIANS_TO_DEGREES, resolution, sexagesimal) : resolution);
    ON_wString text;
    const bool written = ON_TextContent::FormatAngleMeasurement(value, &style, nullptr, text);
    const bool negative_zero = written && std::wstring_view{text}.starts_with(L'-') && !has_nonzero_digit(text);
    return written ? std::optional{ON_wString{in_digits(std::wstring_view{text}.substr(negative_zero ? 1U : 0U), zero, style.DecimalSeparator()).c_str()}} : std::nullopt;
}

auto length_writer(const Stated& stated) -> std::function<std::optional<ON_wString>(double)> {
    const int dimension = stated.format.get().dimension;
    const ON_UnitSystem& units = unit_system_of(stated.units);
    const auto shown = stated.units ? length_display_of(*stated.units, dimension) : ON_DimStyle::LengthDisplay::ModelUnits;
    const bool feet = shown == ON_DimStyle::LengthDisplay::FeetAndInches;
    const int precision = stated.units && stated.digits < 0 ? stated.units->DistanceDisplayPrecision() : stated.digits;
    return [write = measure_of(stated, precision, shown), scale = feet ? ON::UnitScale(units, ON::LengthUnitSystem::Feet) : 1.0, named = feet ? ON_wString{} : power_of(dimension, units)](
               double value) { return write(value * scale).transform([&named](const ON_wString& text) { return text + named; }); };
}

auto angle_writer(const Stated& stated) -> std::function<std::optional<ON_wString>(double)> {
    ON_DimStyle style{stated.dimensions.get()};
    style.SetAngleFormat(ON_DimStyle::AngleFormatFromUnsigned(stated.format.get().angle));
    style.SetAngleZeroSuppress(stated.digits >= 0 ? ON_DimStyle::suppress_zero::None : style.AngleZeroSuppress());
    const int resolution = stated.digits >= 0 ? stated.digits : style.AngleResolution();
    return [style, resolution, zero = stated.format.get().zero](double value) { return angle_text(style, resolution, zero, value); };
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
    const auto number = [zero = stated.format.get().zero](double amount, int width, int decimals) { return in_digits(std::format(L"{:0{}.{}f}", amount, width, decimals), zero, L'.'); };
    return [&rows = stated.rows.get(), pieces = slice(stated.rows.get().pieces, stated.format.get().pieces), places, scale = std::pow(10.0, places), number](double value) {
        const auto peel = [&rows, scale, &number](const Split& held, const rhino_piece& piece) {
            const double unit = held.places > 0 ? scale : 1.0;
            const double part = std::fmod(held.rest, piece.radix);
            const double shown = std::round(part * unit) / unit;
            const bool carries = shown >= piece.radix;
            const int width = std::clamp(piece.padding, 0, 64) + (held.places > 0 ? held.places + 1 : 0);
            return Split{
                .after = std::format(L"{}{}{}", std::wstring_view{text_of(rows, piece.separator)}, number(carries ? 0.0 : shown, width, held.places), held.after),
                .rest = std::round((held.rest - part) / piece.radix) + (carries ? 1.0 : 0.0),
                .places = 0
            };
        };
        const double whole = std::round(std::fabs(value) * scale) / scale;
        const auto written = [&] {
            const Split leading = std::ranges::fold_left(pieces | std::views::reverse, Split{.after = {}, .rest = whole, .places = places}, peel);
            return ON_wString{(number(std::copysign(leading.rest, whole > 0.0 ? value : 1.0), 0, leading.places) + leading.after).c_str()};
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
    switch (ON_DimStyle::AngleFormatFromUnsigned(format.angle)) {
    case ON_DimStyle::angle_format::DecimalDegrees:
    case ON_DimStyle::angle_format::DegMinSec:
        return ON::AngleUnitSystem::Degrees;
    case ON_DimStyle::angle_format::Radians:
        return ON::AngleUnitSystem::Radians;
    case ON_DimStyle::angle_format::Grads:
        return ON::AngleUnitSystem::Gradians;
    }
    __builtin_verbose_trap("drawing", "angle format outside ON_DimStyle::angle_format");
}

auto in_ascii(const ON_wString& text, std::uint16_t zero) -> ON_wString {
    const auto plain = [first = first_digit_of(zero)](wchar_t character) {
        const auto digit = is_digit_of(first, character) ? std::optional{static_cast<int>(character - first)} : digit_of(character);
        return digit ? static_cast<wchar_t>(L'0' + *digit) : character == L'\u066A' ? L'%' : character;
    };
    return ON_wString{(std::wstring_view{text} | std::views::transform(plain) | std::ranges::to<std::wstring>()).c_str()};
}

auto without(ON_wString text, ON_wString tail) -> ON_wString {
    text.TrimLeftAndRight();
    tail.TrimLeftAndRight();
    text = text.RemoveSuffix(static_cast<const wchar_t*>(tail), ON_Locale::Ordinal, true);
    text.TrimRight();
    return text;
}

auto normalize_fractions(const ON_wString& expression, const ON_ParseSettings& settings) -> ON_wString {
    const std::wstring_view input{expression};
    const auto digit = [&](wchar_t character) { return settings.IsDigit(static_cast<ON__UINT32>(character)) != 0; };
    const auto mixed = [&](std::size_t separator) {
        const std::wstring_view prefix = input.substr(0U, separator);
        const auto leading = std::ranges::find_last_if(prefix, std::not_fn(digit));
        const bool integer =
            !prefix.empty() && digit(prefix.back())
            && (leading.empty() || (!settings.IsDecimalPoint(static_cast<ON__UINT32>(leading.front())) && !settings.IsRationalNumberFractionBar(static_cast<ON__UINT32>(leading.front()))));
        const std::wstring_view fraction = input.substr(separator + 1U);
        const auto bar = std::ranges::find_if_not(fraction, digit);
        const bool barred = bar != fraction.begin() && bar != fraction.end() && settings.IsRationalNumberFractionBar(static_cast<ON__UINT32>(*bar));
        const std::wstring_view denominator = barred ? fraction.substr(static_cast<std::size_t>(bar - fraction.begin()) + 1U) : std::wstring_view{};
        const auto after = std::ranges::find_if_not(denominator, digit);
        const bool rational = barred && after != denominator.begin() && (after == denominator.end() || !settings.IsDecimalPoint(static_cast<ON__UINT32>(*after)));
        return integer && rational;
    };
    const auto space = [&](std::size_t index) { return settings.IsInteriorWhiteSpace(static_cast<ON__UINT32>(input[index])); };
    ON_wString normalized = expression;
    std::ranges::for_each(std::views::indices(input.size()) | std::views::filter(space) | std::views::filter(mixed), [&](std::size_t index) { normalized[static_cast<int>(index)] = L'-'; });
    return normalized;
}

auto parse_with(const ON_wString& text, std::invocable<const wchar_t*, int, ON_ParseSettings*, double*> auto parser) -> std::expected<double, Parse_error> {
    ON_ParseSettings results = ON_ParseSettings::FalseSettings;
    double value = ON_UNSET_VALUE;
    const int parsed = std::invoke(parser, static_cast<const wchar_t*>(text), text.Length(), &results, &value);
    const auto error = results.ParseDivideByZeroError() ? Parse_error::divide_by_zero : results.ParseOverflowError() ? Parse_error::overflow : Parse_error::invalid;
    return parsed > 0 && parsed == text.Length() && !results.ParseError() && ON_IsValid(value) ? std::expected<double, Parse_error>{value} : std::unexpected{error};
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
    const bool negative = !written.empty() && settings.IsUnaryMinus(static_cast<ON__UINT32>(written.front()));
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
    const ON_UnitSystem& units = unit_system_of(stated.units);
    const int dimension = stated.format.get().dimension;
    const ON_wString tail = dimension > 1 || units.IsCustomUnitSystem() ? power_of(dimension, units) : ON_wString{};
    const ON_wString stripped = tail.IsNotEmpty() ? without(text, tail) : text;
    const bool named = stripped.Length() < text.Length();
    return dimension > 1 || !units.IsSet() || named ? number_value(stripped, settings) : parse_with(text, [&](const wchar_t* characters, int, ON_ParseSettings* results, double* value) {
        return ON_ParseLengthExpression(characters, -1, settings, units, value, results, nullptr);
    });
}

auto angle_value(const Stated&, const ON_wString& text, const ON_ParseSettings& settings) -> std::expected<double, Parse_error> {
    return parse_with(text, [&settings](const wchar_t* characters, int, ON_ParseSettings* results, double* value) {
        return ON_ParseAngleExpression(characters, -1, settings, ON::AngleUnitSystem::Radians, value, results, nullptr);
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

// --- [FORMATS]

struct Kind {
    rhino_format_kind kind{};
    decltype(&length_writer) writer{};
    decltype(&length_value) read{};
    auto (*scale)(const rhino_format& format) -> double = [](const rhino_format&) static { return 1.0; };
};

constexpr std::array kinds{
    Kind{.kind = rhino_format_kind_length, .writer = length_writer, .read = length_value},
    Kind{
        .kind = rhino_format_kind_angle,
        .writer = angle_writer,
        .read = angle_value,
        .scale = [](const rhino_format& format) static { return ON::AngleUnitScale(ON::AngleUnitSystem::Radians, angle_unit_of(format)); }
    },
    Kind{.kind = rhino_format_kind_number, .writer = number_writer, .read = factored_value, .scale = [](const rhino_format& format) static { return format.factor; }},
    Kind{.kind = rhino_format_kind_split, .writer = split_writer, .read = split_value},
    Kind{.kind = rhino_format_kind_item, .writer = item_writer, .read = item_value}
};

static_assert(indexed(kinds, &Kind::kind));

auto writer_of(const Stated& stated) {
    return [write = kinds[stated.format.get().kind].writer(stated), &unset = text_of(stated.rows, stated.format.get().unset), &suffix = text_of(stated.rows, stated.format.get().suffix)](
               double value) { return (ON_IsValid(value) ? write(value) : std::nullopt).transform([&suffix](const ON_wString& written) { return written + suffix; }).value_or(unset); };
}

}

auto format_space(unsigned int viewport_serial) -> ON::active_space {
    const auto* const viewport = CRhinoViewport::FromRuntimeSerialNumber(viewport_serial);
    return viewport != nullptr && (viewport->IsPageViewMainViewport() || CRhinoViewport::ActiveSpaceFromViewType(viewport->View().m_view_type) == ON::page_space) ? ON::page_space : ON::model_space;
}

auto formatting_of(std::optional<const CRhinoDoc&> document, ON::active_space space) -> Formatting {
    const auto units = units_of(document, space);
    return {
        .units = unit_system_of(units),
        .mode = units.transform(&ON_3dmUnitsAndTolerances::DistanceDisplayMode).value_or(ON_3dmUnitsAndTolerances::Millimeters.DistanceDisplayMode()),
        .precision = units.transform(&ON_3dmUnitsAndTolerances::DistanceDisplayPrecision).value_or(ON_3dmUnitsAndTolerances::Millimeters.DistanceDisplayPrecision()),
        .dimstyle = dimstyle_of(document).ContentHash()
    };
}

auto digit_of(wchar_t character) -> std::optional<int> {
    constexpr auto set_size = 10;
    NSCharacterSet* const digits = NSCharacterSet.decimalDigitCharacterSet;
    const auto run = std::views::iota(0) | std::views::take_while([&](int back) -> bool { return [digits longCharacterIsMember:static_cast<UTF32Char>(character - back)]; });
    const auto before = static_cast<int>(std::ranges::distance(run)) - 1;
    return before >= 0 ? std::optional{before % set_size} : std::nullopt;
}

auto scale_of(const rhino_format& format) -> double { return kinds[format.kind].scale(format); }

auto format(const Rows& rows, const rhino_format& format, double value, std::optional<const CRhinoDoc&> document, ON::active_space space) -> ON_wString {
    return writer_of(stated_of(rows, format, document, space))(value);
}

auto parse(const Rows& rows, const rhino_format& format, const ON_wString& text, std::optional<const CRhinoDoc&> document, ON::active_space space) -> std::expected<double, Parse_error> {
    const Stated stated = stated_of(rows, format, document, space);
    ON_ParseSettings settings{unit_system_of(stated.units), angle_unit_of(format), RhinoApp().AppSettings().AppearanceSettings().m_language_identifier};
    const bool comma = settings.ParseCommaAsDecimalPoint() || stated.dimensions.get().DecimalSeparator() == L',';
    settings.SetParseCommaAsDecimalPoint(comma);
    settings.SetParseCommaAsDigitSeparator(!comma && settings.ParseCommaAsDigitSeparator());
    const auto plain = [&format](const ON_wString& written) { return format.kind == rhino_format_kind_item ? written : in_ascii(written, format.zero); };
    const ON_wString expression = without(plain(text), plain(text_of(rows, format.suffix)));
    const ON_wString normalized = format.kind == rhino_format_kind_length || format.kind == rhino_format_kind_number ? normalize_fractions(expression, settings) : expression;
    return kinds[format.kind].read(stated, normalized, settings).and_then([](double value) {
        return ON_IsValid(value) ? std::expected<double, Parse_error>{value} : std::unexpected{Parse_error::invalid};
    });
}

auto tick_writer_of(const Rows& rows, const rhino_graduation& graduation, std::optional<const CRhinoDoc&> document, ON::active_space space) -> std::function<ON_wString(const Major&)> {
    const rhino_format& stated = rows.formats[graduation.format];
    Stated settings = stated_of(rows, stated, document, space);
    const bool angular = stated.kind == rhino_format_kind_angle;
    const bool itemized = stated.kind == rhino_format_kind_item;
    const auto length = settings.units ? length_display_of(*settings.units, stated.dimension) : ON_DimStyle::LengthDisplay::ModelUnits;
    const bool fractional = stated.kind == rhino_format_kind_length && length != ON_DimStyle::LengthDisplay::ModelUnits;
    const double scale = fractional && length == ON_DimStyle::LengthDisplay::FeetAndInches ? ON::UnitScale(unit_system_of(settings.units), ON::LengthUnitSystem::Inches) : scale_of(stated);
    auto& place = fractional ? positional<2.0> : angular && ON_DimStyle::AngleFormatFromUnsigned(stated.angle) == ON_DimStyle::angle_format::DegMinSec ? sexagesimal : positional<10.0>;
    settings.digits = stated.digits >= 0 || graduation.marks.count != 0U || itemized ? stated.digits : digits_of(graduation.step * scale, angular ? 6 : 7, place);
    const double items = stated.items.count;
    const bool wraps = graduation.marks.count == 0U && stated.items.count > 0U;
    return [write = writer_of(settings), items, itemized, wraps](const Major& major) {
        return write(!itemized ? major.value : wraps ? major.index - (items * std::floor(major.index / items)) : major.index);
    };
}

// --- [READOUTS]

namespace {

auto dragged_motions(const Reader& reader) -> std::span<const rhino_motion> {
    const Rows& rows = reader.rows();
    const auto pressed = reader.list().interaction.held().and_then([&rows, &reader](std::uint32_t held) { return rows.parts[held].group == reader.row().group ? std::optional{held} : std::nullopt; });
    return drag_motions(rows, pressed);
}

auto displacement_of(const Reader& reader, std::optional<const CRhinoDoc&> document, ON::active_space space) -> ON_wString {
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
    const auto format_at = [&rows](std::uint32_t component) -> const rhino_format& { return rows.formats[rows.components[component].format]; };
    const auto signed_text = [](double by, std::uint16_t zero, const ON_wString& shown) { return ON_wString{by > 0.0 && has_nonzero_digit(shown, zero) ? L"+" : L""} + shown; };
    const auto slid = [&](std::uint32_t component) {
        const double by = moved(component) ? difference(component) : 0.0;
        const rhino_format& stated = format_at(component);
        return signed_text(by, stated.zero, format(rows, stated, by, document, space));
    };
    const auto turned = [&](const rhino_motion& motion) -> std::optional<ON_wString> {
        const auto plane_of = [first = motion.components.first](
                                  const Reader& source) { return plane_at([&source, first](std::size_t index) { return source.value(first + static_cast<std::uint32_t>(index)); }); };
        const ON_Plane start = plane_of(reader.at(Source::initial));
        const ON_Plane current = plane_of(reader);
        const auto from = axes_of(start);
        const auto to = axes_of(current);
        const auto axis = static_cast<std::size_t>(std::countr_zero(motion.axes));
        const std::size_t across = (axis + 1U) % from.size();
        const double angle = std::atan2(ON_CrossProduct(from[across], to[across]) * from[axis], from[across] * to[across]);
        const double by = equal(angle, 0.0) ? 0.0 : angle;
        const ON_DimStyle& style = dimstyle_of(document);
        const std::uint16_t zero = format_at(motion.components.first).zero;
        return start.IsValid() && current.IsValid() && ON_IsValid(by)
                   ? angle_text(style, style.AngleResolution(), zero, by).transform([&](const ON_wString& shown) { return signed_text(by, zero, shown); })
                   : std::nullopt;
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

auto readout_digest_of(const Reader& reader, rhino_range readout) -> std::uint64_t {
    const std::span<const rhino_readout_run> runs = slice(reader.rows().readout_runs, readout);
    const bool displaced = std::ranges::contains(runs, rhino_readout_kind_displacement, &rhino_readout_run::kind);
    const std::span<const rhino_motion> motions = displaced ? dragged_motions(reader) : std::span<const rhino_motion>{};
    return std::ranges::fold_left(motions, digest_of(reader, runs), [&reader](std::uint64_t digest, const rhino_motion& motion) {
        const std::uint64_t identified = mixed(mixed(digest, static_cast<std::uint64_t>(motion.kind)), motion.axes);
        return std::ranges::fold_left(indices_of(motion.components), identified, [&reader](std::uint64_t held, std::uint32_t component) {
            const auto [from, to] = std::array{reader.list().values[component].initial, reader.value(component)};
            return mixed(mixed(mixed(held, component), std::bit_cast<std::uint64_t>(from)), std::bit_cast<std::uint64_t>(to));
        });
    });
}

auto readout_words_of(const Reader& reader, rhino_range readout, std::uint32_t font, std::optional<const CRhinoDoc&> document, ON::active_space space) -> std::vector<Word> {
    const Rows& rows = reader.rows();
    const auto stated = [&reader](const rhino_readout_run& run) { return evaluate(reader, run.unless) <= 0.0; };
    const auto written = [&](const rhino_readout_run& run) {
        switch (run.kind) {
        case rhino_readout_kind_text:
            return text_of(rows, run.text);
        case rhino_readout_kind_value:
            return format(rows, rows.formats[run.format], evaluate(reader, run.value), document, space);
        case rhino_readout_kind_displacement:
            return displacement_of(reader, document, space);
        }
        __builtin_verbose_trap("drawing", "readout kind outside rhino_readout_kind");
    };
    return slice(rows.readout_runs, readout) | std::views::filter(stated) | std::views::transform([&](const rhino_readout_run& run) {
        return Word{
            .text = written(run),
            .font = run.font.count == 0U ? font : run.font.first,
            .attributes =
                {.component = run.field.count != 0U ? std::optional{run.field.first} : std::nullopt,
                    .format = run.format,
                    .accelerator = run.accelerator,
                    .refused = evaluate(reader, run.refused) > 0.0,
                    .accent = evaluate(reader, run.accent) > 0.0},
            .tabular = run.kind != rhino_readout_kind_text,
            .size = evaluate(reader, run.size)
        };
    }) | std::ranges::to<std::vector>();
}

}
