#include "rhino/interactive/scene/lettering.hpp"

#include <algorithm>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::scene {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto ranges_of(const Rows& rows, std::span<const rhino_font> fonts) -> std::vector<rhino_range> {
    std::vector<rhino_range> ranges{rhino_range{}, rows.singular, rows.plural};
    const auto append = [&ranges](const auto& pool, auto... fields) { (ranges.append_range(pool | std::views::transform(fields)), ...); };
    append(rows.texts, std::identity{});
    append(rows.landmarks, &rhino_landmark::name);
    append(rows.components, &rhino_component::low_refusal, &rhino_component::high_refusal);
    append(rows.pieces, &rhino_piece::separator);
    append(rows.formats, &rhino_format::suffix, &rhino_format::unset);
    append(fonts, &rhino_font::family);
    append(rows.readout_runs, &rhino_readout_run::text);
    append(rows.parts, &rhino_part::tooltip);
    ranges.append_range(rows.primitives | std::views::transform(as<rhino_geometry_primitive>) | std::views::join | std::views::transform(&rhino_geometry_primitive::texture));
    return ranges;
}

auto strings_of(std::span<const std::uint16_t> characters, std::span<const rhino_range> ranges) -> std::expected<decltype(Rows::strings), values::Rhino_error> {
    decltype(Rows::strings) strings;
    strings.reserve(ranges.size());
    const auto hold = [&](rhino_range range) {
        const std::span<const std::uint16_t> units = characters.subspan(range.first, range.count);
        return values::wide_text({.units = units.data(), .count = units.size()}).transform([&strings, range](ON_wString text) { strings.emplace(key_of(range), std::move(text)); });
    };
    return values::require(std::ranges::all_of(ranges, std::bind_front(holds, characters.size())), values::Rhino_error::out_of_range)
        .and_then([&] { return values::each(ranges, [&](rhino_range range) { return strings.contains(key_of(range)) ? std::expected<void, values::Rhino_error>{} : hold(range); }); })
        .transform([&strings] { return std::move(strings); });
}

auto tabular_advance_of(const ON_Font& font) -> std::optional<int> {
    auto advances = std::views::iota(ON__UINT32{'0'}, ON__UINT32{'9'} + 1U) | std::views::transform([&font](ON__UINT32 point) {
        return values::borrowed(font.CodePointGlyph(point)).transform([](const ON_FontGlyph& glyph) { return glyph.GlyphBox().m_advance.i; });
    }) | std::views::join;
    const auto limits = std::ranges::fold_left(advances,
        std::ranges::minmax_result<int>{.min = std::numeric_limits<int>::max(), .max = std::numeric_limits<int>::lowest()},
        [](const auto& held, int advance) static { return std::ranges::minmax_result<int>{.min = std::min(held.min, advance), .max = std::max(held.max, advance)}; });
    return limits.min < limits.max ? std::optional{limits.max} : std::nullopt;
}

auto font_of(const Rows& rows, const rhino_font& font) -> std::expected<Font, values::Rhino_error> {
    return values::build_from(
        [&rows, &font](ON_Font::Weight weight, ON_Font::Style style, ON_Font::Stretch stretch) {
            const wchar_t* name = text_of(rows, font.family).Array();
            const ON_FontList& installed = ON_Font::InstalledFontList();
            const ON_Font* const managed = values::borrowed(installed.FamilyMemberWithWeightStretchStyle(name, weight, stretch, style))
                                               .or_else([&] { return values::borrowed(installed.FromPostScriptName(name)); })
                                               .or_else([&] { return values::borrowed(ON_Font::Default.InstalledFamilyMemberWithWeightStretchStyle(weight, stretch, style)); })
                                               .value_or(ON_Font::Default)
                                               .ManagedFont();
            return values::present(managed, values::Rhino_error::invalid);
        },
        from_unsigned<&ON_Font::FontWeightFromUnsigned>(font.weight),
        from_unsigned<&ON_Font::FontStyleFromUnsigned>(font.style),
        from_unsigned<&ON_Font::FontStretchFromUnsigned>(font.stretch))
        .transform([](const ON_Font& face) { return Font{.face = face, .tabular = tabular_advance_of(face)}; });
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto text_of(const Rows& rows [[clang::lifetimebound]], rhino_range range) -> const ON_wString& { return rows.strings.find(key_of(range))->second; }

auto decode_text(Rows rows, const rhino_display_list& list) -> std::expected<Rows, Refusal> {
    return pool_of<rhino_display_pool_fonts, rhino_font>(list)
        .transform_error(refused_in(rhino_display_pool_fonts))
        .and_then([&rows, &list](std::span<const rhino_font> fonts) {
            return pool_of<rhino_display_pool_characters, std::uint16_t>(list)
                .and_then([&rows, fonts](std::span<const std::uint16_t> characters) { return strings_of(characters, ranges_of(rows, fonts)); })
                .transform_error(refused_in(rhino_display_pool_characters))
                .and_then([&rows, fonts](decltype(Rows::strings) strings) {
                    rows.strings = std::move(strings);
                    return values::traverse(indices_of(fonts), [&rows, fonts](std::uint32_t font) { return font_of(rows, fonts[font]).transform_error(refused_in(rhino_display_pool_fonts, font)); });
                });
        })
        .transform([&rows](std::vector<Font> resolved) {
            rows.fonts = std::move(resolved);
            return std::move(rows);
        });
}

}
