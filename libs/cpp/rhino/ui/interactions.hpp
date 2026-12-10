#pragma once

#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <span>
#include <type_traits>
#include <variant>
#include <vector>

#include "rhino/display/lists.h"
#include "rhino/display/lists.hpp"
#include "rhino/display/state.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"
#include "rhino/ui/state.hpp"

@class NSEvent;

namespace rasm::rhino::ui {

// --- [TYPES] ---------------------------------------------------------------------------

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

struct Key_commit {
    std::uint32_t part;
    std::uint32_t component;
    double value;
    bool focuses;
};

using Key_action = std::variant<std::monostate, Key_commit, Raising>;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LISTS]

auto owns(const display::Rows& rows, const Target& target, std::uint32_t part) -> bool;

auto selection_of(const Target& target, std::optional<ON_4iRect> port) -> display::Selection;

auto stops_of(const Overlay& overlay, std::span<const Target> targets) -> std::vector<Part>;

template <typename Stop>
auto next_of(const std::vector<Stop>& stops, std::type_identity_t<std::optional<Stop>> current, bool forward) -> std::optional<Stop> {
    const auto at = std::ranges::find(stops, current);
    const std::ptrdiff_t next = at == stops.end() ? (forward ? 0 : std::ssize(stops) - 1) : std::distance(stops.begin(), at) + (forward ? 1 : -1);
    return next >= 0 && next < std::ssize(stops) ? std::optional{stops[static_cast<std::size_t>(next)]} : std::nullopt;
}

auto update_interaction(display::List& list, display::Clock::time_point now, const std::function<void(display::Interaction&)>& change) -> void;

// --- [KEYS]

auto center_of(const CRhinoViewport& viewport) -> std::optional<ON_2iPoint>;

auto key_of(NSEvent* _Nonnull event) -> std::expected<Key, Refusal>;

auto scroll_phase_of(NSEvent* _Nullable event) -> Scroll_phase;

auto key_action_of(const display::List& list, std::uint32_t part, Key keyed, std::uint32_t modifiers) -> std::optional<Key_action>;

auto announce(const ON_wString& text) -> void;

// --- [GESTURES]

auto stage_of(const Gesture& gesture) noexcept -> Stage;

auto revert(const Overlay& overlay, Gesture gesture, display::Clock::time_point now) -> void;

auto vacate(Overlay& overlay, display::Clock::time_point now) -> bool;

auto enter_value(const std::shared_ptr<Overlay>& overlay, CRhinoDoc& document, Part part, display::Clock::time_point now) -> void;

auto locate_in(const Overlay& overlay, const CRhinoMouseEventArgs& mouse, std::span<const Target> targets, std::optional<ON_4iRect> port) -> std::optional<Part>;

auto hover_in(const Overlay& overlay, CRhinoUserInterfaceObject& self, std::optional<Part>& hovered, std::span<const Target> targets, std::optional<Part> hit, display::Clock::time_point now) -> void;

auto take_focus(
    Overlay& overlay, const CRhinoUserInterfaceObject& self, Focusable& focusable, CRhinoDoc& document, Part part, CRhinoUserInterfaceObject::FocusReason reason, display::Clock::time_point now)
    -> void;

auto handle_mouse_down(Overlay& overlay,
                       CRhinoUserInterfaceObject& self,
                       Focusable& focusable,
                       CRhinoDoc& document,
                       const CRhinoViewport& viewport,
                       const CRhinoMouseEventArgs& mouse,
                       std::optional<Part> hit,
                       display::Clock::time_point now) -> void;

auto handle_mouse_move(Overlay& overlay,
                       CRhinoUserInterfaceObject& self,
                       std::optional<Part>& hovered,
                       std::span<const Target> targets,
                       const CRhinoViewport& viewport,
                       const CRhinoMouseEventArgs& mouse,
                       std::optional<ON_4iRect> port,
                       display::Clock::time_point now) -> bool;

auto handle_mouse_up(Overlay& overlay, const CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, std::span<const Target> targets, std::optional<ON_4iRect> port, display::Clock::time_point now)
    -> void;

auto handle_double_click(const std::shared_ptr<Overlay>& overlay, CRhinoDoc& document, Part hit, display::Clock::time_point now) -> void;

auto step_scroll(Overlay& overlay, const CRhinoMouseEventArgs& mouse, std::optional<ON_4iRect> port, double delta, bool precise, Scroll_phase phase, display::Clock::time_point now) -> void;

auto handle_run_command(Overlay& overlay, display::State& state, CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, display::Clock::time_point now) -> std::optional<CRhinoCommand::result>;

auto handle_key_down(Overlay& overlay,
                     CRhinoUserInterfaceObject& self,
                     Focusable& focusable,
                     CRhinoDoc& document,
                     std::span<const Target> targets,
                     const CRhinoMouseEventArgs& mouse,
                     unsigned int key,
                     std::uint32_t held,
                     std::expected<Key, Refusal> keyed,
                     display::Clock::time_point now) -> bool;

}
