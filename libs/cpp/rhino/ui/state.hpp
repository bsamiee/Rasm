#pragma once

#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <variant>
#include <vector>

#include "rhino/display/lists.h"
#include "rhino/display/lists.hpp"
#include "rhino/display/state.hpp"
#include "rhino/input/drags.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/main_thread.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::ui {

// --- [TYPES] ---------------------------------------------------------------------------

using FocusReason = CRhinoUserInterfaceObject::FocusReason;

class Focusable {
public:
    Focusable() = default;
    Focusable(const Focusable&) = delete("focusable object is a UI object Rhino holds at its address");
    Focusable(Focusable&&) = delete("focusable object is a UI object Rhino holds at its address");
    auto operator=(const Focusable&) -> Focusable& = delete("focusable object is a UI object Rhino holds at its address");
    auto operator=(Focusable&&) -> Focusable& = delete("focusable object is a UI object Rhino holds at its address");
    virtual ~Focusable() = default;

    virtual auto enter(CRhinoDoc& document, bool forward, FocusReason reason, display::Clock::time_point now) -> bool = 0;
};

// --- [MODELS] --------------------------------------------------------------------------

// --- [BINDINGS]

struct Binding {
    display::Clock::duration commit_delay;
    ON_UUID owner;
    unsigned int document;
    unsigned int viewport;
};

struct Target {
    RasmRhinoHandle list;
    RasmRhinoRange parts;
    bool cell;
};

struct Part {
    RasmRhinoHandle list;
    std::uint32_t part;

    friend auto operator==(const Part&, const Part&) -> bool = default;
};

struct Child {
    std::shared_ptr<CRhinoUserInterfaceControl> control;
    std::reference_wrapper<Focusable> focusable;
};

struct Focus {
    Part part;
    FocusReason reason;
};

struct PointerPosition {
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
    RasmRhinoHandle list;
    Action action;
};

struct Pressing {
    Part part;
};

struct Running {
    RasmRhinoHandle list;
};

struct Solving {
    RasmRhinoHandle list;
    input::Hold held;
    std::unique_ptr<CRhinoGripUserInterfaceObject> solver;
};

struct Stepping {
    RasmRhinoHandle list;
    input::Hold held;
    CRhinoMouseEventArgs mouse;
    Timer commit{};
    std::uint32_t component;
    double steps{};
};

using Gesture = std::variant<std::monostate, Waiting, Running, Pressing, Solving, Stepping>;

// --- [SERVICES] ------------------------------------------------------------------------

// --- [OBJECTS]

class Overlay;

template <typename Base>
class DefinedUserInterfaceObject : public Base, public Focusable {
public:
    explicit DefinedUserInterfaceObject(std::weak_ptr<Overlay> overlay) noexcept;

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

    auto enter(CRhinoDoc& document, bool forward, FocusReason reason, display::Clock::time_point now) -> bool override;

    virtual auto targets() const -> std::vector<Target> = 0;

    virtual auto port_of(const CRhinoDisplayPipeline& pipeline) const -> std::optional<ON_4iRect> = 0;

protected:
    auto overlay() const -> std::shared_ptr<Overlay>;

private:
    auto locate(const CRhinoMouseEventArgs& mouse) const -> std::optional<Part>;

    auto hover(std::optional<Part> hit, display::Clock::time_point now) -> void;

    auto step(const CRhinoMouseEventArgs& mouse, double delta, bool precise, display::Clock::time_point now) -> void;

    auto take(CRhinoDoc& document, Part part, FocusReason reason, display::Clock::time_point now) -> void;

    std::weak_ptr<Overlay> overlay_;
    std::optional<Part> hovered_;
};

extern template class DefinedUserInterfaceObject<CRhinoUserInterfaceObject>;

extern template class DefinedUserInterfaceObject<CRhinoUserInterfaceLabel>;

class Canvas;

struct Panels;

// --- [OVERLAYS]

class Overlay : public std::enable_shared_from_this<Overlay> {
public:
    Overlay(std::weak_ptr<display::State> state, const Binding& bound) noexcept;
    Overlay(const Overlay&) = delete("UI objects reach their overlay through a weak pointer");
    Overlay(Overlay&&) = delete("UI objects reach their overlay through a weak pointer");
    auto operator=(const Overlay&) -> Overlay& = delete("UI objects reach their overlay through a weak pointer");
    auto operator=(Overlay&&) -> Overlay& = delete("UI objects reach their overlay through a weak pointer");
    ~Overlay();

    auto attach(RasmRhinoHandle list) -> std::expected<void, Refusal>;

    auto detach(RasmRhinoHandle list, display::Clock::time_point now) -> void;

    auto shows(const CRhinoViewport& viewport) const -> bool;

    auto list_of(RasmRhinoHandle list) const -> std::shared_ptr<display::List>;

    std::weak_ptr<display::State> display;
    Binding binding;
    std::vector<RasmRhinoHandle> lists;
    std::shared_ptr<Canvas> canvas;
    std::shared_ptr<Panels> panels;
    std::shared_ptr<CRhinoUserInterfaceTextBox> typed;
    Gesture gesture;
    std::optional<Focus> focus;
    std::optional<PointerPosition> pointer;
};

// --- [HOSTS]

class Attachment final : public display::Host {
public:
    Attachment(RasmRhinoHandle list, std::shared_ptr<Overlay> overlay, input::Now& clock);
    Attachment(const Attachment&) = delete("attachment detaches its list once");
    Attachment(Attachment&&) = delete("attachment detaches its list once");
    auto operator=(const Attachment&) -> Attachment& = delete("attachment detaches its list once");
    auto operator=(Attachment&&) -> Attachment& = delete("attachment detaches its list once");
    ~Attachment() override;

    auto shows(const CRhinoViewport& viewport) const -> bool override;

    auto extends(const CRhinoViewport& viewport) const -> bool override;

private:
    std::shared_ptr<Overlay> overlay_;
    input::Now& clock_;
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

auto mouse_at(CRhinoViewport& viewport) -> CRhinoMouseEventArgs;

auto run(Overlay& overlay, const CRhinoMouseEventArgs& mouse, Waiting waiting, display::Clock::time_point now) -> void;

auto commit(Overlay& overlay, const CRhinoMouseEventArgs& mouse, RasmRhinoHandle list, std::optional<std::uint32_t> part, std::uint32_t component, double value, display::Clock::time_point now)
    -> void;

auto raise(Overlay& overlay, const CRhinoMouseEventArgs& mouse, RasmRhinoHandle list, std::uint32_t edit, ON_wString text, display::Clock::time_point now) -> void;

auto announce(const ON_wString& text) -> void;

// --- [PANELS]

auto layout(Overlay& overlay) -> void;

auto claims(const Overlay& overlay, const CRhinoMouseEventArgs& mouse) -> bool;

auto dismisses(const Overlay& overlay) -> bool;

auto dismiss(Overlay& overlay, const CRhinoMouseEventArgs& mouse, display::Clock::time_point now) -> void;

auto enter_panels(const Overlay& overlay, CRhinoDoc& document, bool forward, display::Clock::time_point now) -> bool;

// --- [CELLS]

auto cell_of(const std::shared_ptr<Overlay>& overlay, RasmRhinoHandle list, std::uint32_t cell) -> Child;

auto typed_entry_of(const std::shared_ptr<Overlay>& overlay, Part part, const ON_3dPoint& at, const ON_wString& readout) -> std::shared_ptr<CRhinoUserInterfaceTextBox>;

}
