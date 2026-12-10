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

#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"
#include "rhino/interactive/gestures/drags.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"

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

enum class Key : std::uint8_t {
    cancel,
    press,
    forward,
    backward,
    increase,
    decrease,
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

struct Focus {
    Part part;
    CRhinoUserInterfaceObject::FocusReason reason;
};

struct Pointer_position {
    unsigned int viewport;
    ON_2fPoint at;
};

// --- [GESTURES]

struct Dragging {
    std::uint32_t part;
};

struct Committing {
    input::Hold held;
};

struct Raising {
    ON_wString text;
    std::uint32_t edit;
};

using Action = std::variant<Dragging, Committing, Raising>;

struct Waiting {
    rasm_rhino_handle list;
    Action action;
};

struct Pressing {
    Part part;
};

struct Running {
    rasm_rhino_handle list;
};

struct Solving {
    rasm_rhino_handle list;
    input::Hold held;
    std::unique_ptr<CRhinoGripUserInterfaceObject> solver;
};

struct Stepping {
    rasm_rhino_handle list;
    input::Hold held;
    CRhinoMouseEventArgs mouse;
    double steps{};
};

using Gesture = std::variant<std::monostate, Waiting, Running, Pressing, Solving, Stepping>;

struct Key_commit {
    std::uint32_t part;
    std::uint32_t component;
    double value;
    bool focuses;
};

using Key_action = std::variant<std::monostate, Key_commit, Raising>;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LISTS]

auto owns(const scene::Rows& rows, const Target& target, std::uint32_t part) -> bool;

auto selection_of(const Target& target, std::optional<ON_4iRect> port) -> scene::Selection;

auto stops_of(const Overlay& overlay, std::span<const Target> targets) -> std::vector<Part>;

inline auto choices_of(const scene::List& list, std::uint32_t component) {
    return scene::indices_of(list.rows->parts) | std::views::filter([rows = list.rows, component](std::uint32_t part) {
               const rasm_rhino_input& input = rows->parts[part].input;
               return input.kind == rasm_rhino_input_kind_choose && input.component == component;
           });
}

template <std::ranges::bidirectional_range Stops, typename Stop = std::ranges::range_value_t<Stops>>
    requires std::ranges::common_range<Stops>
auto next_of(Stops stops, std::type_identity_t<std::optional<Stop>> current, bool forward) -> std::optional<Stop> {
    const auto first = std::ranges::begin(stops);
    const auto last = std::ranges::end(stops);
    const auto at = current ? std::ranges::find(stops, *current) : last;
    if (forward) {
        const auto next = at == last ? first : std::ranges::next(at);
        return next == last ? std::nullopt : std::optional{*next};
    }
    return at == first ? std::nullopt : std::optional{*std::ranges::prev(at)};
}

template <std::invocable<scene::Interaction&> Change>
auto update_interaction(scene::List& list, scene::Clock::time_point now, Change&& change) -> void {
    scene::Interaction next = list.interaction;
    std::invoke(std::forward<Change>(change), next);
    if (next != list.interaction) {
        scene::enter(list, next, now);
        scene::redraw(list);
    }
}

// --- [KEYS]

auto center_of(const CRhinoViewport& viewport) -> std::optional<ON_2iPoint>;

auto key_of(NSEvent* _Nonnull event) -> std::expected<Key, Refusal>;

auto scroll_phase_of(NSEvent* _Nullable event) -> Scroll_phase;

auto key_action_of(const scene::List& list, std::uint32_t part, Key keyed, std::uint32_t modifiers) -> std::optional<Key_action>;

auto announce(const ON_wString& text) -> void;

// --- [GESTURES]

auto mouse_at() -> std::optional<CRhinoMouseEventArgs>;

auto run(Overlay& overlay, const CRhinoMouseEventArgs& mouse, Waiting waiting, scene::Clock::time_point now) -> void;

auto commit(Overlay& overlay, const CRhinoMouseEventArgs& mouse, rasm_rhino_handle list, std::optional<std::uint32_t> part, std::uint32_t component, double value, scene::Clock::time_point now)
    -> void;

auto raise(Overlay& overlay, const CRhinoMouseEventArgs& mouse, rasm_rhino_handle list, std::uint32_t edit, ON_wString text, scene::Clock::time_point now) -> void;

auto stage_of(const Gesture& gesture) noexcept -> Stage;

auto revert(const Overlay& overlay, Gesture gesture, scene::Clock::time_point now) -> void;

auto vacate(Overlay& overlay, scene::Clock::time_point now) -> bool;

auto enter_value(const std::shared_ptr<Overlay>& overlay, CRhinoDoc& document, Part part, scene::Clock::time_point now) -> void;

auto locate_in(const Overlay& overlay, const CRhinoMouseEventArgs& mouse, std::span<const Target> targets, std::optional<ON_4iRect> port) -> std::optional<Part>;

auto hover_in(const Overlay& overlay, CRhinoUserInterfaceObject& self, std::optional<Part>& hovered, std::span<const Target> targets, std::optional<Part> hit, scene::Clock::time_point now) -> void;

auto take_focus(
    Overlay& overlay, const CRhinoUserInterfaceObject& self, Focusable& focusable, CRhinoDoc& document, Part part, CRhinoUserInterfaceObject::FocusReason reason, scene::Clock::time_point now) -> void;

auto handle_mouse_down(Overlay& overlay,
                       CRhinoUserInterfaceObject& self,
                       Focusable& focusable,
                       CRhinoDoc& document,
                       const CRhinoViewport& viewport,
                       const CRhinoMouseEventArgs& mouse,
                       std::optional<Part> hit,
                       scene::Clock::time_point now) -> void;

auto handle_mouse_move(Overlay& overlay,
                       CRhinoUserInterfaceObject& self,
                       std::optional<Part>& hovered,
                       std::span<const Target> targets,
                       const CRhinoViewport& viewport,
                       const CRhinoMouseEventArgs& mouse,
                       std::optional<ON_4iRect> port,
                       scene::Clock::time_point now) -> bool;

auto handle_mouse_up(Overlay& overlay, const CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, std::span<const Target> targets, std::optional<ON_4iRect> port, scene::Clock::time_point now)
    -> void;

auto handle_double_click(const std::shared_ptr<Overlay>& overlay, CRhinoDoc& document, Part hit, scene::Clock::time_point now) -> void;

auto step_scroll(Overlay& overlay, const CRhinoMouseEventArgs& mouse, std::optional<ON_4iRect> port, double delta, bool precise, Scroll_phase phase, scene::Clock::time_point now) -> void;

auto handle_run_command(Overlay& overlay, scene::State& state, CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now) -> std::optional<CRhinoCommand::result>;

auto handle_key_down(Overlay& overlay,
                     CRhinoUserInterfaceObject& self,
                     Focusable& focusable,
                     CRhinoDoc& document,
                     std::span<const Target> targets,
                     const CRhinoMouseEventArgs& mouse,
                     unsigned int key,
                     std::uint32_t held,
                     std::expected<Key, Refusal> keyed,
                     scene::Clock::time_point now) -> bool;

}
