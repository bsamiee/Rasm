#pragma once

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "attachments.h"
#include "interactions.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"
#include "rhino/widgets/drawing/evaluations.hpp"
#include "rhino/widgets/drawing/lettering.hpp"
#include "rhino/widgets/drawing/model.hpp"
#include "rhino/widgets/interaction/monitors.hpp"
#include "rhino/widgets/interaction/solvers.hpp"
#include "rhino/widgets/lists.h"

namespace rhino::widgets::hosts {

// --- [TYPES] ---------------------------------------------------------------------------

struct Binding {
    ON_UUID owner;
    unsigned int document;
    unsigned int viewport;

    friend auto operator==(const Binding&, const Binding&) -> bool = default;

    auto shows(const CRhinoViewport& port) const -> bool;

    auto outputs(const CRhinoDisplayPipeline& pipeline) const -> bool;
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

    auto enter(CRhinoDoc& document, Direction direction, drawing::Clock::time_point now, FocusReason reason = FocusReason::Navigation) -> bool;

    auto redefined(Overlay& overlay, drawing::Clock::time_point now) -> void;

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
        std::array<float, 1> scale;

        auto operator==(const Mouse_key&) const -> bool = default;
    };

    struct Mouse_hit {
        Mouse_key key;
        std::optional<Pointer_hit> hit;
    };

    static auto key_of(const Overlay& owner, const CRhinoViewport& viewport, const Pointer_position& pointer) -> Mouse_key;

    auto hit(const Overlay& owner, const CRhinoViewport& viewport, const Pointer_position& pointer, drawing::Clock::time_point now) -> std::optional<Pointer_hit>;

    auto unpoint(Overlay& owner, drawing::Clock::time_point now, bool interrupt) -> void;

    auto on_pointer(const CRhinoMouseEventArgs& mouse, drawing::Clock::time_point now, bool continuing, auto work, std::invocable auto built_in) -> void;

    auto scroll(const CRhinoMouseEventArgs& mouse, NSEvent* _Nullable event, drawing::Clock::time_point now, std::invocable auto built_in, std::invocable<NSEvent*, Scroll_phase> auto decode) -> void;

    auto on_key(Key_delivery delivery, unsigned int key, unsigned int flags, drawing::Clock::time_point now) -> bool;

    std::weak_ptr<Overlay> overlay_;
    std::optional<Mouse_hit> last_hit_;
    Hover_state hovered_;
    __weak NSEvent* _Nullable consumed_key_{};
    bool refreshing_{};
};

class Entry final : public CRhinoUserInterfaceTextBox, public values::Protected_region::Retire_node {
public:
    Entry(std::weak_ptr<Overlay> overlay, const Held_part& part, interaction::Hold held, drawing::Field field, rhino_display_pointer port, const std::shared_ptr<Pointer_drag>& drag);
    Entry(Entry&&) = delete("an entry is a UI object Rhino holds at its address");
    auto operator=(Entry&&) -> Entry& = delete("an entry is a UI object Rhino holds at its address");
    ~Entry() override = default;

    auto Draw(CRhinoDisplayPipeline& pipeline) -> void override;

    auto IsMouseOver(const CRhinoMouseEventArgs& mouse) -> bool override;

    auto OnKeyDown(unsigned int key, unsigned int flags) -> bool override;

    auto OnKeyboardFocusChanged(bool focused) -> void override;

    auto OnTextChanged() -> void override;

    auto OnEditCanceled() -> void override;

    auto start(std::optional<wchar_t> typed, drawing::Clock::time_point now) -> void;

    auto refresh(Overlay& overlay, drawing::Clock::time_point now) -> void;

    auto close(Overlay& overlay, drawing::Clock::time_point now, bool keep = false) -> void;

    auto finish_pointer(Overlay& overlay, drawing::Clock::time_point now) -> void;

    auto authority() const noexcept -> std::shared_ptr<interaction::Authority> { return capture_; }

    auto target() const noexcept -> Part_reference { return target_; }

private:
    struct Reading {
        double value{};
        ON_wString refusal{};
    };

