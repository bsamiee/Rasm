#pragma once

#include <algorithm>
#include <concepts>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/interactive/gestures/monitors.hpp"
#include "rhino/interactive/hosts/hosts.h"
#include "rhino/interactive/hosts/interactions.hpp"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/records.h"
#include "rhino/values/retirement.hpp"

namespace rhino::interactive::hosts {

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

    virtual auto object() noexcept -> CRhinoUserInterfaceObject& = 0;

    virtual auto redefined() -> void {}

    virtual auto enter(CRhinoDoc& document, Direction direction, scene::Clock::time_point now) -> bool = 0;

    virtual auto take_keyboard_focus(CRhinoDoc& document, CRhinoUserInterfaceObject::FocusReason reason) -> void = 0;

    virtual auto capture_mouse(CRhinoDoc& document) -> void = 0;

    virtual auto release_keyboard_focus(CRhinoDoc& document) -> void = 0;
};

template <std::derived_from<CRhinoUserInterfaceObject> Base>
class Focusable_object : public Base, public Focusable {
public:
    using Base::Base;

    auto object() noexcept -> CRhinoUserInterfaceObject& override { return *this; }

    auto take_keyboard_focus(CRhinoDoc& document, CRhinoUserInterfaceObject::FocusReason reason) -> void override { this->SetKeyboardFocus(&document, reason); }

    auto capture_mouse(CRhinoDoc& document) -> void override { this->SetMouseCapture(&document); }

    auto release_keyboard_focus(CRhinoDoc& document) -> void override { this->ReleaseKeyboardFocus(&document); }
};

template <std::derived_from<CRhinoUserInterfaceObject> Base>
class Defined_user_interface_object : public Focusable_object<Base> {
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

    auto enter(CRhinoDoc& document, Direction direction, scene::Clock::time_point now) -> bool override;

    virtual auto targets() const -> std::span<const Target> = 0;

protected:
    auto overlay() const -> std::shared_ptr<Overlay> { return overlay_.lock(); }

    auto draw(CRhinoDisplayPipeline& pipeline, scene::Clock::time_point now) -> void;

private:
    struct Mouse_key {
        unsigned int viewport;
        unsigned int frame;
        std::uint64_t revision;
        ON_2fPoint at;

        auto operator==(const Mouse_key&) const -> bool = default;
    };

    struct Mouse_hit {
        Mouse_key key;
        std::optional<Part> part;
    };

    auto on_pointer(const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now, std::invocable auto built_in, std::invocable<Overlay&, const CRhinoViewport&> auto work) -> void;

    auto hit(const Overlay& owner, const CRhinoMouseEventArgs& mouse, std::span<const Target> current) -> std::optional<Part>;

    auto step(const CRhinoMouseEventArgs& mouse, const Scroll& scroll, scene::Clock::time_point now) -> void;

    auto on_key(Key_delivery delivery, unsigned int key, unsigned int flags, scene::Clock::time_point now) -> bool;

    std::weak_ptr<Overlay> overlay_;
    std::optional<Part> hovered_;
    std::optional<Mouse_hit> last_hit_;
};

extern template class Defined_user_interface_object<CRhinoUserInterfaceObject>;

// --- [ENTRIES]

class Entry final : public CRhinoUserInterfaceTextBox, public values::Protected_region::Retire_node {
public:
    Entry(std::weak_ptr<Overlay> overlay, Part part, gestures::Hold held, std::uint32_t written) noexcept;
    Entry(Entry&&) = delete("an entry is a UI object Rhino holds at its address");
    auto operator=(Entry&&) -> Entry& = delete("an entry is a UI object Rhino holds at its address");
    ~Entry() override;

    auto Draw(CRhinoDisplayPipeline& pipeline) -> void override;

    auto OnKeyDown(unsigned int key, unsigned int flags) -> bool override;

    auto OnKeyboardFocusChanged(bool focused) -> void override;

    auto OnTextChanged() -> void override;

    auto OnEditCanceled() -> void override;

    auto restyle(scene::Clock::time_point now) -> void;

