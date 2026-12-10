#pragma once

#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <variant>
#include <vector>

#include "rhino/display/lists.h"
#include "rhino/display/state.hpp"
#include "rhino/input/drags.hpp"
#include "rhino/runtime/main_thread.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::ui {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Scroll_phase : std::uint8_t;

class Focusable {
public:
    Focusable() = default;
    Focusable(const Focusable&) = delete("focusable object is a UI object Rhino holds at its address");
    Focusable(Focusable&&) = delete("focusable object is a UI object Rhino holds at its address");
    auto operator=(const Focusable&) -> Focusable& = delete("focusable object is a UI object Rhino holds at its address");
    auto operator=(Focusable&&) -> Focusable& = delete("focusable object is a UI object Rhino holds at its address");
    virtual ~Focusable();

    virtual auto enter(CRhinoDoc& document, bool forward, display::Clock::time_point now) -> bool = 0;

    virtual auto take_keyboard_focus(CRhinoDoc& document, CRhinoUserInterfaceObject::FocusReason reason) -> void = 0;

    virtual auto capture_mouse(CRhinoDoc& document) -> void = 0;

    virtual auto release_keyboard_focus(CRhinoDoc& document) -> void = 0;
};

// --- [MODELS] --------------------------------------------------------------------------

// --- [BINDINGS]

struct Binding {
    ON_UUID owner;
    unsigned int document;
    unsigned int viewport;

    friend auto operator==(const Binding&, const Binding&) -> bool = default;
};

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

struct Child {
    std::shared_ptr<CRhinoUserInterfaceControl> control;
    std::reference_wrapper<Focusable> focusable;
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

// --- [SERVICES] ------------------------------------------------------------------------

// --- [OBJECTS]

class Overlay;

struct Typed_entry : CRhinoUserInterfaceTextBox {
    Typed_entry() = default;
    Typed_entry(const Typed_entry&) = delete("typed entry is a UI object Rhino holds at its address");
    Typed_entry(Typed_entry&&) = delete("typed entry is a UI object Rhino holds at its address");
    auto operator=(const Typed_entry&) -> Typed_entry& = delete("typed entry is a UI object Rhino holds at its address");
    auto operator=(Typed_entry&&) -> Typed_entry& = delete("typed entry is a UI object Rhino holds at its address");
    ~Typed_entry() override;

    auto retire_slot() noexcept -> Protected_region::Retire_holder<Typed_entry>& { return retire_node; }

    Protected_region::Retire_holder<Typed_entry> retire_node{};
    Part target{};
};

template <typename Base>
class Defined_user_interface_object : public Base, public Focusable {
public:
    explicit Defined_user_interface_object(std::weak_ptr<Overlay> overlay) noexcept;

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

    auto OnKeyDown(unsigned int key, unsigned int flags) -> bool override;

    auto OnKeyboardFocusChanged(bool focused) -> void override;

    auto AcceptsKeyboardFocus() const -> bool override;

    auto enter(CRhinoDoc& document, bool forward, display::Clock::time_point now) -> bool override;

    auto take_keyboard_focus(CRhinoDoc& document, CRhinoUserInterfaceObject::FocusReason reason) -> void override;

    auto capture_mouse(CRhinoDoc& document) -> void override;

    auto release_keyboard_focus(CRhinoDoc& document) -> void override;

    virtual auto targets() const -> std::vector<Target> = 0;

    virtual auto port_of(const CRhinoDisplayPipeline& pipeline) const -> std::optional<ON_4iRect> = 0;

protected:
    auto overlay() const -> std::shared_ptr<Overlay>;

private:
    auto step(const CRhinoMouseEventArgs& mouse, double delta, bool precise, Scroll_phase phase, display::Clock::time_point now) -> void;

