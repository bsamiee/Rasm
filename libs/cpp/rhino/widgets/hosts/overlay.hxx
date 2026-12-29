#pragma once

#include <algorithm>
#include <compare>
#include <concepts>
#include <cstddef>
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

#include "data/outcomes/overloaded.hxx"
#include "rhino/errors.hxx"
#include "rhino/identities.h"
#include "rhino/threads.hxx"
#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/drawing/views.hxx"
#include "rhino/widgets/interaction/events.hxx"
#include "rhino/widgets/interaction/gestures.hxx"
#include "rhino/widgets/interaction/guides.hxx"
#include "rhino/widgets/interaction/holds.hxx"
#include "rhino/widgets/interaction/pointers.hxx"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hxx"
#include "rhino/widgets/lists/rows.hxx"
#include "rhino/widgets/text/lettering.hxx"
#include "scenes.h"
#include "scenes.hxx"

@class NSCursor;
@class NSEvent;

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

class Entry;
class Overlay;
struct Overlays;
struct State;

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

    auto index_in(const List& list) const noexcept -> std::optional<std::uint32_t> {
        const auto& rows = list.rows;
        return at.list != list.handle || !rows                                                          ? std::nullopt
               : defined < list.defined                                                                 ? rows->part_index(id)
               : list.current(defined) && at.part < rows->parts.size() && rows->parts[at.part].id == id ? std::optional{at.part}
                                                                                                        : std::nullopt;
    }
};

struct Held_part {
    std::shared_ptr<List> list;
    std::shared_ptr<const Rows> rows;
    std::uint32_t index;
    std::uint64_t defined;

    auto row() const [[clang::lifetimebound]] -> const rhino_part& { return rows->parts[index]; }

    auto part() const noexcept -> Part { return {.list = list->handle, .part = index}; }

    auto reference() const noexcept -> Part_reference { return {.at = part(), .defined = defined, .id = row().id}; }