    auto target() const noexcept -> Part { return target_; }

private:
    struct Reading {
        double value;
        ON_wString refusal{};
    };

    auto refused_plate(CRhinoDisplayPipeline& pipeline, scene::Clock::time_point now) -> void;

    auto read() const -> std::expected<Reading, ON_wString>;

    auto refuse(ON_wString reason, scene::Clock::time_point now) -> void;

    auto accept(Overlay& overlay, scene::Clock::time_point now) -> bool;

    auto step(double steps) -> void;

    Part target_;
    gestures::Hold held_;
    std::uint32_t component_;
    std::weak_ptr<Overlay> overlay_;
    ON_wString refusal_;
    bool asked_{};
};

// --- [OVERLAYS]

class Overlay : public std::enable_shared_from_this<Overlay> {
public:
    Overlay(std::weak_ptr<scene::Scene> state, std::weak_ptr<const Overlays> shown, const Binding& bound, scene::Clock::time_point now) noexcept;
    Overlay(Overlay&&) = delete("UI objects reach their overlay through a weak pointer");
    auto operator=(Overlay&&) -> Overlay& = delete("UI objects reach their overlay through a weak pointer");
    ~Overlay() noexcept;

    auto attach(const std::shared_ptr<scene::List>& list) -> std::expected<void, values::Rhino_error>;

    auto detach(rasm_rhino_handle list, std::optional<scene::Clock::time_point> now) -> void;

    auto shows(const CRhinoViewport& viewport) const -> bool;

    auto list_of(rasm_rhino_handle list) const -> std::shared_ptr<scene::List>;

    auto part_of(Part part) const -> std::optional<Held_row<rasm_rhino_part>> { return row_of(list_of(part.list), &scene::Rows::parts, part.part); }

    auto with_list(rasm_rhino_handle list, std::invocable<scene::List&> auto work) const -> void {
        const std::shared_ptr<scene::List> held = list_of(list);
        std::ranges::for_each(values::borrowed(held.get()), std::move(work));
    }

    std::weak_ptr<scene::Scene> display;
    std::weak_ptr<const Overlays> siblings;
    Binding binding;
    std::vector<std::shared_ptr<scene::List>> lists;
    std::vector<Target> targets;
    std::uint64_t layout_revision{};
    std::shared_ptr<Defined_user_interface_object<CRhinoUserInterfaceObject>> canvas;
    std::shared_ptr<Entry> entry;
    Gesture gesture;
    std::optional<Part> focus;
    std::optional<Pointer_position> pointer;
    __weak NSEvent* _Nullable consumed_key{};
    unsigned int focus_document{};
    scene::Clock::time_point last_at{};
};

// --- [HOSTS]

class Attachment final : public scene::Host {
public:
    Attachment(rasm_rhino_handle list, std::shared_ptr<Overlay> overlay);
    ~Attachment() noexcept override;

    auto shows(const CRhinoViewport& viewport) const -> bool override;

    auto overlaid() const noexcept -> bool override { return true; }

    auto redefined() -> void override;

private:
    std::shared_ptr<Overlay> overlay_;
    gestures::Gestures gestures_;
};

struct Overlays : std::enable_shared_from_this<Overlays> {
    auto typing() const -> bool {
        return std::ranges::any_of(overlays | std::views::transform(&std::weak_ptr<Overlay>::lock), [](const std::shared_ptr<Overlay>& held) { return held != nullptr && held->entry != nullptr; });
    }

    std::vector<std::weak_ptr<Overlay>> overlays;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto adopt(const Binding& binding, const std::shared_ptr<CRhinoUserInterfaceObject>& object) -> bool;

auto retire(CRhinoUserInterfaceObject& object) -> bool;

auto enter_value(Overlay& overlay, CRhinoDoc& document, Part part, std::optional<wchar_t> typed, scene::Clock::time_point now) -> bool;

auto end_entry(Overlay& overlay) -> void;

auto add_ui_object(scene::Scene& display, Overlays& overlays, rasm_rhino_handle list, const rasm_rhino_overlay& overlay, scene::Clock::time_point now)
    -> std::expected<rasm_rhino_handle, values::Rhino_error>;

}
