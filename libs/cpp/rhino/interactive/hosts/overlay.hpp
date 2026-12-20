#pragma once

#include <algorithm>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "rhino/interactive/gestures/monitors.hpp"
#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/hosts/attachments.h"
#include "rhino/interactive/hosts/interactions.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/lettering.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::hosts {

// --- [MODELS] --------------------------------------------------------------------------

struct Binding {
    ON_UUID owner;
    unsigned int document;
    unsigned int viewport;

    friend auto operator==(const Binding&, const Binding&) -> bool = default;
};

// --- [SERVICES] ------------------------------------------------------------------------

class Canvas final : public CRhinoUserInterfaceObject {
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

    auto enter(CRhinoDoc& document, Direction direction, scene::Clock::time_point now, FocusReason reason = FocusReason::Navigation) -> bool;

    auto redefined(Overlay& overlay, scene::Clock::time_point now) -> void;

    auto take_keyboard_focus(CRhinoDoc& document, CRhinoUserInterfaceObject::FocusReason reason) -> void { SetKeyboardFocus(&document, reason); }

    auto capture_mouse(CRhinoDoc& document) -> void { SetMouseCapture(&document); }

    auto release_keyboard_focus(CRhinoDoc& document) -> void { ReleaseKeyboardFocus(&document); }

private:
    struct Mouse_key {
        std::uint64_t revision;
        unsigned int viewport;
        unsigned int frame;
        ON_2fPoint at;
        ON_SHA1_Hash projection;

        auto operator==(const Mouse_key&) const -> bool = default;
    };

    struct Mouse_hit {
        Mouse_key key;
        std::optional<Pointer_hit> hit;
    };

    auto hit(const Overlay& owner, const CRhinoViewport& viewport, const Pointer_position& pointer, scene::Clock::time_point now) -> std::optional<Pointer_hit>;

    auto on_pointer(const CRhinoMouseEventArgs& mouse, auto work, std::invocable auto... built_in) -> void;

    auto scroll(const CRhinoMouseEventArgs& mouse, std::invocable auto built_in, std::invocable<NSEvent*, Scroll_phase> auto decode) -> void;

    auto on_key(Key_delivery delivery, unsigned int key, unsigned int flags, scene::Clock::time_point now) -> bool;

    std::weak_ptr<Overlay> overlay_;
    std::optional<Mouse_hit> last_hit_;
    Hover_state hovered_;
};

// --- [ENTRIES]

class Entry final : public CRhinoUserInterfaceTextBox, public values::Protected_region::Retire_node {
public:
    Entry(std::weak_ptr<Overlay> overlay, const Held_part& part, gestures::Hold held, scene::Field field) noexcept;
    Entry(Entry&&) = delete("an entry is a UI object Rhino holds at its address");
    auto operator=(Entry&&) -> Entry& = delete("an entry is a UI object Rhino holds at its address");
    ~Entry() override = default;

    auto Draw(CRhinoDisplayPipeline& pipeline) -> void override;

    auto IsMouseOver(const CRhinoMouseEventArgs& mouse) -> bool override;

    auto OnKeyDown(unsigned int key, unsigned int flags) -> bool override;

    auto OnKeyboardFocusChanged(bool focused) -> void override;

    auto OnTextChanged() -> void override;

    auto OnEditCanceled() -> void override;

    auto restyle(scene::Clock::time_point now) -> void;

    auto close(Overlay& overlay) -> void;

    auto target() const noexcept -> Part_reference { return target_; }

private:
    struct Reading {
        double value;
        ON_wString refusal{};
    };

    auto place(const ON_BoundingBox& bounds) -> void;

    auto refused_plate(CRhinoDisplayPipeline& pipeline, const Held_part& held, scene::Clock::time_point now) -> void;

    auto read() const -> std::expected<Reading, ON_wString>;

    auto refuse(ON_wString reason, scene::Clock::time_point now) -> void;

    auto accept(Overlay& overlay, scene::Clock::time_point now) -> void;

    auto step(double steps) -> void;

    Part_reference target_;
    gestures::Hold held_;
    std::shared_ptr<const scene::Rows> source_;
    scene::Field field_;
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

    auto detach(rhino_handle list, scene::Clock::time_point now) -> void;

    auto shows(const CRhinoViewport& viewport) const -> bool;

    auto lists() const {
        return std::views::indices(attached_ ? attached_->size() : 0U)
               | std::views::transform([attached = attached_](std::size_t index) -> const Attached& { return *(*attached)[index]; })
               | std::views::filter([](const Attached& held) { return held.list != nullptr; })
               | std::views::transform([](const Attached& held) { return held.list; });
    }

