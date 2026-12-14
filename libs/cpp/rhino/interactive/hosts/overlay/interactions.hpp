#pragma once

#include <algorithm>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/core/decoding.hpp"
#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"
#include "rhino/interactive/gestures/drags.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"

@class NSCursor;
@class NSEvent;

namespace rasm::rhino::ui {

// --- [TYPES] ---------------------------------------------------------------------------

class Focusable;

class Overlay;

enum class Stage : std::uint8_t {
    idle,
    commanded,
    held,
};

enum class Direction : std::uint8_t {
    backward,
    forward,
};

enum class Key_delivery : std::uint8_t {
    character,
    key_down,
};

enum class Scroll_phase : std::uint8_t {
    unphased,
    began,
    changed,
    ended,
    cancelled,
};

// --- [MODELS] --------------------------------------------------------------------------

struct Target {
    rasm_rhino_handle list;
    rasm_rhino_range parts;
    bool cell;
};

struct Part {
    rasm_rhino_handle list;
    std::uint32_t part;

    friend auto operator==(const Part&, const Part&) -> bool = default;
};

template <typename Element>
struct Held_row {
    std::shared_ptr<scene::List> list;
    std::shared_ptr<const scene::Rows> rows;
    std::reference_wrapper<const Element> row;
};

struct Focus {
    Part part;
    CRhinoUserInterfaceObject::FocusReason reason;
};

struct Hover {
    NSCursor* _Nullable cursor;
    ON_wString tooltip;
};

struct Pointer_position {
    unsigned int viewport;
    ON_2fPoint at;
    ON_2fPoint device;
};

// --- [GESTURES]

struct Dragging {
    std::uint64_t defined;
    rasm_rhino_handle list;
    std::uint32_t part;
};

struct Committing {
    rasm_rhino_handle list;
    input::Hold held;
};

struct Raised {
    std::uint64_t defined;
    rasm_rhino_handle list;
    std::uint32_t edit;
    ON_wString text{};
};

struct Raising {
    std::vector<Raised> edits;
};

struct Waiting : std::variant<Dragging, Committing, Raising> {
    using variant::variant;
};

struct Pressing {
    Part part;
    std::uint64_t defined{};
};

struct Running {};

struct Solving {
    std::unique_ptr<input::Resolver> solver;
    input::Hold held;
    rasm_rhino_handle list;
    bool moved{};
};

struct Stepping {
    rasm_rhino_handle list;
    input::Hold held;
    CRhinoMouseEventArgs mouse;
    double steps{};
};

struct Gesture : std::variant<std::monostate, Waiting, Running, Pressing, Solving, Stepping> {
    using variant::variant;
};

struct Scroll {
    double distance;
    bool precise;
    Scroll_phase phase;
};

// --- [KEYS]

struct Cancel {};

struct Traverse {
    Direction direction;
};

struct Activate {};

struct Adjust {
    double steps;
};

struct Key : std::variant<Cancel, Traverse, Activate, Adjust> {
    using variant::variant;
};

struct Key_commit {
    std::uint32_t part;
    std::uint32_t component;
    double value;
};

struct Key_raise {
    std::uint32_t edit;
};

struct Key_action : std::variant<std::monostate, Key_commit, Key_raise> {
    using variant::variant;
};

struct Key_stroke {
    NSEvent* _Nullable event;
    unsigned int key;
    std::optional<unsigned int> unmodified;
    std::uint32_t modifiers;
    std::expected<Key, Refusal> navigation;

