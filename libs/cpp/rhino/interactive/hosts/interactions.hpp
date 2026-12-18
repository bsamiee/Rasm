#pragma once

#include <algorithm>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <memory>
#include <optional>
#include <ranges>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/gestures/transforms.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"

@class NSCursor;
@class NSEvent;

namespace rhino::interactive::hosts {

// --- [TYPES] ---------------------------------------------------------------------------

class Overlay;

enum class Stage : std::uint8_t { idle, commanded, held };

enum class Direction : std::uint8_t { backward, forward };

enum class Key_delivery : std::uint8_t { character, key_down };

enum class Scroll_phase : std::uint8_t { unphased, began, changed, ended, cancelled };

// --- [MODELS] --------------------------------------------------------------------------

struct Part {
    rhino_handle list;
    std::uint32_t part;

    friend auto operator==(const Part&, const Part&) -> bool = default;
};

struct Pointer_hit {
    Part target;
    std::uint64_t defined;
    ON_3dPoint station;

    auto part() const noexcept -> Part { return target; }
};

template <typename Element>
struct Held_row {
    std::shared_ptr<scene::List> list;
    std::shared_ptr<const scene::Rows> rows;
    std::reference_wrapper<const Element> row;
};

struct Hover {
    NSCursor* _Nullable cursor;
    ON_wString tooltip;

    friend auto operator==(const Hover&, const Hover&) -> bool = default;
};

struct Hover_target {
    Part part;
    std::uint64_t defined;
    unsigned int viewport;
    bool adjustable;

    friend auto operator==(const Hover_target&, const Hover_target&) -> bool = default;
};

struct Hover_state {
    std::optional<Hover_target> target;
    std::optional<Hover> appearance;
};

struct Pointer_position {
    unsigned int viewport;
    ON_2fPoint at;
    ON_2fPoint device;

    static auto of(const CRhinoViewport& viewport, const CRhinoMouseEventArgs& mouse) -> Pointer_position {
        return {.viewport = viewport.RuntimeSerialNumber(), .at = mouse.MousePositionLP(), .device = mouse.MousePositionDP()};
    }
};

// --- [GESTURES]

struct Dragging {
    std::uint64_t defined;
    rhino_handle list;
    std::uint32_t part;
};

struct Committing {
    gestures::Hold held;
};

struct Raised {
    std::uint64_t defined;
    rhino_handle list;
    std::uint32_t edit;
    ON_3dPoint point{0.5, 0.5, 0.0};
};

struct Raising {
    std::vector<Raised> edits;
};

struct Waiting : std::variant<Dragging, Committing, Raising> {
    using variant::variant;
};

struct Pressing {
    Part part;
    std::uint64_t defined;
    unsigned int viewport;
    gestures::Pointer down;