    std::weak_ptr<Overlay> overlay_;
    std::optional<Part> hovered_;
};

extern template class Defined_user_interface_object<CRhinoUserInterfaceObject>;

extern template class Defined_user_interface_object<CRhinoUserInterfaceLabel>;

struct Panels;

// --- [OVERLAYS]

class Overlay : public std::enable_shared_from_this<Overlay> {
public:
    Overlay(std::weak_ptr<display::State> state, const Binding& bound, display::Clock::time_point now) noexcept;
    Overlay(const Overlay&) = delete("UI objects reach their overlay through a weak pointer");
    Overlay(Overlay&&) = delete("UI objects reach their overlay through a weak pointer");
    auto operator=(const Overlay&) -> Overlay& = delete("UI objects reach their overlay through a weak pointer");
    auto operator=(Overlay&&) -> Overlay& = delete("UI objects reach their overlay through a weak pointer");
    ~Overlay() noexcept;

    auto attach(rasm_rhino_handle list) -> std::expected<void, Refusal>;

    auto detach(rasm_rhino_handle list, std::optional<display::Clock::time_point> now) -> void;

    auto shows(const CRhinoViewport& viewport) const -> bool;

    auto list_of(rasm_rhino_handle list) const -> std::shared_ptr<display::List>;

    std::weak_ptr<display::State> display;
    Binding binding;
    std::vector<rasm_rhino_handle> lists;
    std::shared_ptr<Defined_user_interface_object<CRhinoUserInterfaceObject>> canvas;
    std::shared_ptr<Panels> panels;
    std::shared_ptr<Typed_entry> typed;
    Gesture gesture;
    std::optional<Focus> focus;
    std::optional<Pointer_position> pointer;
    display::Clock::time_point last_at{};
};

// --- [HOSTS]

class Attachment final : public display::Host {
public:
    Attachment(rasm_rhino_handle list, std::shared_ptr<Overlay> overlay, display::Clock::time_point now, double uptime_seconds);
    ~Attachment() noexcept override;

    auto shows(const CRhinoViewport& viewport) const -> bool override;

    auto redefined() -> void override;

private:
    std::shared_ptr<Overlay> overlay_;
    input::Gestures gestures_;
};

struct State {
    std::vector<std::weak_ptr<Overlay>> overlays;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OBJECTS]

auto adopt(const Binding& binding, const std::shared_ptr<CRhinoUserInterfaceObject>& object) -> bool;

auto retire(CRhinoUserInterfaceObject& object) -> void;

// --- [GESTURES]

auto mouse_at() -> std::optional<CRhinoMouseEventArgs>;

auto run(Overlay& overlay, const CRhinoMouseEventArgs& mouse, Waiting waiting, display::Clock::time_point now) -> void;

auto commit(Overlay& overlay, const CRhinoMouseEventArgs& mouse, rasm_rhino_handle list, std::optional<std::uint32_t> part, std::uint32_t component, double value, display::Clock::time_point now)
    -> void;

auto raise(Overlay& overlay, const CRhinoMouseEventArgs& mouse, rasm_rhino_handle list, std::uint32_t edit, ON_wString text, display::Clock::time_point now) -> void;

// --- [PANELS]

auto layout(Overlay& overlay) -> void;

auto claims(const Overlay& overlay, const CRhinoMouseEventArgs& mouse) -> bool;

auto dismiss(Overlay& overlay, const CRhinoMouseEventArgs& mouse, display::Clock::time_point now) -> bool;

auto enter_panels(const Overlay& overlay, CRhinoDoc& document, bool forward, display::Clock::time_point now) -> bool;

// --- [CELLS]

auto cell_of(const std::shared_ptr<Overlay>& overlay, rasm_rhino_handle list, std::uint32_t cell, rasm_rhino_cell_kind kind) -> Child;

auto typed_entry_of(const std::shared_ptr<Overlay>& overlay, Part part, const ON_3dPoint& at, const ON_wString& readout) -> std::shared_ptr<Typed_entry>;

}