    auto list_of(rhino_handle list) const -> std::shared_ptr<scene::List>;

    auto navigated() const -> bool {
        return focus.and_then([this](const Part_reference& part) { return part_of(part); })
            .transform([](const Held_part& part) { return part.list->interaction.focused == part.index; })
            .value_or(false);
    }

    auto part_of(Part part) const -> std::optional<Held_part> { return Held_part::at(list_of(part.list), part.part); }

    auto part_of(const Part_reference& part) const -> std::optional<Held_part> {
        const auto list = list_of(part.at.list);
        return list ? part.index_in(*list).and_then([&](std::uint32_t index) { return Held_part::at(list, index); }) : std::nullopt;
    }

    auto focused() const -> std::optional<Part> {
        return focus.and_then([this](const Part_reference& target) { return part_of(target); }).transform(&Held_part::part);
    }

    auto has_secondary(const std::optional<Pointer_hit>& hit) const -> bool {
        return hit.and_then([this](const Pointer_hit& at) { return part_of(at.target); }).transform([](const Held_part& held) { return held.row().secondary.count != 0U; }).value_or(false);
    }

    auto fields(Part part, unsigned int viewport = 0U) const [[clang::lifetimebound]] {
        const auto held = part_of(part);
        const auto selected = [&] { return viewport_for(*this, focus_document).transform([](const CRhinoViewport& active) { return active.RuntimeSerialNumber(); }).value_or(binding.viewport); };
        const auto serial = viewport != 0U ? viewport : selected();
        const auto view = held.and_then([serial](const Held_part& row) { return row.list->evaluation(serial); });
        const auto labels = view ? std::span<const scene::Candidate>{view->candidates} : std::span<const scene::Candidate>{};
        const double scale = view ? 1.0 / view->dpi : 1.0;
        const auto visible = [part](const scene::Candidate& candidate) { return candidate.part == part.part && candidate.verdict == scene::Verdict::accepted; };
        return labels
               | std::views::filter(visible)
               | std::views::transform(&scene::Candidate::anchor)
               | std::views::transform(&scene::Anchor::fields)
               | std::views::join
               | std::views::filter([held](const scene::Field& field) { return !scene::is_locked(*held->rows, field.component); })
               | std::views::transform([unscaled = ON_Xform::DiagonalTransformation(scale, scale, 1.0)](scene::Field field) {
                     field.box = ON_BoundingBox{unscaled * field.box.m_min, unscaled * field.box.m_max};
                     return field;
                 });
    }

    auto field_for(Part part, std::uint32_t component, unsigned int viewport) const -> std::optional<scene::Field>;

    auto with_list(rhino_handle list, std::invocable<scene::List&> auto work) const -> void {
        const std::shared_ptr<scene::List> held = list_of(list);
        std::ranges::for_each(values::borrowed(held.get()), std::move(work));
    }

    std::weak_ptr<scene::Scene> display;
    std::weak_ptr<const Overlays> siblings;
    Binding binding;
    std::uint64_t layout_revision{};
    std::shared_ptr<Canvas> canvas;
    std::shared_ptr<Entry> entry;
    Gesture gesture;
    std::optional<Part_reference> focus;
    std::optional<Pointer_position> pointer;
    __weak NSEvent* _Nullable consumed_key{};
    scene::Clock::time_point last_at{};
    unsigned int focus_document{};

private:
    struct Attached {
        std::shared_ptr<scene::List> list;
        std::size_t count;
    };

    std::shared_ptr<const std::vector<std::shared_ptr<Attached>>> attached_{};
};

// --- [HOSTS]

class Attachment final : public scene::Host {
public:
    Attachment(rhino_handle list, std::shared_ptr<Overlay> overlay);
    ~Attachment() noexcept override;

    auto shows(const CRhinoViewport& viewport) const -> bool override;

    auto outputs(const CRhinoDisplayPipeline& pipeline) const -> bool override;

    auto overlaid() const noexcept -> bool override { return true; }

    auto redefined(scene::Clock::time_point now) -> void override;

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

auto enter_value(
    Overlay& overlay, CRhinoDoc& document, Part part, std::optional<wchar_t> typed, scene::Clock::time_point now, std::optional<scene::Field> offered = std::nullopt, unsigned int viewport = 0U)
    -> std::expected<void, values::Rhino_error>;

auto add_ui_object(scene::Scene& display, Overlays& overlays, rhino_handle list, const rhino_overlay& overlay, scene::Clock::time_point now) -> std::expected<rhino_handle, values::Rhino_error>;

}