    auto current(const scene::List& list) const noexcept -> bool {
        const auto& pressed = list.interaction.pressed;
        return list.current(defined) && pressed && pressed->part == part.part;
    }
};

struct Running {};

struct Solving {
    gestures::Hold held;
    std::unique_ptr<gestures::Resolver> solver;
    std::uint64_t defined;
    Pointer_position down;
    std::optional<ON_2dVector> axis{};
    ON_2dVector offset{ON_2dVector::ZeroVector};
    bool moved{};
};

struct Stepping {
    gestures::Hold held;
    CRhinoMouseEventArgs mouse;
    unsigned int viewport;
    double steps{};
    bool moved{};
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
    Direction direction;
};

struct Key : std::variant<Cancel, Traverse, Activate, Adjust> {
    using variant::variant;
};

struct Key_commit {
    std::uint32_t part;
    std::uint32_t component;
    double value;
};

struct Key_action : std::variant<std::monostate, Key_commit, Raised> {
    using variant::variant;
};

struct Key_stroke {
    NSEvent* _Nullable event;
    std::uint32_t modifiers;
    std::expected<Key, values::Rhino_error> navigation;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LISTS]

template <typename Element>
auto row_of(std::shared_ptr<scene::List> list, std::vector<Element> scene::Rows::* _Nonnull pool, std::uint32_t index) -> std::optional<Held_row<Element>> {
    const std::shared_ptr<const scene::Rows> rows = list == nullptr ? nullptr : list->rows;
    return rows != nullptr && index < std::invoke(pool, *rows).size() ? std::optional{Held_row<Element>{.list = std::move(list), .rows = rows, .row = std::cref(std::invoke(pool, *rows)[index])}}
                                                                      : std::nullopt;
}

auto active_viewport(const CRhinoDoc& document) -> ON_UUID;
auto stops_of(const Overlay& overlay, const ON_UUID& viewport) -> std::vector<Part>;

inline auto eligible(const scene::List& list, std::uint32_t part) -> bool {
    return part < list.rows->parts.size() && list.rows->parts[part].input.kind != rhino_input_kind_passive && !scene::is_disabled(list, part);
}

inline auto choices_of(const scene::List& list, std::uint32_t component) {
    return scene::indices_of(list.rows->parts) | std::views::filter([&list, component](std::uint32_t part) {
        const rhino_input& input = list.rows->parts[part].input;
        return input.kind == rhino_input_kind_choose && input.component == component && !scene::is_disabled(list, part);
    });
}

template <std::ranges::bidirectional_range Stops, std::indirectly_regular_unary_invocable<std::ranges::iterator_t<Stops>> Projection = std::identity, typename Stop = std::ranges::range_value_t<Stops>>
    requires std::ranges::common_range<Stops>
auto next_of(Stops stops, std::optional<std::remove_cvref_t<std::indirect_result_t<Projection&, std::ranges::iterator_t<Stops>>>> current, Direction direction, Projection projection = {})
    -> std::optional<Stop> {
    const auto first = std::ranges::begin(stops);
    const auto last = std::ranges::end(stops);
    const auto at = current ? std::ranges::find(stops, *current, projection) : last;
    const auto next = direction == Direction::forward ? (at == last ? first : std::ranges::next(at)) : (at == first ? last : std::ranges::prev(at));
    return next == last ? std::nullopt : std::optional{*next};
}

// --- [KEYS]

auto center_of(const CRhinoViewport& viewport) -> std::optional<ON_2iPoint>;

auto key_stroke_of(Key_delivery delivery, unsigned int received, unsigned int flags, NSEvent* _Nullable event) -> Key_stroke;

auto scroll_phase_of(NSEvent* _Nullable event) -> std::optional<Scroll_phase>;

auto key_action_of(const scene::List& list, std::uint32_t part, Activate keyed) -> std::optional<Key_action>;

auto key_action_of(const scene::List& list, std::uint32_t part, Adjust keyed) -> std::optional<Key_action>;

auto announce(const ON_wString& text) -> void;

// --- [GESTURES]

auto viewport_for(const Overlay& overlay, unsigned int document) -> std::optional<CRhinoViewport&>;

auto mouse_at(const Overlay& overlay, unsigned int document) -> std::optional<CRhinoMouseEventArgs>;

auto run(Overlay& overlay, const CRhinoMouseEventArgs& mouse, Waiting waiting, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto commit(Overlay& overlay, const CRhinoMouseEventArgs& mouse, rhino_handle list, std::optional<std::uint32_t> part, std::uint32_t component, double value, scene::Clock::time_point now)
    -> std::expected<void, values::Rhino_error>;

auto raise(Overlay& overlay, const CRhinoMouseEventArgs& mouse, rhino_handle list, std::uint32_t edit, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto stage_of(const Gesture& gesture) -> Stage;

auto held_of(const Gesture& gesture) -> std::optional<Part>;

auto abandon(const Overlay& overlay, Gesture& gesture, scene::Clock::time_point now) -> void;

auto vacate(Overlay& overlay, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto waits(const Overlay& overlay, const scene::List& list, const CRhinoViewport& viewport) -> bool;

auto locate_in(const Overlay& overlay, const CRhinoViewport& viewport, ON_2dPoint pixel, scene::Clock::time_point now) -> std::optional<Pointer_hit>;

auto approach(const Overlay& overlay, const Pointer_position& pointer, scene::Clock::time_point now) -> void;

auto hover_in(Overlay& overlay, Hover_state& hovered, std::optional<Pointer_hit> hit, scene::Clock::time_point now) -> std::optional<Hover>;

auto take_focus(Overlay& overlay, CRhinoDoc& document, Part part, CRhinoUserInterfaceObject::FocusReason reason, scene::Clock::time_point now) -> void;

auto handle_mouse_down(Overlay& overlay, CRhinoDoc& document, const CRhinoViewport& viewport, const CRhinoMouseEventArgs& mouse, const Pointer_position& pointer,
    std::optional<Pointer_hit> hit, scene::Clock::time_point now) -> void;

auto handle_mouse_move(Overlay& overlay, Hover_state& hovered, const CRhinoMouseEventArgs& mouse, const Pointer_position& pointer, std::optional<Pointer_hit> hit, scene::Clock::time_point now)
    -> std::optional<Hover>;

auto handle_mouse_up(Overlay& overlay, const CRhinoMouseEventArgs& mouse, const Pointer_position& pointer, std::optional<Pointer_hit> hit, scene::Clock::time_point now) -> void;

auto handle_double_click(Overlay& overlay, const CRhinoMouseEventArgs& mouse, Part hit, scene::Clock::time_point now) -> bool;

auto step_scroll(Overlay& overlay, const CRhinoMouseEventArgs& mouse, std::optional<Part> pointed, const Scroll& scroll, scene::Clock::time_point now) -> void;

auto handle_run_command(Overlay& overlay, scene::Scene& display, CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now) -> std::optional<CRhinoCommand::result>;

auto handle_key(Overlay& overlay, CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, const Key_stroke& stroke, scene::Clock::time_point now) -> bool;

}
