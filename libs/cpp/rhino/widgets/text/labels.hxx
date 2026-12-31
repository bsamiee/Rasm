#pragma once

#include <array>
#include <cstdint>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <span>
#include <vector>

#include "rhino/identities.h"
#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/rows.hxx"

#include "lettering.hxx"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Evaluation;
struct List;
struct List_snapshot;
class Reader;
struct Rows;
struct Scene;
struct Selection;
struct View;

// --- [PLACEMENT]

enum class Verdict : std::uint8_t { pending, accepted, refused };

struct Option {
    Anchor anchor;
    double cost{};
};

struct Cover {
    ON_Line line;
    double weight;
};

struct Candidate {
    Anchor anchor{};
    std::vector<Option> options{};
    std::optional<ON_2dPoint> origin{};
    ON_3dPoint root{ON_3dPoint::UnsetPoint};
    std::optional<std::uint32_t> chosen{};
    double most{std::numeric_limits<double>::infinity()};
    double depth{};
    double zoom{};
    std::uint32_t part{};
    std::uint32_t primitive{};
    std::uint32_t run{};
    std::int32_t priority{};
    Claim claim{};
    Verdict verdict{};
    bool stands{};
};

// --- [EVALUATIONS]

struct Label_slot {
    std::reference_wrapper<Candidate> candidate;
    rhino_handle list;
    std::optional<const Rows&> rows{};
};

struct Panel_footprint {
    ON_BoundingBox box;
    std::array<double, 4> corners;
    rhino_handle list;
    std::uint32_t part;
    std::optional<ON_Plane> plane;
    double farthest;

    auto overlaps(ON_BoundingBox other) const -> bool;

    auto hides(const ON_3dPoint& root, const View& view) const -> bool;
};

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

// --- [EVALUATIONS]

constexpr auto candidate_key_of(const Candidate& held) noexcept -> Candidate_key { return {.claim = held.claim, .part = held.part, .primitive = held.primitive, .run = held.run}; }

auto resolve_candidates(std::span<Label_slot> board, std::span<const Cover> covers, std::span<const Panel_footprint> panels, const View& view) -> void;

auto measured(std::optional<Caption>& held [[clang::lifetimebound]], const Caption_key& caption) -> Run&;

// --- [DRAWING]

auto screen_box_of(const Reader& reader) -> ON_BoundingBox;

auto declutter(const Scene& state, List& drawing, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline) -> void;

auto draw_labels(const List_snapshot& list, Evaluation& evaluation, const Draw_pass& target, const Selection& selection, Clock::time_point now) -> void;

auto label(const Draw_pass& target, Run& run, const Anchor& anchor, const Resolved_style& style, bool focused, std::optional<const Rows&> rows) -> void;

}