    auto edit_in(const scene::Rows& rows) const -> std::optional<std::uint32_t>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LISTS]

template <typename Element>
auto row_of(std::shared_ptr<scene::List> list, std::vector<Element> scene::Rows::* _Nonnull pool, std::uint32_t index) -> std::optional<Held_row<Element>> {
    const std::shared_ptr<const scene::Rows> rows = list == nullptr ? nullptr : list->rows;
    return rows != nullptr && index < std::invoke(pool, *rows).size() ? std::optional{Held_row<Element>{.list = std::move(list), .rows = rows, .row = std::cref(std::invoke(pool, *rows)[index])}}
                                                                      : std::nullopt;
}

auto owns(const scene::Rows& rows, const Target& target, std::uint32_t part) -> bool;

auto selection_of(const Target& target, std::optional<ON_4iRect> port) -> scene::Selection;

auto stops_of(const Overlay& overlay, std::span<const Target> targets) -> std::vector<Part>;

inline auto eligible(const scene::List& list, const Target& target, std::uint32_t part) -> bool {
    return owns(*list.rows, target, part) && list.rows->parts[part].input.kind != rasm_rhino_input_kind_passive && scene::state_of(list, part, list.interaction) != rasm_rhino_style_state_disabled;
}

inline auto choices_of(const scene::List& list, const Target& target, std::uint32_t component) {
    return scene::indices_of(target.parts) | std::views::filter([&list, target, component](std::uint32_t part) {
        const auto choice = [&] {
            const rasm_rhino_input& input = list.rows->parts[part].input;
            return input.kind == rasm_rhino_input_kind_choose && input.component == component;
        };
        return eligible(list, target, part) && choice();
    });
}

template <std::ranges::bidirectional_range Stops, typename Stop = std::ranges::range_value_t<Stops>>
    requires std::ranges::common_range<Stops>
auto next_of(Stops stops, std::type_identity_t<std::optional<Stop>> current, Direction direction) -> std::optional<Stop> {
    const auto first = std::ranges::begin(stops);
    const auto last = std::ranges::end(stops);
    const auto at = current ? std::ranges::find(stops, *current) : last;
    const auto next = direction == Direction::forward ? (at == last ? first : std::ranges::next(at)) : (at == first ? last : std::ranges::prev(at));
    return next == last ? std::nullopt : std::optional{*next};
}

template <std::invocable<scene::Interaction&> Change>
auto update_interaction(scene::List& list, scene::Clock::time_point now, Change&& change) -> void {
    scene::Interaction next = list.interaction;
    std::invoke(std::forward<Change>(change), next);
    std::ranges::for_each(next == list.interaction ? std::nullopt : std::optional{next}, [&](const scene::Interaction& changed) {
        scene::enter(list, changed, now);
        scene::redraw(list);
    });
}

// --- [KEYS]

auto center_of(const CRhinoViewport& viewport) -> std::optional<ON_2iPoint>;

auto key_stroke_of(Key_delivery delivery, unsigned int received, unsigned int flags, NSEvent* _Nullable event) -> std::optional<Key_stroke>;

auto scroll_phase_of(NSEvent* _Nullable event) -> std::optional<Scroll_phase>;

auto key_action_of(const scene::List& list, const Target& target, std::uint32_t part, Activate keyed) -> std::optional<Key_action>;

auto key_action_of(const scene::List& list, const Target& target, std::uint32_t part, Adjust keyed) -> std::optional<Key_action>;

auto announce(const ON_wString& text) -> void;

// --- [GESTURES]

auto mouse_at(const Overlay& overlay, unsigned int document) -> std::optional<CRhinoMouseEventArgs>;

auto run(Overlay& overlay, const CRhinoMouseEventArgs& mouse, Waiting waiting, scene::Clock::time_point now) -> void;

auto commit(Overlay& overlay, const CRhinoMouseEventArgs& mouse, rasm_rhino_handle list, std::optional<std::uint32_t> part, std::uint32_t component, double value, scene::Clock::time_point now)
    -> std::expected<void, Refusal>;

auto raise(Overlay& overlay, const CRhinoMouseEventArgs& mouse, rasm_rhino_handle list, std::uint32_t edit, ON_wString text, scene::Clock::time_point now) -> void;

auto stage_of(const Gesture& gesture) noexcept -> Stage;

auto revert(const Overlay& overlay, Gesture gesture, scene::Clock::time_point now) -> void;

auto vacate(Overlay& overlay, scene::Clock::time_point now) -> bool;

auto enter_value(const std::shared_ptr<Overlay>& overlay, CRhinoDoc& document, Part part, scene::Clock::time_point now, std::optional<wchar_t> initial = std::nullopt) -> bool;

auto locate_in(const Overlay& overlay, const CRhinoMouseEventArgs& mouse, std::span<const Target> targets, std::optional<ON_4iRect> port) -> std::optional<Part>;

auto hover_in(const Overlay& overlay, Focusable& self, std::optional<Part>& hovered, std::span<const Target> targets, std::optional<Part> hit, scene::Clock::time_point now) -> std::optional<Hover>;

auto take_focus(Overlay& overlay, Focusable& self, CRhinoDoc& document, Part part, CRhinoUserInterfaceObject::FocusReason reason, scene::Clock::time_point now) -> void;

auto handle_mouse_down(Overlay& overlay, Focusable& self, CRhinoDoc& document, const CRhinoViewport& viewport, const CRhinoMouseEventArgs& mouse, std::optional<Part> hit, scene::Clock::time_point now)
    -> void;

auto handle_mouse_move(
    Overlay& overlay, Focusable& self, std::optional<Part>& hovered, std::span<const Target> targets, const CRhinoMouseEventArgs& mouse, std::optional<Part> hit, scene::Clock::time_point now)
    -> std::optional<Hover>;

auto handle_mouse_up(Overlay& overlay, const CRhinoMouseEventArgs& mouse, std::span<const Target> targets, std::optional<ON_4iRect> port, scene::Clock::time_point now) -> void;

auto handle_double_click(const std::shared_ptr<Overlay>& overlay, CRhinoDoc& document, Part hit, scene::Clock::time_point now) -> bool;

auto step_scroll(Overlay& overlay, const CRhinoMouseEventArgs& mouse, std::optional<Part> pointed, std::optional<ON_4iRect> port, const Scroll& scroll, scene::Clock::time_point now) -> void;

auto handle_run_command(Overlay& overlay, scene::State& state, CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now) -> std::optional<CRhinoCommand::result>;

auto handle_key(Overlay& overlay, Focusable& self, CRhinoDoc& document, std::span<const Target> targets, const CRhinoMouseEventArgs& mouse, const Key_stroke& stroke, scene::Clock::time_point now)
    -> bool;

}
