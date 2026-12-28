#pragma once

#include <boost/scope/scope_exit.hpp>

#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <flat_map>
#include <functional>
#include <list>
#include <memory>
#include <optional>
#include <utility>
#include <vector>

#include "evaluations.hpp"
#include "rhino/callbacks.hpp"
#include "rhino/identities.h"
#include "rhino/registrations.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/styles/transitions.hpp"
#include "rows.hpp"
#include "states.hpp"
#include "values.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Authority;
struct Scene;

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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LISTS]

auto define(List& list, Rows rows, Clock::time_point now) -> void;

auto settle(List& list, Clock::time_point now) -> void;

auto base_of(const List& list, const Evaluation& evaluation) -> Drag_base;

auto presentation(const List& list, const CRhinoViewport& view) -> rhino_display_presentation;

// --- [REDEFINITION]

auto notify_redefinition(List& list, Clock::time_point now, bool observed = false) -> void;

}