    static auto at(const std::shared_ptr<List>& list, std::uint32_t index) noexcept -> std::optional<Held_part> {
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

// --- [POINTERS]

struct Pointer_hit {
    Part_reference target;
    ON_3dPoint station;
    std::optional<ON_2dPoint> surface{};
    std::optional<ON_2dPoint> source{};
    std::optional<ON_3dPoint> world{};
    std::optional<ON_Xform> pictured{};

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
    std::shared_ptr<Authority> authority{};
};

struct Pressing {
    std::shared_ptr<List> list;
    std::shared_ptr<Authority> authority{};
    Part_reference target;
    Pointer down;
    unsigned int viewport;
    Pointer_position position{};

    auto current() const noexcept -> std::optional<std::uint32_t> {
        const auto owner = authority && !authority->finished && !authority->superseded_press ? authority->list.lock() : nullptr;
        const auto pressed = owner && owner == list ? owner->interaction.held(authority->contact.hold) : std::nullopt;
        return pressed && target.index_in(*owner) == pressed ? pressed : std::nullopt;
    }
};

struct Running {
    std::shared_ptr<Authority> authority{};
};

struct Accepted_pointer {
    Pointer pointer;
    ON_Xform transform;
    unsigned int viewport;
};

struct Pointer_drag {
    Hold held;
    std::unique_ptr<Resolver> solver;
    ON_2dVector offset{ON_2dVector::ZeroVector};
    std::optional<ON_3dPoint> grabbed{};
    std::optional<ON_Xform> pictured{};
    std::optional<Accepted_pointer> accepted{};
    Pointer_position down;
    bool moved{};
    bool sampling{};

    auto moving(const Pointer_position& pointer) const -> bool;
};

struct Step_edit {
    Hold held;
    double steps{};
    unsigned int viewport;
    bool moved{};
    bool sampling{};
};

struct Gesture : std::variant<std::monostate, Waiting, Running, Pressing, std::shared_ptr<Pointer_drag>, std::shared_ptr<Step_edit>> {
    using variant::variant;

    template <typename Case>
    auto held() & [[clang::lifetimebound]] -> std::optional<Case&> {
        return visit<std::optional<Case&>>(data::outcomes::Overloaded{[](Case& active [[clang::lifetimebound]]) static -> Case& { return active; }, [](auto&) static { return std::nullopt; }});
    }

    template <typename Edit>
    auto editing() & -> std::shared_ptr<Edit> {
        return held<std::shared_ptr<Edit>>().value_or(nullptr);
    }

    template <typename Case>
    auto take(Gesture next = {}) -> std::optional<Case> {
        const auto advance = [&](Case active) {
            *this = std::move(next);
            return active;
        };
        return std::move(*this).visit<std::optional<Case>>(data::outcomes::Overloaded{advance, [](const auto&) static { return std::nullopt; }});
    }

    auto captures_pointer() & -> bool { return held<Pressing>() || held<std::shared_ptr<Pointer_drag>>(); }

    auto authority() const -> std::shared_ptr<Authority>;

    auto stage() const -> Stage;

    auto target() const -> std::optional<Part>;
};

struct Binding {
    ON_UUID owner;
    unsigned int document;
    unsigned int viewport;

    friend auto operator==(const Binding&, const Binding&) -> bool = default;

    auto shows(const CRhinoViewport& port) const -> bool;

    auto outputs(const CRhinoDisplayPipeline& pipeline) const -> bool;
};

struct Focused_input {
    bool focused;
    bool entering;
};

class Canvas final : public CRhinoUserInterfaceObject, public values::Protected_region::Retire_node {
public:
    explicit Canvas(std::weak_ptr<Overlay> overlay) noexcept;
    Canvas(Canvas&&) = delete("canvas is a UI object Rhino holds at its address");
    auto operator=(Canvas&&) -> Canvas& = delete("canvas is a UI object Rhino holds at its address");
    ~Canvas() override = default;

    auto Draw(CRhinoDisplayPipeline& pipeline) -> void override;

    auto IsMouseOver(const CRhinoMouseEventArgs& mouse) -> bool override;

    auto CameraDepth(const ON_Plane& camera) const -> double override;

    auto OnMouseEnter(const CRhinoMouseEventArgs& mouse) -> void override;

    auto OnMouseLeave(const CRhinoMouseEventArgs& mouse) -> void override;

    auto OnMouseDown(const CRhinoMouseEventArgs& mouse) -> void override;

    auto OnMouseMove(const CRhinoMouseEventArgs& mouse) -> void override;

    auto OnMouseUp(const CRhinoMouseEventArgs& mouse) -> void override;

    auto OnMouseDoubleClick(const CRhinoMouseEventArgs& mouse) -> void override;

    auto OnMouseWheel(const CRhinoMouseEventArgs& mouse, int delta) -> void override;

    auto OnTrackpadScroll(const CRhinoMouseEventArgs& mouse, float horizontal, float vertical) -> void override;

    auto OnRunCommand(const CRhinoCommandContext& context, const CRhinoMouseEventArgs& mouse) -> CRhinoCommand::result override;

    auto OnCharacter(unsigned int character, unsigned int flags) -> bool override;

    auto OnKeyDown(unsigned int key, unsigned int flags) -> bool override;

    auto OnKeyboardFocusChanged(bool focused) -> void override;

    auto AcceptsKeyboardFocus() const -> bool override;

    auto enter(CRhinoDoc& document, Direction direction, Clock::time_point now, FocusReason reason = FocusReason::Navigation) -> bool;

    auto redefined(Overlay& overlay, Clock::time_point now) -> void;

    auto clear_hover() -> void;

    auto take_keyboard_focus(CRhinoDoc& document, CRhinoUserInterfaceObject::FocusReason reason) -> void { SetKeyboardFocus(&document, reason); }

    auto capture_mouse(CRhinoDoc& document) -> void { SetMouseCapture(&document); }

    auto release_keyboard_focus(CRhinoDoc& document) -> void { ReleaseKeyboardFocus(&document); }

private:
    struct Mouse_key {
        std::uint64_t revision;
        unsigned int viewport;
        ON_2fPoint at;
        ON_SHA1_Hash projection;
        ON_Xform clip;
        float scale;

        auto operator==(const Mouse_key& other) const -> bool {
            return revision == other.revision && viewport == other.viewport && at == other.at && projection == other.projection && clip == other.clip && std::is_eq(scale <=> other.scale);
        }
    };

    struct Mouse_hit {
        Mouse_key key;
        std::optional<Pointer_hit> hit;
    };

    static auto key_of(const Overlay& owner, const CRhinoViewport& viewport, const Pointer_position& pointer) -> Mouse_key;

    auto hit(const Overlay& owner, const CRhinoViewport& viewport, const Pointer_position& pointer, Clock::time_point now) -> std::optional<Pointer_hit>;

    auto unpoint(Overlay& owner, Clock::time_point now, bool interrupt) -> void;

    auto on_pointer(const CRhinoMouseEventArgs& mouse, Clock::time_point now, bool continuing, auto work, std::invocable auto built_in) -> void;

    auto scroll(const CRhinoMouseEventArgs& mouse, Clock::time_point now, double fallback, bool trackpad, std::invocable auto built_in) -> void;

    auto on_key(Key_delivery delivery, unsigned int key, unsigned int flags, Clock::time_point now) -> bool;

    std::weak_ptr<Overlay> overlay_;
    std::optional<Mouse_hit> last_hit_;
    Hover_state hovered_;
    __weak NSEvent* _Nullable consumed_key_{};
    bool refreshing_{};
};

class Overlay : public std::enable_shared_from_this<Overlay> {
public:
    struct Attached {
        std::shared_ptr<List> list;
        std::vector<rhino_handle> hosts;
        std::unique_ptr<Gestures> gestures;
    };

    Overlay(std::weak_ptr<Scene> state, std::weak_ptr<const Overlays> shown, const Binding& bound, Clock::time_point now) noexcept;
    Overlay(Overlay&&) = delete("UI objects reach their overlay through a weak pointer");
    auto operator=(Overlay&&) -> Overlay& = delete("UI objects reach their overlay through a weak pointer");
    ~Overlay() noexcept;

    auto mount() -> std::expected<void, values::Rhino_error>;

    auto attach(const std::shared_ptr<List>& list, rhino_handle host) -> void;

    auto detach(rhino_handle list, rhino_handle host, Clock::time_point now) -> void;

    auto shows(const CRhinoViewport& viewport) const -> bool;

    auto lists() const {
        const auto snapshot = attached;
        const auto state = lock_scene(display);
        return std::views::indices(state && snapshot ? snapshot->size() : 0UZ) | std::views::transform([snapshot, state](std::size_t index) -> std::optional<std::shared_ptr<List>> {
            const auto& held = *(*snapshot)[index];
            const auto registered = [&](rhino_handle host) { return state->hosts.find(host).has_value(); };
            const auto current = [&](const std::shared_ptr<List>& list) { return list == held.list && std::ranges::any_of(held.hosts, registered); };
            return held.list && held.list->registration.active() && state->lists.find(held.list->handle).transform(current).value_or(false) ? std::optional{held.list} : std::nullopt;
        }) | std::views::join;
    }

    auto interrupt_scroll(rhino_handle list, std::uint64_t hold) const -> void;

    auto list_of(rhino_handle list) const -> std::shared_ptr<List>;

    auto navigated() const -> bool {
        return focus_viewport != 0U && canvas && canvas->HasKeyboardFocus() && std::ranges::any_of(focused_part(), [this](const Held_part& part) {
            const auto& interaction = part.list->interaction;
            return interaction.focused == part.index && (interaction.focus_viewport == 0U || interaction.focus_viewport == focus_viewport);
        });
    }

    auto idle_pointer() const -> std::optional<Pointer_position> { return gesture.stage() == Stage::idle && !entry && !navigated() ? pointer : std::nullopt; }

    auto part_of(Part part) const -> std::optional<Held_part> { return Held_part::at(list_of(part.list), part.part); }

    auto part_of(const Part_reference& part) const -> std::optional<Held_part> {
        const auto list = list_of(part.at.list);
        return list ? part.index_in(*list).and_then([&](std::uint32_t index) { return Held_part::at(list, index); }) : std::nullopt;
    }

    auto focused() const -> std::optional<Part> { return focused_part().transform(&Held_part::part); }

    auto blur(Clock::time_point now) -> void;

    auto has_secondary(const std::optional<Pointer_hit>& hit) const -> bool {
        return hit.and_then([this](const Pointer_hit& at) { return part_of(at.target); }).transform([](const Held_part& part) static { return part.row().secondary.count != 0U; }).value_or(false);
    }

    auto fields(Part part, unsigned int viewport = 0U) const -> std::vector<Field>;

    auto access_to(rhino_handle list) const -> std::optional<List_access> {
        return access_of(display, list).and_then([this](List_access held) {
            return attached && std::ranges::contains(*attached, held.list, &Attached::list) ? std::optional{std::move(held)} : std::nullopt;
        });
    }

    const std::weak_ptr<Scene> display;
    const std::weak_ptr<const Overlays> siblings;
    const Binding binding;
    std::shared_ptr<const std::vector<std::shared_ptr<Attached>>> attached{};
    std::shared_ptr<Canvas> canvas;
    std::shared_ptr<Entry> entry;
    Gesture gesture;
    std::optional<Part_reference> focus;
    std::optional<Part_reference> opener;
    std::optional<Pointer_position> pointer;
    std::optional<Pointer_position> navigated_at;
    Clock::time_point last_at{};
    unsigned int focus_document{};
    unsigned int focus_viewport{};

private:
    auto focused_part() const -> std::optional<Held_part> {
        return focus.and_then([this](const Part_reference& part) { return part_of(part); });
    }
};

class Attachment final : public Host {
public:
    Attachment(const std::shared_ptr<List>& list, std::shared_ptr<Overlay> overlay, rhino_handle host);
    ~Attachment() noexcept override;

    auto shows(const CRhinoViewport& viewport) const -> bool override;

    auto attached(const CRhinoViewport& viewport) const -> bool override;

    auto outputs(const CRhinoDisplayPipeline& pipeline) const -> bool override;

    auto overlaid() const noexcept -> bool override { return true; }

    auto redefined(Clock::time_point now) -> void override;

private:
    std::shared_ptr<Overlay> overlay_;
    rhino_handle host_;
};

struct Overlays : std::enable_shared_from_this<Overlays> {
    auto typing() const -> bool;

    std::vector<std::weak_ptr<Overlay>> overlays;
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

// --- [POINTERS]

inline auto is_primary(const CRhinoMouseEventArgs& mouse) -> bool {
    const auto button = mouse.MouseButton();
    return button == CRhinoMouseCallback::left_mouse_button || button == CRhinoMouseCallback::no_mouse_button;
}

auto viewport_for(const Overlay& overlay, unsigned int document) -> std::optional<CRhinoViewport&>;

// --- [GESTURES]

auto waits(const Overlay& overlay, const List& list, const CRhinoViewport& viewport) -> bool;

auto commit(const Overlay& overlay, Hold held, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto abandon(Overlay& overlay, Clock::time_point now, bool interrupted = true) -> void;

auto interrupt(const Overlays& overlays, const std::shared_ptr<List>& list, std::uint64_t hold, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto focus(State& state, std::uint32_t document, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto focused_input(unsigned int document) -> std::optional<Focused_input>;

auto take_focus(Overlay& overlay, CRhinoDoc& document, Part part, CRhinoUserInterfaceObject::FocusReason reason, Clock::time_point now, unsigned int viewport = 0U) -> void;

auto add_user_interface_object(const Binding& binding, const std::shared_ptr<CRhinoUserInterfaceObject>& object) -> bool;

auto remove_user_interface_object(CRhinoUserInterfaceObject& object) -> bool;

auto is_in_viewport(const CRhinoViewport& viewport, ON_2fPoint device) -> bool;

auto add_ui_object(Scene& display, Overlays& overlays, rhino_handle list, const rhino_user_interface_object& overlay, Clock::time_point now) -> std::expected<rhino_handle, values::Rhino_error>;

}
