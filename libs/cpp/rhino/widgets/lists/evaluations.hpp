#pragma once

#include <ankerl/unordered_dense.h>
#include <magic_enum/magic_enum.hpp>

#include <array>
#include <bit>
#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <tuple>
#include <utility>
#include <vector>

#include "rhino/widgets/drawing/passes.hpp"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/motion/motions.hpp"
#include "rhino/widgets/motion/rails.hpp"
#include "rhino/widgets/primitives/apertures.hpp"
#include "rhino/widgets/primitives/primitives.hpp"
#include "rhino/widgets/styles/transitions.hpp"
#include "rhino/widgets/text/candidates.hpp"
#include "rhino/widgets/text/lettering.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Key;
struct List;
struct List_snapshot;

enum class Source : std::uint8_t { current, initial };

struct Placement {
    double shown{};
    double opacity{};
    double entry{1.0};
    Part_frame frame;
    std::uint32_t copies{};
    rhino_style_state state{};
    rhino_style_state previous_state{};
    bool visible{};
    bool crowded{};
    bool seen{true};
    bool fits{};
};

struct Memo {
    double value;
    std::uint64_t revision;
};

struct Values_key {
    Lettering lettering;
    std::uint64_t revision{};
    Clock::rep tick{};
    std::array<double, 2> sizes{};

    auto operator==(const Values_key&) const -> bool = default;
};

struct Label_key {
    std::uint64_t refreshes;
    ON_Xform model;
    std::vector<ON_PlaneEquation> sections{};

    auto operator==(const Label_key&) const -> bool = default;
};

struct Index_hash {
    using is_avalanching = void;

    static auto operator()(const std::array<std::uint32_t, 2>& parts) noexcept -> std::uint64_t { return ankerl::unordered_dense::hash<std::uint64_t>{}(std::bit_cast<std::uint64_t>(parts)); }

    static auto operator()(const Candidate_key& key) noexcept -> std::uint64_t {
        return ankerl::unordered_dense::hash<std::tuple<std::uint64_t, std::uint64_t>>{}(
            {(std::uint64_t{std::to_underlying(key.claim)} << 32U) | key.part, (std::uint64_t{key.primitive} << 32U) | key.run});
    }
};

struct Surface_depth {
    double distance;
    std::uint32_t primitive;

    auto operator<=>(const Surface_depth&) const -> std::partial_ordering = default;
};

struct Evaluation {
    struct Standing {
        ON_2dPoint at;
        double depth;
        double radius;
        std::uint32_t part;
        std::uint32_t rank;
        bool waits;
    };

    Clock::time_point at{};
    std::uint64_t refreshes{};
    std::uint64_t revision{1U};
    std::uint64_t sampled_revision{};
    double dpi{};
    std::size_t read_level{};
    std::shared_ptr<const List_snapshot> prepared{};
    std::shared_ptr<const List_snapshot> published{};
    std::vector<Memo> memos{};
    std::vector<double> stack{};
    std::vector<Placement> placements{};
    std::vector<Standing> standings{};
    std::vector<Primitive_cache> built{};
    std::vector<Primitive_cache> ghosted{};
    std::vector<Surface_depth> surface_order{};
    std::vector<Staged> staged{};
    std::vector<std::array<std::optional<Rail_track>, magic_enum::enum_count<Source>()>> tracks{};
    std::vector<std::optional<Text>> readouts{};
    std::vector<Candidate> candidates{};
    std::vector<Cover> covers{};
    std::vector<Aperture_batch> apertures{};
    std::vector<ON_3dPoint> points{};
    std::vector<double> components{};
    std::optional<ON_BoundingBox> bounds{};
    ankerl::unordered_dense::set<std::array<std::uint32_t, 2>, Index_hash> taken{};
    ankerl::unordered_dense::map<Candidate_key, std::uint32_t, Index_hash> chosen{};
    std::optional<Values_key> refreshed{};
    ON_Xform screen{};
    ON_Xform unproject{};
    std::optional<Label_key> labeled{};
    std::optional<Frame> frame{};
    Part_frame ghost{};
    View view{};
    unsigned int viewport{};
    std::optional<unsigned int> sighted{};
    bool dark{};
    bool complete{};
    bool fading{};
    bool measuring{};

    auto accepted_choices() const -> std::optional<decltype(chosen)>;

    auto choices() const -> decltype(chosen);

    auto remember() -> void;
};

enum class View_source : std::uint8_t { sampled, published };

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Built, typename Key>
auto current(std::optional<Built>& held [[clang::lifetimebound]], const Key& key, std::invocable<const Key&> auto build) -> Built& {
    return held && held->key == key ? *held : held.emplace(key, std::invoke(std::move(build), key));
}

// --- [EVALUATIONS]

auto evaluation_for(List& list, unsigned int viewport, bool complete = false) -> Evaluation&;

auto prepare(List& list, const View& view, Clock::time_point now) -> Evaluation&;

auto prepare_frame(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> std::optional<Evaluation&>;

auto prepare_bounds(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> std::optional<Evaluation&>;

auto publish(List& list, Evaluation& evaluation) -> void;

auto take(const List_snapshot& list, Evaluation& evaluation, const View& view) -> void;

auto sight(const List& list, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline) -> void;

auto evaluation_of(List& list [[clang::lifetimebound]], const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> Evaluation&;

auto viewless(List& list [[clang::lifetimebound]], Clock::time_point now) -> Evaluation&;

auto shown_in(List& list, const CRhinoViewport& viewport, std::optional<Clock::time_point> unseen = std::nullopt) -> std::optional<Evaluation&>;

// --- [STATES]

auto is_animating(const List_snapshot& list, const Evaluation& evaluation, Clock::time_point now) -> bool;

// --- [LISTS]

auto evaluation_in(List& list, const CRhinoViewport& viewport, std::optional<Clock::time_point> unseen, View_source source) -> std::optional<Evaluation&>;

}
