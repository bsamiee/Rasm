#pragma once

#include <array>
#include <cstdint>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <span>
#include <tuple>
#include <vector>

#include "lettering.hpp"
#include "rhino/identities.h"
#include "rhino/widgets/drawing/styles.hpp"
#include "rhino/widgets/lists/lists.h"
#include "rhino/widgets/lists/rows.hpp"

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

    auto overlaps(ON_BoundingBox other) const -> bool;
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

inline constexpr auto claim_of = [](const Candidate& held) static noexcept { return std::tuple{held.claim, held.part, held.primitive}; };

constexpr auto candidate_key_of(const Candidate& held) noexcept -> Candidate_key { return {.claim = held.claim, .part = held.part, .primitive = held.primitive, .run = held.run}; }

auto resolve_candidates(std::span<Label_slot> board, std::span<const Cover> covers, std::span<const Panel_footprint> panels, const View& view) -> void;

auto measured(std::optional<Caption>& held [[clang::lifetimebound]], const Caption_key& caption) -> const Run&;

// --- [DRAWING]

auto screen_box_of(const Reader& reader) -> ON_BoundingBox;

auto declutter(const Scene& state, List& drawing, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline) -> void;

auto draw_labels(const List_snapshot& list, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> void;

auto label(CRhinoDisplayPipeline& pipeline, const Run& run, const Anchor& anchor, const Resolved_style& style, bool focused, std::optional<const Rows&> rows) -> void;

}
