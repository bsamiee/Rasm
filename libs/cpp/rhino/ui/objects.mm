#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>
#import <Foundation/NSProcessInfo.h>
#include <boost/scope/scope_exit.hpp>
#include <boost/scope/scope_fail.hpp>

#include <algorithm>
#include <bit>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/display/lists.h"
#include "rhino/display/lists.hpp"
#include "rhino/display/state.hpp"
#include "rhino/input/drags.hpp"
#include "rhino/runtime/boundary.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/main_thread.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"
#include "rhino/ui/interactions.hpp"
#include "rhino/ui/state.hpp"
#include "rhino/ui/ui.h"

namespace rasm::rhino::ui {

// --- [SERVICES] ------------------------------------------------------------------------

// --- [OBJECTS]

template <typename Base>
Defined_user_interface_object<Base>::Defined_user_interface_object(std::weak_ptr<Overlay> overlay) noexcept
    : overlay_{std::move(overlay)} {}

template <typename Base>
auto Defined_user_interface_object<Base>::overlay() const -> std::shared_ptr<Overlay> {
    return overlay_.lock();
}

template <typename Base>
auto Defined_user_interface_object<Base>::Draw(CRhinoDisplayPipeline& pipeline) -> void {
    const display::Clock::time_point now = display::Clock::now();
    contain([&] {
        Base::Draw(pipeline);
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const std::shared_ptr<display::State> state = overlay == nullptr ? nullptr : overlay->display.lock();
        if (state == nullptr) {
            return;
        }
        overlay->last_at = now;
        const std::optional<ON_4iRect> port = port_of(pipeline);
        for (const Target& target : targets()) {
            if (const auto found = state->lists.find(target.list)) {
                display::draw(*found->get(), *state, pipeline, selection_of(target, port), now);
            }
        }
    });
}

template <typename Base>
auto Defined_user_interface_object<Base>::IsMouseOver(const CRhinoMouseEventArgs& mouse) -> bool {
    return contain(false, [&] {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const CRhinoDisplayPipeline* const pipeline = mouse.Pipeline();
        const std::optional<ON_4iRect> port = pipeline == nullptr ? std::nullopt : port_of(*pipeline);
        return overlay != nullptr && stage_of(overlay->gesture) != Stage::commanded && (Base::IsMouseOver(mouse) || locate_in(*overlay, mouse, targets(), port).has_value());
    });
}

template <typename Base>
auto Defined_user_interface_object<Base>::CameraDepth(const ON_Plane& camera) const -> double {
    const display::Clock::time_point now = display::Clock::now();
    return contain(ON_UNSET_VALUE, [&] {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        return std::ranges::fold_left(
            targets() | std::views::filter([&overlay](const Target& target) { return overlay != nullptr && !target.cell; }), Base::CameraDepth(camera), [&](double nearest, const Target& target) {
                const std::shared_ptr<display::List> list = overlay->list_of(target.list);
                double closest = ON_UNSET_VALUE;
                double farthest = ON_UNSET_VALUE;
                const bool measured = list != nullptr && camera.GetDistanceToBoundingBox(display::bounds_of(*list, std::nullopt, now), &closest, &farthest);
                return measured && (!ON_IsValid(nearest) || closest < nearest) ? closest : nearest;
            });
    });
}

template <typename Base>
auto Defined_user_interface_object<Base>::OnMouseEnter(const CRhinoMouseEventArgs& mouse) -> void {
    const display::Clock::time_point now = display::Clock::now();
    contain([&] {
        const Protected_region region;
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        if (overlay != nullptr) {
            overlay->last_at = now;
            const std::vector<Target> owned = targets();
            const CRhinoDisplayPipeline* const pipeline = mouse.Pipeline();
            const std::optional<ON_4iRect> port = pipeline == nullptr ? std::nullopt : port_of(*pipeline);
            hover_in(*overlay, *this, hovered_, owned, locate_in(*overlay, mouse, owned, port), now);
        }
        Base::OnMouseEnter(mouse);
    });
}

template <typename Base>
auto Defined_user_interface_object<Base>::OnMouseLeave(const CRhinoMouseEventArgs& mouse) -> void {
    const display::Clock::time_point now = display::Clock::now();
    contain([&] {
        const Protected_region region;
        Base::OnMouseLeave(mouse);
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        if (overlay != nullptr) {
            overlay->last_at = now;
            hover_in(*overlay, *this, hovered_, targets(), std::nullopt, now);
        }
    });
}

template <typename Base>
auto Defined_user_interface_object<Base>::enter(CRhinoDoc& document, bool forward, display::Clock::time_point now) -> bool {
    return contain(false, [&] {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        if (overlay == nullptr) {
            return false;
        }
        overlay->last_at = now;
        const std::optional<Part> entry = next_of(stops_of(*overlay, targets()), std::nullopt, forward);
        if (entry) {
            take_focus(*overlay, *this, *this, document, *entry, CRhinoUserInterfaceObject::FocusReason::Navigation, now);
        }
        return entry.has_value();
    });
}

template <typename Base>
auto Defined_user_interface_object<Base>::take_keyboard_focus(CRhinoDoc& document, CRhinoUserInterfaceObject::FocusReason reason) -> void {
    this->SetKeyboardFocus(&document, reason);
}

template <typename Base>
auto Defined_user_interface_object<Base>::capture_mouse(CRhinoDoc& document) -> void {
    this->SetMouseCapture(&document);
}

template <typename Base>
auto Defined_user_interface_object<Base>::release_keyboard_focus(CRhinoDoc& document) -> void {
    this->ReleaseKeyboardFocus(&document);
}

template <typename Base>
auto Defined_user_interface_object<Base>::OnMouseDown(const CRhinoMouseEventArgs& mouse) -> void {
    const display::Clock::time_point now = display::Clock::now();
    contain([&] {
        Base::OnMouseDown(mouse);
        const Protected_region region;
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        CRhinoDoc* const document = mouse.Document();
        const CRhinoViewport* const viewport = mouse.Viewport();
        if (overlay == nullptr || document == nullptr || viewport == nullptr) {
            return;
        }
        overlay->last_at = now;
        const CRhinoDisplayPipeline* const pipeline = mouse.Pipeline();
        const std::optional<ON_4iRect> port = pipeline == nullptr ? std::nullopt : port_of(*pipeline);
        handle_mouse_down(*overlay, *this, *this, *document, *viewport, mouse, locate_in(*overlay, mouse, targets(), port), now);
    });
}

template <typename Base>
auto Defined_user_interface_object<Base>::OnMouseMove(const CRhinoMouseEventArgs& mouse) -> void {
    const display::Clock::time_point now = display::Clock::now();
    contain([&] {
        Base::OnMouseMove(mouse);
        const Protected_region region;
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const CRhinoViewport* const viewport = mouse.Viewport();
        if (overlay == nullptr || viewport == nullptr) {
            return;
        }
        overlay->last_at = now;
        const CRhinoDisplayPipeline* const pipeline = mouse.Pipeline();
        const std::optional<ON_4iRect> port = pipeline == nullptr ? std::nullopt : port_of(*pipeline);
        if (handle_mouse_move(*overlay, *this, hovered_, targets(), *viewport, mouse, port, now)) {
            Base::OnMouseLeave(mouse);
            Base::OnMouseEnter(mouse);
        }
    });
}

template <typename Base>
auto Defined_user_interface_object<Base>::OnMouseUp(const CRhinoMouseEventArgs& mouse) -> void {
    const display::Clock::time_point now = display::Clock::now();
    contain([&] {
        Base::OnMouseUp(mouse);
        const Protected_region region;
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const CRhinoDoc* const document = mouse.Document();
        if (overlay == nullptr || document == nullptr) {
            return;
        }
        overlay->last_at = now;
        const CRhinoDisplayPipeline* const pipeline = mouse.Pipeline();
        const std::optional<ON_4iRect> port = pipeline == nullptr ? std::nullopt : port_of(*pipeline);
        handle_mouse_up(*overlay, *document, mouse, targets(), port, now);
    });
}

template <typename Base>
auto Defined_user_interface_object<Base>::OnMouseDoubleClick(const CRhinoMouseEventArgs& mouse) -> void {
    const display::Clock::time_point now = display::Clock::now();
    contain([&] {
        Base::OnMouseDoubleClick(mouse);
        const Protected_region region;
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        CRhinoDoc* const document = mouse.Document();
        if (overlay == nullptr || document == nullptr) {
            return;
        }
        overlay->last_at = now;
        const CRhinoDisplayPipeline* const pipeline = mouse.Pipeline();
        const std::optional<ON_4iRect> port = pipeline == nullptr ? std::nullopt : port_of(*pipeline);
        if (const std::optional<Part> hit = locate_in(*overlay, mouse, targets(), port)) {
            handle_double_click(overlay, *document, *hit, now);
        }
    });
}

template <typename Base>
auto Defined_user_interface_object<Base>::step(const CRhinoMouseEventArgs& mouse, double delta, bool precise, Scroll_phase phase, display::Clock::time_point now) -> void {
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    if (overlay == nullptr) {
        return;
    }
    overlay->last_at = now;
    const CRhinoDisplayPipeline* const pipeline = mouse.Pipeline();
    const std::optional<ON_4iRect> port = pipeline == nullptr ? std::nullopt : port_of(*pipeline);
    step_scroll(*overlay, mouse, port, delta, precise, phase, now);
}

template <typename Base>
auto Defined_user_interface_object<Base>::OnMouseWheel(const CRhinoMouseEventArgs& mouse, int delta) -> void {
    const display::Clock::time_point now = display::Clock::now();
    NSEvent* const event = NSApp.currentEvent;
    contain([&] {
        Base::OnMouseWheel(mouse, delta);
        const Protected_region region;
        if (event == nil || event.momentumPhase == NSEventPhaseNone) {
            step(mouse, std::clamp(delta, -1, 1), false, scroll_phase_of(event), now);
        }
    });
}

template <typename Base>
auto Defined_user_interface_object<Base>::OnTrackpadScroll(const CRhinoMouseEventArgs& mouse, float horizontal, float vertical) -> void {
    const display::Clock::time_point now = display::Clock::now();
    NSEvent* const event = NSApp.currentEvent;
    contain([&] {
        Base::OnTrackpadScroll(mouse, horizontal, vertical);
        const Protected_region region;
        if (event != nil && event.momentumPhase != NSEventPhaseNone) {
            return;
        }
        const bool wheel = event != nil && event.type == NSEventTypeScrollWheel;
        const bool precise = wheel && event.hasPreciseScrollingDeltas;
        step(mouse, precise ? event.scrollingDeltaY : wheel ? event.deltaY : static_cast<double>(vertical), precise, scroll_phase_of(event), now);
    });
}

template <typename Base>
auto Defined_user_interface_object<Base>::OnRunCommand(const CRhinoCommandContext& context, const CRhinoMouseEventArgs& mouse) -> CRhinoCommand::result {
    const display::Clock::time_point now = display::Clock::now();
    return contain(CRhinoCommand::failure, [&] {
        const Protected_region region;
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const std::shared_ptr<display::State> state = overlay == nullptr ? nullptr : overlay->display.lock();
        CRhinoDoc* const document = context.Document();
        if (overlay == nullptr || state == nullptr || document == nullptr) {
            return Base::OnRunCommand(context, mouse);
        }
        overlay->last_at = now;
        if (const std::optional<CRhinoCommand::result> handled = handle_run_command(*overlay, *state, *document, mouse, now)) {
            return *handled;
        }
        return Base::OnRunCommand(context, mouse);
    });
}

template <typename Base>
auto Defined_user_interface_object<Base>::OnKeyDown(unsigned int key, unsigned int flags) -> bool {
    const display::Clock::time_point now = display::Clock::now();
    NSEvent* const current = NSApp.currentEvent;
    return contain(false, [&] {
        if (Base::OnKeyDown(key, flags)) {
            return true;
        }
        const Protected_region region;
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(this->DocumentRuntimeSerialNumber());
        const std::optional<CRhinoMouseEventArgs> mouse = mouse_at();
        if (overlay == nullptr || document == nullptr || !mouse || current == nil) {
            return false;
        }
        overlay->last_at = now;
        return handle_key_down(*overlay, *this, *this, *document, targets(), *mouse, key, input::modifiers(), key_of(current), now);
    });
}

namespace {

auto focus_changed(Overlay& overlay, const CRhinoUserInterfaceObject& self, Focusable& focusable, CRhinoDoc& document, std::span<const Target> held, bool focused, display::Clock::time_point now)
    -> void {
    overlay.last_at = now;
    const std::optional<Part> inside = overlay.focus.and_then([&](const Focus& focus) {
        const bool owned = std::ranges::any_of(held, [&](const Target& target) {
            const std::shared_ptr<display::List> list = overlay.list_of(target.list);
            return list != nullptr && target.list == focus.part.list && owns(list->rows, target, focus.part.part);
        });
        return owned ? std::optional{focus.part} : std::nullopt;
    });
    const std::optional<Part> entry = focused && !inside ? next_of(stops_of(overlay, held), std::nullopt, (input::modifiers() & NSEventModifierFlagShift) == 0U) : std::nullopt;
    if (entry) {
        take_focus(overlay, self, focusable, document, *entry, CRhinoUserInterfaceObject::KeyboardFocusReason(), now);
        return;
    }
    if (!focused && inside) {
        overlay.focus.reset();
        if (const std::shared_ptr<display::List> list = overlay.list_of(inside->list)) {
            update_interaction(*list, now, [](display::Interaction& next) { next.focused.reset(); });
        }
    }
}

}

template <typename Base>
auto Defined_user_interface_object<Base>::OnKeyboardFocusChanged(bool focused) -> void {
    const display::Clock::time_point now = display::Clock::now();
    contain([&] {
        Base::OnKeyboardFocusChanged(focused);
        const Protected_region region;
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(this->DocumentRuntimeSerialNumber());
        this->SetReceivesTrackpadScrollEvents(focused);
        this->SetReceivesMouseWheelEvents(focused);
        if (overlay != nullptr && document != nullptr) {
            focus_changed(*overlay, *this, *this, *document, targets(), focused, now);
        }
    });
}

template <typename Base>
auto Defined_user_interface_object<Base>::AcceptsKeyboardFocus() const -> bool {
    return contain(false, [&] {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        return Base::AcceptsKeyboardFocus() || (overlay != nullptr && !stops_of(*overlay, targets()).empty());
    });
}

template class Defined_user_interface_object<CRhinoUserInterfaceObject>;

template class Defined_user_interface_object<CRhinoUserInterfaceLabel>;

namespace {

class Canvas final : public Defined_user_interface_object<CRhinoUserInterfaceObject> {
public:
    using Defined_user_interface_object::Defined_user_interface_object;

