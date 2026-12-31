#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <flat_set>
#include <functional>
#include <list>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include "data/outcomes/borrowed.hxx"
#include "rhino/enumerations.hxx"
#include "rhino/errors.hxx"
#include "rhino/identities.h"
#include "rhino/registrations.hxx"
#include "rhino/threads.hxx"
#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/text/labels.hxx"
#include "rhino/widgets/text/lettering.hxx"

#include "display_lists.h"
#include "evaluations.hxx"
#include "rows.hxx"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct List;
struct List_snapshot;

struct Press {
    std::uint32_t part;
    bool faulted;
    std::uint64_t hold{};

    auto operator==(const Press&) const -> bool = default;
};

struct Interaction {
    struct Pointer {
        unsigned int viewport;
        ON_2dPoint at;

        auto operator==(const Pointer&) const -> bool = default;
    };

    struct Target {
        std::optional<std::uint32_t> part{};
        unsigned int viewport{};

        static auto at(std::optional<std::uint32_t> index, unsigned int serial) noexcept -> Target { return {.part = index, .viewport = index ? serial : 0U}; }

        auto visible_in(unsigned int serial) const noexcept [[clang::nonallocating]] -> bool { return viewport == 0U || viewport == serial; }

        auto leaving(std::optional<unsigned int> serial) const noexcept -> Target { return serial == viewport ? Target{} : *this; }

        auto operator==(const Target&) const -> bool = default;
    };

    std::optional<Pointer> pointer{};
    std::optional<ON_3dPoint> station{};
    std::uint32_t modifiers{};
    Target hovered{};
    Target focused{};
    std::optional<Press> pressed{};

    auto held(std::uint64_t hold = 0U) const noexcept -> std::optional<std::uint32_t> {
        return pressed && (hold == 0U || pressed->hold == 0U || pressed->hold == hold) ? std::optional{pressed->part} : std::nullopt;
    }

    auto operator==(const Interaction&) const -> bool = default;
};

struct Mark_state {
    bool selected{};
    bool locked{};
    bool hidden{};
    std::optional<ON_Color> tint{};

    auto operator==(const Mark_state&) const -> bool = default;
};

struct Change {
    Clock::time_point at{};
    rhino_style_state from{};
    rhino_style_state to{};
    unsigned int hover_viewport{};
};

struct Scene;

struct Value {
    double current{};
    double initial{};
    double requested{};
    double from{};
    Clock::time_point changed{};
    rhino_transition transition{};
    double duration{};
    bool external{};

    auto rested(double at) const -> Value { return {.current = at, .initial = at, .requested = at, .from = at, .changed = changed}; }

    auto accepted(double at) const -> Value { return {.current = at, .initial = initial, .requested = requested, .from = at, .changed = changed, .external = external}; }

    auto at(std::optional<double> share) const noexcept -> double {
        return duration > 0.0 ? share.transform([this](double time) { return std::lerp(from, requested, time); }).value_or(requested) : current;
    }

    auto at(Clock::time_point now) const -> double { return at(progress(transition, duration, changed, now)); }
};

struct Active_edit {
    std::flat_multiset<std::uint64_t> parts;
    std::flat_multiset<std::uint32_t> components;
};

struct Authority;

struct List_snapshot {
    std::shared_ptr<const Rows> rows{};
    std::vector<Value> values{};
    std::vector<Change> changes{};
    std::vector<Mark_state> marked{};
    std::uint64_t revision{};
    std::uint64_t defined{};
    Clock::time_point settled{};
    std::flat_map<std::array<std::uint32_t, 2>, Clock::time_point> bursts{};
    std::optional<Clock::time_point> left{};
    Interaction interaction{};
};

struct Departure {
    std::list<Evaluation> evaluations;
    std::vector<std::uint32_t> parts;
    Clock::time_point until;

    auto shown_in(const View& view) [[clang::lifetimebound]] -> std::optional<Evaluation&>;
};

struct Drag_base {
    List_snapshot snapshot{};
    Evaluation evaluation{};
};

class List_readers {
    friend struct List;

    std::vector<unsigned int> retired_pipelines_{};
    std::size_t depth_{};
    bool adoption_queued_{};
};

struct List : values::Protected_region::Retire_node, List_snapshot {
    List(values::Registration<rhino_display_callbacks> callbacks, std::weak_ptr<Scene> owner, rhino_handle id, std::shared_ptr<const Rows> initial_rows) noexcept
        : List_snapshot{.rows = std::move(initial_rows)}, registration{std::move(callbacks)}, state{std::move(owner)}, handle{id} {}

    values::Registration<rhino_display_callbacks> registration;
    std::weak_ptr<Scene> state{};
    std::list<Evaluation> evaluations{};
    std::list<Evaluation> measurements{};
    std::list<Evaluation> nested_evaluations{};
    std::vector<Departure> departures{};
    std::shared_ptr<const Rows> pending{};
    std::weak_ptr<Active_edit> editing{};
    std::flat_map<std::uint64_t, std::weak_ptr<Authority>> captures{};
    std::uint64_t next_hold{};
    rhino_handle handle{};
    Clock::time_point sampled_at{};
    List_readers readers{};

    auto current(std::uint64_t definition) const noexcept -> bool { return defined == definition; }

    auto part_from(const Rows& captured, std::uint32_t part) const noexcept -> std::optional<std::uint32_t> {
        return captured.part_at(part).and_then([&](const rhino_part& row) { return rows.get() == &captured ? std::optional{part} : rows->part_index(row.id); });
    }

    auto snapshot() const& noexcept [[clang::lifetimebound]] -> const List_snapshot& { return *this; }

