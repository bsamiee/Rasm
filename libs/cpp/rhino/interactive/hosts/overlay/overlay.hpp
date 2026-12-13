#pragma once

#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <span>
#include <vector>

#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"
#include "rhino/interactive/gestures/drags.hpp"
#include "rhino/interactive/hosts.h"
#include "rhino/interactive/hosts/overlay/interactions.hpp"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"

namespace rasm::rhino::ui {

// --- [MODELS] --------------------------------------------------------------------------

struct Binding {
    ON_UUID owner;
    unsigned int document;
    unsigned int viewport;

    friend auto operator==(const Binding&, const Binding&) -> bool = default;
};

// --- [SERVICES] ------------------------------------------------------------------------

class Focusable {
public:
    Focusable() = default;
    Focusable(Focusable&&) = delete("focusable object is a UI object Rhino holds at its address");
    auto operator=(Focusable&&) -> Focusable& = delete("focusable object is a UI object Rhino holds at its address");
    virtual ~Focusable();

    virtual auto redefined() -> void {}

    virtual auto enter(CRhinoDoc& document, bool forward, scene::Clock::time_point now) -> bool = 0;

    virtual auto take_keyboard_focus(CRhinoDoc& document, CRhinoUserInterfaceObject::FocusReason reason) -> void = 0;

    virtual auto capture_mouse(CRhinoDoc& document) -> void = 0;

    virtual auto release_keyboard_focus(CRhinoDoc& document) -> void = 0;
};

struct Panels;

struct Typed_entry;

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

    auto OnCharacter(unsigned int character, unsigned int flags) -> bool override;

    auto OnKeyDown(unsigned int key, unsigned int flags) -> bool override;

    auto OnKeyboardFocusChanged(bool focused) -> void override;

    auto AcceptsKeyboardFocus() const -> bool override;

    auto enter(CRhinoDoc& document, bool forward, scene::Clock::time_point now) -> bool override;

    auto take_keyboard_focus(CRhinoDoc& document, CRhinoUserInterfaceObject::FocusReason reason) -> void override;

    auto capture_mouse(CRhinoDoc& document) -> void override;

    auto release_keyboard_focus(CRhinoDoc& document) -> void override;

    virtual auto targets() const -> std::span<const Target> = 0;

    virtual auto port_of(const CRhinoDisplayPipeline& pipeline) const -> std::optional<ON_4iRect> = 0;

protected:
    auto overlay() const -> std::shared_ptr<Overlay>;

private:
    struct Mouse_hit {
        unsigned int viewport{};
        unsigned int frame{};
        std::uint64_t revision{};
        ON_2fPoint at{0.0F, 0.0F};
        std::optional<Part> part;
    };

    template <typename Work, typename BuiltIn>
    auto on_pointer(const CRhinoMouseEventArgs& mouse, std::reference_wrapper<decltype(scene::Clock::now)> read_time, Work work, BuiltIn built_in) -> void;

    auto hit(const Overlay& owner, const CRhinoMouseEventArgs& mouse, std::span<const Target> current, std::optional<ON_4iRect> port) -> std::optional<Part>;

    auto step(const CRhinoMouseEventArgs& mouse, double delta, bool precise, NSEvent* _Nullable event, scene::Clock::time_point now) -> void;

    auto on_key(Key_delivery delivery, unsigned int key, unsigned int flags, scene::Clock::time_point now) -> bool;

    std::weak_ptr<Overlay> overlay_;
    std::optional<Part> hovered_;
    std::optional<Mouse_hit> last_hit_;
};

extern template class Defined_user_interface_object<CRhinoUserInterfaceObject>;

extern template class Defined_user_interface_object<CRhinoUserInterfaceLabel>;

// --- [OVERLAYS]

class Overlay : public std::enable_shared_from_this<Overlay> {
public:
    Overlay(std::weak_ptr<scene::State> state, const Binding& bound, scene::Clock::time_point now, scene::Clock::time_point boot) noexcept;
    Overlay(Overlay&&) = delete("UI objects reach their overlay through a weak pointer");
    auto operator=(Overlay&&) -> Overlay& = delete("UI objects reach their overlay through a weak pointer");
    ~Overlay() noexcept;

    auto attach(rasm_rhino_handle list) -> std::expected<void, Refusal>;

    auto detach(rasm_rhino_handle list, std::optional<scene::Clock::time_point> now) -> void;

    auto watch_shortcuts(bool focused) -> void;

    auto shows(const CRhinoViewport& viewport) const -> bool;

    auto list_of(rasm_rhino_handle list) const -> std::shared_ptr<scene::List>;

    auto end_typed(bool ends) -> void;

    std::weak_ptr<scene::State> display;
    Binding binding;
    std::vector<rasm_rhino_handle> lists;
    std::vector<Target> targets;
    std::uint64_t layout_revision{};
    std::shared_ptr<Defined_user_interface_object<CRhinoUserInterfaceObject>> canvas;
    std::shared_ptr<Panels> panels;
    std::shared_ptr<Typed_entry> typed;
    Gesture gesture;
    std::optional<Focus> focus;
    std::optional<Pointer_position> pointer;
    id _Nullable shortcut_monitor{};
    __weak NSEvent* _Nullable consumed_key{};
    unsigned int focus_document{};
    scene::Clock::time_point last_at{};
    scene::Clock::time_point boot_epoch;
};

// --- [HOSTS]

class Attachment final : public scene::Host {
public:
    Attachment(rasm_rhino_handle list, std::shared_ptr<Overlay> overlay);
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

auto adopt(const Binding& binding, const std::shared_ptr<CRhinoUserInterfaceObject>& object) -> bool;

auto retire(CRhinoUserInterfaceObject& object) -> void;

auto add_ui_object(scene::State& scene_state, State& state, rasm_rhino_handle list, const rasm_rhino_overlay& overlay, scene::Clock::time_point now, scene::Clock::time_point boot)
    -> std::expected<rasm_rhino_handle, Refusal>;

auto focus_ui_object(scene::State& scene_state, State& state, std::uint32_t document, scene::Clock::time_point now) -> std::expected<void, Refusal>;

}