    struct Checkpoint {
        interaction::Edit_sample values;
        std::optional<interaction::Capture> magnet;
        std::optional<Accepted_pointer> pointer;
        rhino_display_pointer sampled;
        bool clamped;
        bool moved;
    };

    static auto checkpoint(const Pointer_drag& drag) -> Checkpoint;

    auto restore(Pointer_drag& drag, drawing::Clock::time_point now) -> void;

    auto notify_field(rhino_display_event_kind kind) const -> void;

    auto shown_in(const Overlay& owner, const CRhinoViewport& port) const -> std::optional<Held_part>;

    auto place(const Overlay& owner, const Held_part& held, drawing::Clock::time_point now) -> bool;

    auto read() const -> std::expected<Reading, ON_wString>;

    auto describe(double value) const -> Reading;

    auto sample(std::expected<Reading, ON_wString> input, drawing::Clock::time_point now) -> void;

    auto accept(Overlay& overlay, drawing::Clock::time_point now, bool confirm = true) -> bool;

    auto step(double steps, drawing::Clock::time_point now) -> void;

    auto advance(Overlay& owner, Part target, Direction direction, drawing::Clock::time_point now) -> bool;

    auto refusal() const noexcept -> const ON_wString& { return reading_ ? reading_->refusal : reading_.error(); }

    const Part_reference target_;
    interaction::Hold held_;
    std::weak_ptr<Pointer_drag> drag_;
    const std::shared_ptr<interaction::Authority> capture_;
    const std::shared_ptr<drawing::List> list_;
    const std::shared_ptr<const drawing::Rows> source_;
    drawing::Field field_;
    std::weak_ptr<Overlay> overlay_;
    std::expected<Reading, ON_wString> reading_;
    std::optional<interaction::Caption> refusal_caption_{};
    const rhino_display_pointer port_;
    std::optional<Checkpoint> checkpoint_;
    bool changed_{};
    bool sampling_{};
    bool reported_{};
    bool asked_{};
};

class Overlay : public std::enable_shared_from_this<Overlay> {
public:
    struct Attached {
        std::shared_ptr<drawing::List> list;
        std::vector<rhino_handle> hosts;
        std::unique_ptr<interaction::Gestures> gestures;
    };

    Overlay(std::weak_ptr<drawing::Scene> state, std::weak_ptr<const Overlays> shown, const Binding& bound, drawing::Clock::time_point now) noexcept;
    Overlay(Overlay&&) = delete("UI objects reach their overlay through a weak pointer");
    auto operator=(Overlay&&) -> Overlay& = delete("UI objects reach their overlay through a weak pointer");
    ~Overlay() noexcept;

    auto mount() -> std::expected<void, values::Rhino_error>;

    auto attach(const std::shared_ptr<drawing::List>& list, rhino_handle host) -> void;

    auto detach(rhino_handle list, rhino_handle host, drawing::Clock::time_point now) -> void;

    auto shows(const CRhinoViewport& viewport) const -> bool;

    auto lists() const {
        const auto snapshot = attached;
        const auto state = drawing::lock_scene(display);
        return std::views::indices(state && snapshot ? snapshot->size() : 0UZ) | std::views::transform([snapshot, state](std::size_t index) -> std::optional<std::shared_ptr<drawing::List>> {
            const auto& held = *(*snapshot)[index];
            const auto registered = [&](rhino_handle host) { return state->hosts.find(host).has_value(); };
            const auto current = [&](const std::shared_ptr<drawing::List>& list) { return list == held.list && std::ranges::any_of(held.hosts, registered); };
            return held.list && held.list->registration.active() && state->lists.find(held.list->handle).transform(current).value_or(false) ? std::optional{held.list} : std::nullopt;
        }) | std::views::join;
    }

    auto interrupt_scroll(rhino_handle list, std::uint64_t hold) const -> void;

    auto list_of(rhino_handle list) const -> std::shared_ptr<drawing::List>;

