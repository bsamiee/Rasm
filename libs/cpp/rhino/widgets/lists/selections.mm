#include "selections.hpp"

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <cstdint>
#include <utility>

#include "evaluations.hpp"
#include "lists.hpp"
#include "readers.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/identities.h"
#include "rhino/widgets/lists.h"
#include "rows.hpp"

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto parts_of(const List_snapshot& list, const Selection& selection) noexcept -> rhino_range {
    return selection.parts.value_or(rhino_range{.first = 0U, .count = static_cast<std::uint32_t>(list.rows->parts.size())});
}

auto is_selected(const Reader& reader, const Selection& selection) -> bool {
    const rhino_part& part = reader.row();
    const Part_facts& facts = reader.rows().facts[reader.part()];
    const Placement& placement = reader.placement();
    const bool taken = !selection.inputs || ((*selection.inputs >> std::to_underlying(part.input.kind)) & 1U) != 0U;
    const bool answered = !selection.responsive || facts.responsive;
    const bool culled = std::ranges::binary_search(selection.culled, reader.part());
    const rhino_style& row = style_of(reader, part.style);
    const bool explicit_depth = (row.flags & (rhino_style_flags_visible | rhino_style_flags_xray | rhino_style_flags_overlay)) != 0U;
    const bool foreground = !facts.field && (explicit_depth ? magic_enum::enum_flags_test(row.flags, rhino_style_flags_overlay) : row.occluded_opacity > 0.0);
    return !magic_enum::enum_flags_test(reader.rows().presence, rhino_presence_flags_hidden) && taken && answered && !culled && placement.visible && !reader.list().marked[reader.part()].hidden
           && placement.opacity > 0.0 && (selection.depth == Depth::every || (selection.depth == Depth::front) == foreground);
}

}
