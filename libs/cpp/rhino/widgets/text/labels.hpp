#pragma once

#include <algorithm>
#include <cstdint>
#include <optional>
#include <ranges>
#include <tuple>
#include <vector>

#include "candidates.hpp"
#include "rhino/widgets/lists/readers.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Scene;
struct Selection;

struct Label_key {
    std::uint64_t refreshes;
    ON_Xform model;
    std::vector<ON_PlaneEquation> sections{};

    auto operator==(const Label_key&) const -> bool = default;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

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