    auto navigated() const -> bool {
        return focus_viewport != 0U && canvas && canvas->HasKeyboardFocus() && std::ranges::any_of(focused_part(), [this](const Held_part& part) {
            const auto& interaction = part.list->interaction;
            return interaction.focused == part.index && (interaction.focus_viewport == 0U || interaction.focus_viewport == focus_viewport);
        });
    }

    auto idle_pointer() const -> std::optional<Pointer_position> { return stage_of(gesture) == Stage::idle && !entry && !navigated() ? pointer : std::nullopt; }

    auto part_of(Part part) const -> std::optional<Held_part> { return Held_part::at(list_of(part.list), part.part); }

    auto part_of(const Part_reference& part) const -> std::optional<Held_part> {
        const auto list = list_of(part.at.list);
        return list ? part.index_in(*list).and_then([&](std::uint32_t index) { return Held_part::at(list, index); }) : std::nullopt;
    }

    auto focused() const -> std::optional<Part> { return focused_part().transform(&Held_part::part); }

    auto blur(drawing::Clock::time_point now) -> void;

    auto has_secondary(const std::optional<Pointer_hit>& hit) const -> bool {
        return hit.and_then([this](const Pointer_hit& at) { return part_of(at.target); }).transform([](const Held_part& part) static { return part.row().secondary.count != 0U; }).value_or(false);
    }

    auto fields(Part part, unsigned int viewport = 0U) const -> std::vector<drawing::Field>;

    auto access_to(rhino_handle list) const -> std::optional<drawing::List_access> {
        return drawing::access_of(display, list).and_then([this](drawing::List_access held) {
            return attached && std::ranges::contains(*attached, held.list, &Attached::list) ? std::optional{std::move(held)} : std::nullopt;
        });
    }

    const std::weak_ptr<drawing::Scene> display;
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
    drawing::Clock::time_point last_at{};
    unsigned int focus_document{};
    unsigned int focus_viewport{};

private:
    auto focused_part() const -> std::optional<Held_part> {
        return focus.and_then([this](const Part_reference& part) { return part_of(part); });
    }
};

class Attachment final : public drawing::Host {
public:
    Attachment(const std::shared_ptr<drawing::List>& list, std::shared_ptr<Overlay> overlay, rhino_handle host);
    ~Attachment() noexcept override;

    auto shows(const CRhinoViewport& viewport) const -> bool override;

    auto attached(const CRhinoViewport& viewport) const -> bool override;

    auto outputs(const CRhinoDisplayPipeline& pipeline) const -> bool override;

    auto overlaid() const noexcept -> bool override { return true; }

    auto redefined(drawing::Clock::time_point now) -> void override;

private:
    std::shared_ptr<Overlay> overlay_;
    rhino_handle host_;
};

struct Overlays : std::enable_shared_from_this<Overlays> {
    auto typing() const -> bool {
        const auto editing = [](const std::shared_ptr<Overlay>& owner) static {
            const auto entry = owner ? owner->entry : nullptr;
            return entry && entry->authority()->active() && owner->part_of(entry->target()).has_value();
        };
        return std::ranges::any_of(overlays, editing, &std::weak_ptr<Overlay>::lock);
    }

    std::vector<std::weak_ptr<Overlay>> overlays;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto adopt(const Binding& binding, const std::shared_ptr<CRhinoUserInterfaceObject>& object) -> bool;

auto retire(CRhinoUserInterfaceObject& object) -> bool;

auto contains(const CRhinoViewport& viewport, ON_2fPoint device) -> bool;

auto enter_value(Overlay& overlay,
    const CRhinoDoc& document,
    Part part,
    std::optional<wchar_t> typed,
    drawing::Clock::time_point now,
    std::optional<drawing::Field> offered = std::nullopt,
    unsigned int viewport = 0U) -> std::expected<void, values::Rhino_error>;

auto add_ui_object(drawing::Scene& display, Overlays& overlays, rhino_handle list, const rhino_overlay& overlay, drawing::Clock::time_point now) -> std::expected<rhino_handle, values::Rhino_error>;

}
