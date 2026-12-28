#pragma once

#include <algorithm>
#include <array>
#include <cstdint>
#include <memory>
#include <optional>
#include <ranges>
#include <tuple>

#include "candidates.hpp"
#include "lettering.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/rows.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Scene;

struct Caption_key {
    ON_wString text;
    std::shared_ptr<const Rows> rows;
    const rhino_style* _Nonnull style;
    std::array<double, 2> measures;

    auto operator==(const Caption_key&) const -> bool = default;
};

struct Caption {
    Caption_key key;
    Run run;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto measured(std::optional<Caption>& held [[clang::lifetimebound]], const Caption_key& caption) -> const Run&;

// --- [PLACEMENT]

inline auto accepted(const Reader& reader [[clang::lifetimebound]], std::uint32_t primitive, Claim claim) {
    const Evaluation& evaluation = reader.evaluation();
    const bool drawn = reader.source() == Source::current && evaluation.labeled && evaluation.labeled->refreshes == evaluation.refreshes;
    return std::ranges::equal_range(evaluation.candidates, std::tuple{claim, reader.part(), primitive}, {}, claim_of)
           | std::views::filter([drawn](const Candidate& held) { return drawn && held.verdict == Verdict::accepted; });
}

// --- [DRAWING]

auto screen_box_of(const Reader& reader, const ON_Xform& device) -> ON_BoundingBox;

auto declutter(const Scene& state, List& drawing, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline) -> void;

auto draw_labels(const List_snapshot& list, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> void;

auto label(CRhinoDisplayPipeline& pipeline, const Run& run, const Anchor& anchor, const Resolved_style& style, bool focused, std::optional<const Rows&> rows) -> void;

}
