#pragma once

#include <algorithm>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/values/arguments.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"
#include "rhino/widgets/drawing/evaluations.hpp"
#include "rhino/widgets/drawing/model.hpp"
#include "rhino/widgets/interaction/solvers.hpp"
#include "rhino/widgets/interaction/transforms.hpp"
#include "rhino/widgets/lists.h"

@class NSCursor;
@class NSEvent;

namespace rhino::widgets::hosts {

// --- [TYPES] ---------------------------------------------------------------------------

class Overlay;
struct Overlays;

// --- [PARTS]

struct Part {
    rhino_handle list;
    std::uint32_t part;

    friend auto operator==(const Part&, const Part&) -> bool = default;
};

struct Part_reference {
    Part at;
    std::uint64_t defined;
    std::uint64_t id;

    friend auto operator==(const Part_reference&, const Part_reference&) -> bool = default;

    auto index_in(const drawing::List& list) const noexcept -> std::optional<std::uint32_t> {
        const auto& rows = list.rows;
        return at.list != list.handle || !rows                                                          ? std::nullopt
               : defined < list.defined                                                                 ? rows->part_index(id)
               : list.current(defined) && at.part < rows->parts.size() && rows->parts[at.part].id == id ? std::optional{at.part}
                                                                                                        : std::nullopt;
    }
};

struct Held_part {
    std::shared_ptr<drawing::List> list;
    std::shared_ptr<const drawing::Rows> rows;
    std::uint32_t index;
    std::uint64_t defined;

    auto row() const [[clang::lifetimebound]] -> const rhino_part& { return rows->parts[index]; }

    auto part() const noexcept -> Part { return {.list = list->handle, .part = index}; }

    auto reference() const noexcept -> Part_reference { return {.at = part(), .defined = defined, .id = row().id}; }

    static auto at(const std::shared_ptr<drawing::List>& list, std::uint32_t index) noexcept -> std::optional<Held_part> {
        return list && list->rows && index < list->rows->parts.size() ? std::optional<Held_part>{std::in_place, list, list->rows, index, list->defined} : std::nullopt;
    }
};

// --- [INPUT]

enum class Direction : std::uint8_t { backward, forward };

enum class Key_delivery : std::uint8_t { character, key_down, editing };

struct Cancel {};

enum class Activation : std::uint8_t { invoke, edit };

struct Adjust {
    double steps;
    Direction direction;
};

struct Key : std::variant<Cancel, Direction, Activation, Adjust> {
    using variant::variant;
};

struct Key_stroke {
    NSEvent* _Nullable event;
    std::optional<wchar_t> typed;
    std::optional<Key> navigation;
};

enum class Scroll_phase : std::uint8_t { unphased, began, changed, ended, cancelled };

struct Scroll {
    double distance;
    bool precise;
    Scroll_phase phase;
};

// --- [POINTERS]

struct Pointer_hit {
    Part_reference target;
    ON_3dPoint station;
    std::optional<ON_2dPoint> surface{};
    std::optional<ON_2dPoint> source{};
    std::optional<ON_3dPoint> world{};
    std::optional<drawing::Aperture_map> aperture{};

    auto part() const noexcept -> Part { return target.at; }

    auto point() const -> ON_3dPoint { return source ? ON_3dPoint{*source} : surface ? ON_3dPoint{*surface} : station; }
};

struct Pointer_position {
    unsigned int viewport;
    ON_2fPoint at;
    ON_2fPoint device;

    auto operator==(const Pointer_position&) const -> bool = default;

    static auto of(const CRhinoViewport& viewport, const CRhinoMouseEventArgs& mouse) -> Pointer_position {
        return {.viewport = viewport.RuntimeSerialNumber(), .at = mouse.MousePositionLP(), .device = mouse.MousePositionDP()};
    }
};

struct Hover {
    NSCursor* _Nullable cursor;
    ON_wString tooltip;

    friend auto operator==(const Hover&, const Hover&) -> bool = default;
};

struct Hover_target {
    Part_reference target;
    unsigned int viewport;
    bool adjustable;

    friend auto operator==(const Hover_target&, const Hover_target&) -> bool = default;
};

struct Hover_state {
    std::optional<Hover_target> target;
    std::optional<Hover> appearance;
};

// --- [GESTURES]

enum class Stage : std::uint8_t { idle, commanded, held };

struct Waiting {
    Held_part target;
    unsigned int viewport;
    std::shared_ptr<interaction::Authority> authority{};
};

struct Pressing {
    std::shared_ptr<drawing::List> list;
    std::shared_ptr<interaction::Authority> authority{};
    Part_reference target;
    interaction::Pointer down;
    unsigned int viewport;
    Pointer_position position{};

    auto current() const noexcept -> std::optional<std::uint32_t> {
        const auto owner = authority && !authority->finished && !authority->superseded_press ? authority->list.lock() : nullptr;
        const auto pressed = owner && owner == list ? owner->interaction.held(authority->contact.hold) : std::nullopt;
        return pressed && target.index_in(*owner) == pressed ? pressed : std::nullopt;
    }
};

struct Running {
    std::shared_ptr<interaction::Authority> authority{};
};

struct Accepted_pointer {
    interaction::Pointer pointer;
    ON_Xform transform;
    unsigned int viewport;
};

struct Pointer_drag {
    interaction::Hold held;
    std::unique_ptr<interaction::Resolver> solver;
    ON_2dVector offset{ON_2dVector::ZeroVector};
    std::optional<ON_3dPoint> grabbed{};
    std::optional<drawing::Aperture_map> aperture{};
    std::optional<Accepted_pointer> accepted{};
    Pointer_position down;
    bool moved{};
    bool sampling{};