    auto shown(const Evaluation& evaluation) const& [[clang::lifetimebound]] -> std::shared_ptr<const List_snapshot> {
        return evaluation.published ? evaluation.published : std::shared_ptr<const List_snapshot>{std::shared_ptr<const void>{}, this};
    }

    auto read_depth() const noexcept -> std::size_t { return readers.depth_; }

    auto reading(Clock::time_point now) & [[clang::lifetimebound]] {
        ++readers.depth_;
        return boost::scope::make_scope_exit([this, now] noexcept { finish_read(now); });
    }

    auto read(Clock::time_point now, std::invocable auto operation) & {
        const values::Protected_region region;
        const auto held = reading(now);
        return std::invoke(std::move(operation));
    }

    auto evaluation(unsigned int serial, bool full = false) & [[clang::lifetimebound]] -> std::optional<Evaluation&>;

    auto discard_pipeline_evaluations(unsigned int serial) -> void;

private:
    auto finish_read(Clock::time_point now) noexcept -> void;
};

class Reader {
public:
    Reader(const List_snapshot& list [[clang::lifetimebound]], Evaluation& evaluation [[clang::lifetimebound]], std::uint32_t part, Source source = Source::current, bool in_world = false) noexcept;

    auto at(Source source) const noexcept -> Reader { return {list_, evaluation_, part_, source, in_world_}; }

    auto at(std::uint32_t part) const noexcept -> Reader { return {list_, evaluation_, part, source_, in_world_}; }

    auto in_world() const noexcept -> Reader { return {list_, evaluation_, part_, source_, true}; }

    auto list() const noexcept -> const List_snapshot& { return list_; }

    auto rows() const noexcept -> const Rows&;

    auto row() const noexcept -> const rhino_part&;

    auto pointer() const noexcept [[clang::nonallocating]] -> std::optional<ON_2dPoint>;

    auto evaluation() const noexcept -> Evaluation& { return evaluation_; }

    auto placement() const noexcept -> const Placement& { return evaluation().placements[part_]; }

    auto inverse() const noexcept -> const ON_Xform& { return in_world_ ? ON_Xform::IdentityTransformation : placement().frame.inverse; }

    auto cache(std::uint32_t primitive) const noexcept -> Primitive_cache&;

    auto part() const noexcept -> std::uint32_t { return part_; }

    auto source() const noexcept -> Source { return source_; }

    auto value(std::uint32_t component) const noexcept [[clang::nonallocating]] -> double;

    auto accepted(std::uint32_t primitive, Claim claim, std::uint32_t run) const -> std::optional<const Candidate&> {
        const std::span<const Candidate> candidates = evaluation().candidates;
        const Candidate_key key{.claim = claim, .part = part_, .primitive = primitive, .run = run};
        const auto found = std::ranges::lower_bound(candidates, key, {}, candidate_key_of);
        const bool drawn = source_ == Source::current && evaluation().labels_placed() && found != candidates.end();
        return data::outcomes::borrowed(drawn && candidate_key_of(*found) == key && found->verdict == Verdict::accepted ? &*found : nullptr);
    }

private:
    std::reference_wrapper<const List_snapshot> list_;
    std::reference_wrapper<Evaluation> evaluation_;
    std::uint32_t part_;
    Source source_;
    bool in_world_;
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

// --- [STATES]

auto is_disabled(const List_snapshot& list, std::uint32_t part) -> bool;

auto state_of(const List_snapshot& list, std::uint32_t part, const Interaction& interaction, std::span<const double> values = {}) -> rhino_style_state;

auto change_state(List& list, std::uint32_t part, rhino_style_state from, rhino_style_state to, Clock::time_point now) -> void;

auto parts_of(const List_snapshot& list, const Selection& selection) noexcept -> rhino_range;

auto is_selected(const Reader& reader, const Selection& selection) -> bool;

// --- [LISTS]

auto enter(List& list, const Interaction& next, Clock::time_point now) -> void;

auto mark(List& list, std::uint32_t part, Mark_state marked) noexcept -> void;

auto set_samples(List& list, const rhino_value_samples& samples, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto ease(List& list, std::uint32_t first, std::span<const double> values, const rhino_transition& transition, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto track(List& list, std::uint32_t component, double current, double requested) noexcept -> void;

auto freeze(List& list) noexcept -> void;

auto freeze(List& list, std::span<const std::uint32_t> components) noexcept -> void;

auto restore(List& list) noexcept -> void;

auto restore(List& list, std::span<const std::uint32_t> components) noexcept -> void;

auto define(List& list, Rows rows, Clock::time_point now) -> void;

auto settle(List& list, Clock::time_point now) -> void;

auto base_of(const List& list, const Evaluation& evaluation) -> Drag_base;

auto presentation(const List& list, const CRhinoViewport& view) -> rhino_display_presentation;

inline auto selected(const List_snapshot& list [[clang::lifetimebound]], Evaluation& evaluation [[clang::lifetimebound]], const Selection& selection) {
    return indices_of(parts_of(list, selection))
           | std::views::transform([&list, &evaluation](std::uint32_t part) { return Reader{list, evaluation, part}; })
           | std::views::filter([selection](const Reader& reader) { return is_selected(reader, selection) && !is_disabled(reader.list(), reader.part()); });
}

// --- [REDEFINITION]

auto notify_redefinition(List& list, Clock::time_point now) -> void;

// --- [READERS]

inline Reader::Reader(const List_snapshot& list, Evaluation& evaluation, std::uint32_t part, Source source, bool in_world) noexcept
    : list_{evaluation.prepared && !list.left && evaluation.prepared->rows == list.rows ? *evaluation.prepared : list}, evaluation_{evaluation}, part_{part}, source_{source}, in_world_{in_world} {}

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

}