    auto IsMouseOver(const CRhinoMouseEventArgs& mouse) -> bool override {
        return contain(false, [&] {
            const std::shared_ptr<Overlay> overlay = this->overlay();
            return overlay != nullptr && !claims(*overlay, mouse) && Defined_user_interface_object::IsMouseOver(mouse);
        });
    }

    auto targets() const -> std::vector<Target> override {
        return contain(std::vector<Target>{}, [&] {
            const std::shared_ptr<Overlay> overlay = this->overlay();
            return overlay == nullptr ? std::vector<Target>{}
                                      : overlay->lists | std::views::transform([&overlay](rasm_rhino_handle handle) {
                                            const std::shared_ptr<display::List> list = overlay->list_of(handle);
                                            return Target{.list = handle, .parts = {.first = 0U, .count = list == nullptr ? 0U : static_cast<std::uint32_t>(list->rows.parts.size())}, .cell = false};
                                        }) | std::ranges::to<std::vector>();
        });
    }

    auto port_of(const CRhinoDisplayPipeline&) const -> std::optional<ON_4iRect> override { return std::nullopt; }
};

}

// --- [OVERLAYS]

Overlay::Overlay(std::weak_ptr<display::State> state, const Binding& bound, display::Clock::time_point now) noexcept
    : display{std::move(state)}, binding{bound}, last_at{now} {}

Overlay::~Overlay() noexcept {
    contain([this] {
        if (canvas != nullptr) {
            retire(*canvas);
        }
        if (typed != nullptr) {
            retire(*typed);
        }
    });
}

auto Overlay::attach(rasm_rhino_handle list) -> std::expected<void, Refusal> {
    bool created_canvas = false;
    if (canvas == nullptr) {
        std::shared_ptr<Canvas> made = std::make_shared<Canvas>(weak_from_this());
        if (!adopt(binding, made)) {
            return std::unexpected{Refusal::declined};
        }
        canvas = std::move(made);
        created_canvas = true;
    }
    lists.reserve(lists.size() + 1U);
    bool pushed = false;
    const auto rollback = boost::scope::make_scope_fail([&] {
        if (pushed) {
            lists.pop_back();
        }
        if (created_canvas && canvas != nullptr) {
            retire(*canvas);
            canvas.reset();
        }
    });
    lists.push_back(list);
    pushed = true;
    layout(*this);
    return {};
}

auto Overlay::detach(rasm_rhino_handle list, std::optional<display::Clock::time_point> now) -> void {
    const display::Clock::time_point timestamp = now.value_or(last_at);
    const bool concerned = gesture.visit(Overloaded{
        [](const std::monostate&) { return false; },
        [list](const Pressing& pressing) { return pressing.part.list == list; },
        [list](const Waiting& held) { return held.list == list; },
        [list](const Running& held) { return held.list == list; },
        [list](const Solving& held) { return held.list == list; },
        [list](const Stepping& held) { return held.list == list; },
    });
    if (concerned && stage_of(gesture) != Stage::commanded) {
        revert(*this, std::exchange(gesture, std::monostate{}), timestamp);
    }
    if (focus && focus->part.list == list) {
        focus.reset();
    }
    if (typed != nullptr && typed->target.list == list) {
        retire(*typed);
        Protected_region::end(std::exchange(typed, nullptr));
    }
    std::erase(lists, list);
    layout(*this);
}

auto Overlay::shows(const CRhinoViewport& viewport) const -> bool {
    return (binding.document == CRhinoDoc::NullRuntimeSerialNumber || binding.document == viewport.DocumentRuntimeSerialNumber())
           && (binding.viewport == 0U || binding.viewport == viewport.RuntimeSerialNumber());
}

auto Overlay::list_of(rasm_rhino_handle list) const -> std::shared_ptr<display::List> {
    const std::shared_ptr<display::State> state = display.lock();
    return state == nullptr ? nullptr : state->lists.find(list).transform([](const std::shared_ptr<display::List>& found) { return found; }).value_or(nullptr);
}

// --- [HOSTS]

Attachment::Attachment(rasm_rhino_handle list, std::shared_ptr<Overlay> overlay, display::Clock::time_point now, double uptime_seconds)
    : Host{list},
      overlay_{std::move(overlay)},
      gestures_{overlay_->list_of(list),
                overlay_->binding.document,
                [weak = std::weak_ptr{overlay_}, list](std::uint32_t part, CRhinoDoc& document) {
                    if (const std::shared_ptr<Overlay> held = weak.lock()) {
                        enter_value(held, document, Part{.list = list, .part = part}, held->last_at);
                    }
                },
                [weak = std::weak_ptr{overlay_}, list](input::Hold held, display::Clock::time_point at) {
                    const std::shared_ptr<Overlay> shown = weak.lock();
                    if (const std::optional<CRhinoMouseEventArgs> mouse = mouse_at(); shown != nullptr && mouse) {
                        shown->last_at = at;
                        run(*shown, *mouse, Waiting{.list = list, .action = Committing{.held = std::move(held)}}, at);
                    } else if (const std::shared_ptr<display::List> found = shown == nullptr ? nullptr : shown->list_of(list)) {
                        input::cancel(*found, std::move(held), at);
                    }
                },
                now,
                uptime_seconds} {}

Attachment::~Attachment() noexcept {
    contain([this] { overlay_->detach(list(), overlay_->last_at); });
}

auto Attachment::shows(const CRhinoViewport& viewport) const -> bool {
    return contain(false, [this, &viewport] { return overlay_->shows(viewport); });
}

auto Attachment::redefined() -> void {
    contain([this] {
        const std::shared_ptr<display::List> shown = overlay_->list_of(list());
        overlay_->focus = overlay_->focus.and_then(
            [&](const Focus& focus) { return focus.part.list != list() || (shown != nullptr && focus.part.part < shown->rows.parts.size()) ? std::optional{focus} : std::nullopt; });
        if (overlay_->typed != nullptr && overlay_->typed->target.list == list()
            && (shown == nullptr || overlay_->typed->target.part >= shown->rows.parts.size() || shown->rows.parts[overlay_->typed->target.part].step.count == 0U)) {
            retire(*overlay_->typed);
            Protected_region::end(std::exchange(overlay_->typed, nullptr));
        }
        layout(*overlay_);
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OBJECTS]

auto adopt(const Binding& binding, const std::shared_ptr<CRhinoUserInterfaceObject>& object) -> bool {
    object->BindToViewport(binding.viewport);
    CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(binding.document);
    return document != nullptr ? document->AddUserInterfaceObject(object, binding.owner) : binding.document == CRhinoDoc::NullRuntimeSerialNumber && object->RegisterForAllDocuments();
}

auto retire(CRhinoUserInterfaceObject& object) -> void {
    if (CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(object.DocumentRuntimeSerialNumber()); document != nullptr) {
        document->RemoveUserInterfaceObject(object.RuntimeSerialNumber());
    } else {
        object.UnregisterFromAllDocuments();
    }
}

namespace {

// --- [BINDINGS]

auto binding_of(const rasm_rhino_overlay& overlay) -> std::expected<Binding, Refusal> {
    const auto viewport = std::bit_cast<ON_UUID>(overlay.viewport);
    return build_from(
        [&overlay](unsigned int document, unsigned int bound) {
            return Binding{
                .owner = std::bit_cast<ON_UUID>(overlay.owner),
                .document = document,
                .viewport = bound,
            };
        },
        overlay.document == CRhinoDoc::NullRuntimeSerialNumber ? std::expected<unsigned int, Refusal>{CRhinoDoc::NullRuntimeSerialNumber}
                                                               : document_of(overlay.document).and_then([](const CRhinoDoc& document) -> std::expected<unsigned int, Refusal> {
                                                                     return require(!document.IsHeadless(), Refusal::unsupported).transform([&document] { return document.RuntimeSerialNumber(); });
                                                                 }),
        ON_UuidIsNil(viewport) ? std::expected<unsigned int, Refusal>{0U}
                               : present(CRhinoViewport::FromViewportId(viewport), Refusal::missing).transform([](const CRhinoViewport& found) { return found.RuntimeSerialNumber(); }));
}

auto attach_overlay(
    const std::shared_ptr<display::State>& state, std::vector<std::weak_ptr<Overlay>>& overlays, const Binding& binding, rasm_rhino_handle list, display::Clock::time_point now, double uptime_seconds)
    -> std::expected<rasm_rhino_handle, Refusal> {
    std::erase_if(overlays, [](const std::weak_ptr<Overlay>& held) { return held.expired(); });
    const auto found = std::ranges::find_if(overlays, [&binding](const std::weak_ptr<Overlay>& held) {
        const std::shared_ptr<Overlay> other = held.lock();
        return !ON_UuidIsNil(other->binding.owner) && other->binding == binding;
    });
    const bool created = found == overlays.end();
    if (created) {
        overlays.reserve(overlays.size() + 1U);
    }
    const std::shared_ptr<Overlay> shared = created ? std::make_shared<Overlay>(state, binding, now) : found->lock();
    shared->last_at = now;
    return shared->attach(list).and_then([&] -> std::expected<rasm_rhino_handle, Refusal> {
        auto cleanup = boost::scope::make_scope_exit([&] noexcept { contain([&] { shared->detach(list, now); }); }, true);
        return display::add_host(*state, [&](rasm_rhino_handle) { return std::make_unique<Attachment>(list, shared, now, uptime_seconds); }).transform([&](rasm_rhino_handle host) {
            if (created) {
                overlays.push_back(shared);
            }
            cleanup.set_active(false);
            return host;
        });
    });
}

auto add_ui_object(const rasm_rhino_session& session, rasm_rhino_handle list, const rasm_rhino_overlay& overlay, display::Clock::time_point now, double uptime_seconds)
    -> std::expected<rasm_rhino_handle, Refusal> {
    const std::shared_ptr<display::State>& state = session.display;
    return state->lists.find(list).and_then([&overlay](const std::shared_ptr<display::List>&) { return binding_of(overlay); }).and_then([&](const Binding& binding) {
        return attach_overlay(state, session.ui->overlays, binding, list, now, uptime_seconds);
    });
}

auto focus_ui_object(rasm_rhino_session& session, std::uint32_t document, display::Clock::time_point now) -> std::expected<void, Refusal> {
    const Protected_region region;
    return document_of(document).and_then([&session, now](CRhinoDoc& found) -> std::expected<void, Refusal> {
        const CRhinoView* const view = found.ActiveView();
        if (view == nullptr) {
            return std::unexpected{Refusal::missing};
        }
        const CRhinoViewport& viewport = view->ActiveViewport();
        ON_Xform screen;
        const std::optional<ON_2iPoint> middle = viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen) ? center_of(viewport) : std::nullopt;
        if (!middle) {
            return std::unexpected{Refusal::missing};
        }
        const ON_2dPoint center{static_cast<double>(middle->x), static_cast<double>(middle->y)};
        const auto distance = [&](const std::shared_ptr<Overlay>& overlay) {
            return std::ranges::fold_left(overlay->lists, ON_UNSET_POSITIVE_VALUE, [&](double nearest, rasm_rhino_handle handle) {
                const auto list = session.display->lists.find(handle);
                ON_BoundingBox box = list ? display::bounds_of(*list->get(), viewport, now) : ON_BoundingBox::EmptyBoundingBox;
                const bool placed = box.IsValid() && box.Transform(screen);
                return placed ? std::min(nearest, ON_2dPoint{box.Center()}.DistanceTo(center)) : nearest;
            });
        };
        auto candidates = session.ui->overlays
                          | std::views::transform([](const std::weak_ptr<Overlay>& held) { return held.lock(); })
                          | std::views::filter([&viewport](const std::shared_ptr<Overlay>& overlay) { return overlay != nullptr && overlay->shows(viewport); });
        const auto nearest = std::ranges::min_element(candidates, std::ranges::less{}, distance);
        return require(nearest != candidates.end(), Refusal::missing).and_then([&] -> std::expected<void, Refusal> {
            return require((*nearest)->canvas->enter(found, true, now) || enter_panels(**nearest, found, true, now), Refusal::declined);
        });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_ui_object_add(rasm_rhino_session* session, rasm_rhino_handle list, const rasm_rhino_overlay* overlay, rasm_rhino_handle* host) noexcept {
    const display::Clock::time_point now = display::Clock::now();
    const double uptime_seconds = NSProcessInfo.processInfo.systemUptime;
    return boundary(borrowed(host), [session, list, overlay, now, uptime_seconds] -> std::expected<rasm_rhino_handle, Refusal> {
        return build_from([list, now, uptime_seconds](rasm_rhino_session& active, const rasm_rhino_overlay& spec) { return add_ui_object(active, list, spec, now, uptime_seconds); },
                          present(session, Refusal::invalid),
                          present(overlay, Refusal::invalid))
            .and_then([](const std::expected<rasm_rhino_handle, Refusal>& result) { return result; });
    });
}

extern "C" rasm_rhino_status rasm_rhino_ui_object_focus(rasm_rhino_session* session, uint32_t document) noexcept {
    const display::Clock::time_point now = display::Clock::now();
    return boundary([session, document, now] -> std::expected<void, Refusal> {
        return present(session, Refusal::invalid).and_then([document, now](rasm_rhino_session& active) { return focus_ui_object(active, document, now); });
    });
}

}