    auto moving(const Pointer_position& pointer) const -> bool;
};

struct Solving {
    std::shared_ptr<Pointer_drag> state;
};

struct Step_edit {
    interaction::Hold held;
    double steps{};
    unsigned int viewport;
    bool moved{};
    bool sampling{};
};

struct Stepping {
    std::shared_ptr<Step_edit> state;
};

struct Gesture : std::variant<std::monostate, Waiting, Running, Pressing, Solving, Stepping> {
    using variant::variant;

    template <typename Case>
    auto held() & [[clang::lifetimebound]] -> std::optional<Case&> {
        return visit<std::optional<Case&>>(values::Overloaded{[](Case& active [[clang::lifetimebound]]) static -> Case& { return active; }, [](auto&) static { return std::nullopt; }});
    }

    template <typename Case>
    auto take(Gesture next = {}) -> std::optional<Case> {
        return held<Case>().and_then([&](Case& active) -> std::optional<Case> {
            auto taken = std::move(active);
            *this = std::move(next);
            return taken;
        });
    }

    auto authority() const -> std::shared_ptr<interaction::Authority>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PARTS]

auto stops_of(const Overlay& overlay, const CRhinoViewport& viewport) -> std::vector<Part>;

auto stops_of(const Overlay& overlay, const ON_UUID& id) -> std::vector<Part>;

template <std::ranges::bidirectional_range Stops, typename Projection = std::identity>
    requires std::ranges::common_range<Stops>
auto next_of(Stops stops, std::optional<std::iter_value_t<std::projected<std::ranges::iterator_t<Stops>, Projection>>> current, Direction direction, Projection projection = {}, bool wrap = false) {
    const auto first = std::ranges::begin(stops);
    const auto last = std::ranges::end(stops);
    const auto step = [&](const auto& at) { return direction == Direction::forward ? (at == last ? first : std::ranges::next(at)) : (at == first ? last : std::ranges::prev(at)); };
    const auto reached = step(current ? std::ranges::find(stops, *current, std::move(projection)) : last);
    const auto selected = wrap && reached == last ? step(last) : reached;
    return selected == last ? std::nullopt : std::optional<std::ranges::range_value_t<Stops>>{*selected};
}

// --- [INPUT]

auto key_stroke_of(Key_delivery delivery, unsigned int received, unsigned int flags, NSEvent* _Nullable event) -> Key_stroke;

auto scroll_phase_of(NSEvent* _Nullable event) -> std::optional<Scroll_phase>;

// --- [POINTERS]

inline auto is_primary(const CRhinoMouseEventArgs& mouse) -> bool {
    const auto button = mouse.MouseButton();
    return button == CRhinoMouseCallback::left_mouse_button || button == CRhinoMouseCallback::no_mouse_button;
}

auto viewport_for(const Overlay& overlay, unsigned int document) -> std::optional<CRhinoViewport&>;

auto mouse_at(const Overlay& overlay, unsigned int document) -> std::optional<CRhinoMouseEventArgs>;

auto locate_in(const Overlay& overlay, const CRhinoViewport& viewport, ON_2dPoint pixel, drawing::Clock::time_point now) -> std::optional<Pointer_hit>;

auto approach(const Overlay& overlay, const Pointer_position& pointer, drawing::Clock::time_point now) -> void;

auto hover_in(Overlay& overlay, Hover_state& hovered, std::optional<Pointer_hit> hit, drawing::Clock::time_point now) -> std::optional<Hover>;

// --- [GESTURES]

auto stage_of(const Gesture& gesture) -> Stage;

auto held_of(const Gesture& gesture) -> std::optional<Part>;

auto waits(const Overlay& overlay, const drawing::List& list, const CRhinoViewport& viewport) -> bool;

auto commit(const Overlay& overlay, interaction::Hold held, drawing::Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto abandon(Overlay& overlay, drawing::Clock::time_point now, bool interrupted = true) -> void;

auto interrupt(const Overlays& overlays, const std::shared_ptr<drawing::List>& list, std::uint64_t hold, drawing::Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto take_focus(Overlay& overlay, CRhinoDoc& document, Part part, CRhinoUserInterfaceObject::FocusReason reason, drawing::Clock::time_point now, unsigned int viewport = 0U) -> void;

auto handle_mouse_down(Overlay& overlay,
    const CRhinoDoc& source,
    const CRhinoViewport& origin,
    const CRhinoMouseEventArgs& mouse,
    const Pointer_position& pointer,
    std::optional<Pointer_hit> hit,
    drawing::Clock::time_point now) -> void;

auto handle_mouse_move(Overlay& overlay, Hover_state& hovered, const CRhinoMouseEventArgs& mouse, const Pointer_position& pointer, std::optional<Pointer_hit> hit, drawing::Clock::time_point now)
    -> std::optional<Hover>;

auto handle_mouse_up(Overlay& overlay, const CRhinoMouseEventArgs& mouse, const Pointer_position& pointer, std::optional<Pointer_hit> hit, drawing::Clock::time_point now) -> void;

auto handle_double_click(Overlay& overlay, const CRhinoMouseEventArgs& mouse, Part hit, drawing::Clock::time_point now) -> bool;

auto step_scroll(Overlay& overlay, const CRhinoMouseEventArgs& mouse, std::optional<Part> pointed, const Scroll& scroll, drawing::Clock::time_point now) -> void;

auto handle_run_command(Overlay& overlay, drawing::Scene& display, CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, drawing::Clock::time_point now) -> std::optional<CRhinoCommand::result>;

auto handle_key(Overlay& overlay, CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, const Key& key, drawing::Clock::time_point now) -> bool;

}
