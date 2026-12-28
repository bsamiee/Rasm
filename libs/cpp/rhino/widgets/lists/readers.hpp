#pragma once

#include <magic_enum/magic_enum_flags.hpp>

#include <cstdint>
#include <functional>
#include <optional>
#include <ranges>
#include <span>

#include "evaluations.hpp"
#include "lists.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/identities.h"
#include "rhino/widgets/lists.h"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

class Reader {
public:
    Reader(const List_snapshot& list [[clang::lifetimebound]], Evaluation& evaluation [[clang::lifetimebound]], std::uint32_t part, Source source = Source::current) noexcept;

    auto at(Source source) const noexcept -> Reader { return {list_, evaluation_, part_, source}; }

    auto at(std::uint32_t part) const noexcept -> Reader { return {list_, evaluation_, part, source_}; }

    auto list() const noexcept -> const List_snapshot& { return list_; }

    auto rows() const noexcept -> const Rows&;

    auto row() const noexcept -> const rhino_part&;

    auto pointer() const noexcept [[clang::nonallocating]] -> std::optional<ON_2dPoint>;

    auto evaluation() const noexcept -> Evaluation& { return evaluation_; }

    auto placement() const noexcept -> const Placement& { return evaluation().placements[part_]; }

    auto cache(std::uint32_t primitive) const noexcept -> Primitive_cache&;

    auto part() const noexcept -> std::uint32_t { return part_; }

    auto source() const noexcept -> Source { return source_; }

    auto value(std::uint32_t component) const noexcept [[clang::nonallocating]] -> double;

private:
    std::reference_wrapper<const List_snapshot> list_;
    std::reference_wrapper<Evaluation> evaluation_;
    std::uint32_t part_;
    Source source_;
};

enum class Depth : std::uint8_t { every, tested, front };

struct Selection {
    std::optional<std::uint32_t> inputs{};
    std::span<const std::uint32_t> culled{};
    std::optional<rhino_range> parts{};
    Depth depth{};
    bool responsive{};
    bool preview{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READERS]

inline Reader::Reader(const List_snapshot& list, Evaluation& evaluation, std::uint32_t part, Source source) noexcept
    : list_{evaluation.prepared && !list.left && evaluation.prepared->rows == list.rows ? *evaluation.prepared : list}, evaluation_{evaluation}, part_{part}, source_{source} {}

inline auto Reader::rows() const noexcept -> const Rows& { return *list().rows; }

inline auto Reader::row() const noexcept -> const rhino_part& { return rows().parts[part_]; }

inline auto Reader::pointer() const noexcept [[clang::nonallocating]] -> std::optional<ON_2dPoint> {
    const auto& held = list().interaction.pointer;
    return held && held->viewport == evaluation().viewport ? std::optional{held->at} : std::nullopt;
}

inline auto Reader::cache(std::uint32_t primitive) const noexcept -> Primitive_cache& {
    return source_ == Source::initial ? evaluation().ghosted[primitive - row().primitives.first] : evaluation().built[primitive];
}

inline auto Reader::value(std::uint32_t component) const noexcept [[clang::nonallocating]] -> double {
    const Value& stated = list().values[component];
    const std::span<const double> sampled = evaluation().components;
    return source_ == Source::initial ? stated.initial : sampled.empty() || evaluation().sampled_revision != list().revision ? stated.current : sampled[component];
}

// --- [STYLES]

inline auto style_of(const Reader& reader [[clang::lifetimebound]], std::uint32_t style) noexcept -> const rhino_style& {
    const Rows& rows = reader.rows();
    return rows.styles[reader.evaluation().dark == magic_enum::enum_flags_test(rows.presence, rhino_presence_flags_dark) ? style : style + rows.alternate];
}

inline auto lettering_of(const Reader& reader [[clang::lifetimebound]]) -> const Lettering& { return reader.evaluation().refreshed->lettering; }

// --- [STATES]

auto parts_of(const List_snapshot& list, const Selection& selection) noexcept -> rhino_range;

auto is_selected(const Reader& reader, const Selection& selection) -> bool;

// --- [LISTS]

inline auto selected(const List_snapshot& list [[clang::lifetimebound]], Evaluation& evaluation [[clang::lifetimebound]], const Selection& selection) {
    return indices_of(parts_of(list, selection))
           | std::views::transform([&list, &evaluation](std::uint32_t part) { return Reader{list, evaluation, part}; })
           | std::views::filter([selection](const Reader& reader) { return is_selected(reader, selection) && !is_disabled(reader.list(), reader.part()); });
}

}
