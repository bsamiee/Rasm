#include "overlay.hpp"

#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstdint>
#include <cwctype>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <string_view>
#include <utility>

#include "attachments.h"
#include "attachments.hpp"
#include "interactions.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/identities.hpp"
#include "rhino/viewport/captures.hpp"
#include "rhino/viewport/displays.hpp"
#include "rhino/viewport/views.hpp"
#include "rhino/widgets/drawing/digests.hpp"
#include "rhino/widgets/drawing/evaluations.hpp"
#include "rhino/widgets/drawing/model.hpp"
#include "rhino/widgets/drawing/screens.hpp"
#include "rhino/widgets/interaction/monitors.hpp"
#include "rhino/widgets/interaction/solvers.hpp"
#include "rhino/widgets/interaction/transforms.hpp"

namespace rhino::widgets::hosts {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BINDINGS]

auto Binding::shows(const CRhinoViewport& port) const -> bool { return covers(document, port) && (viewport == 0U || viewport == port.RuntimeSerialNumber()); }

auto Binding::outputs(const CRhinoDisplayPipeline& pipeline) const -> bool {
    const auto port = viewport::active_viewport_of(pipeline);
    const auto model = values::borrowed(pipeline.GeometrySource()).transform([](const CRhinoDoc& doc) static { return doc.RuntimeSerialNumber(); }).or_else([&] {
        return port.transform(&CRhinoViewport::DocumentRuntimeSerialNumber);
    });
    const auto id = pipeline.VP().ViewportId();
    const auto bound = viewport::viewport_of(viewport);
    const auto matches = [&](const CRhinoViewport& target) {
        return model == target.DocumentRuntimeSerialNumber() && (port ? port->RuntimeSerialNumber() == target.RuntimeSerialNumber() : id == target.ViewportId());
    };
    return (document == CRhinoDoc::NullRuntimeSerialNumber || model == document) && (viewport == 0U || bound.transform(matches).value_or(false));
}

auto contains(const CRhinoViewport& viewport, ON_2fPoint device) -> bool {
    const ON_2dPoint point{device};
    const auto inside_detail = [&](const CRhinoDetailViewObject& object) {
        const auto* const page = object.ParentPageView();
        return page != nullptr && const_cast<CRhinoDetailViewObject&>(object).ScreenPointInBoundary(page->MainViewport(), {ON_Round(point.x), ON_Round(point.y)});
    };
    return point.IsValid() && values::borrowed(CRhinoDetailViewObject::FromViewport(&viewport)).transform(inside_detail).value_or(true);
}

auto adopt(const Binding& binding, const std::shared_ptr<CRhinoUserInterfaceObject>& object) -> bool {
    object->BindToViewport(binding.viewport);
    CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(binding.document);
    return document != nullptr ? document->AddUserInterfaceObject(object, binding.owner) : binding.document == CRhinoDoc::NullRuntimeSerialNumber && object->RegisterForAllDocuments();
}

auto retire(CRhinoUserInterfaceObject& object) -> bool {
    CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(object.DocumentRuntimeSerialNumber());
    return document != nullptr ? document->RemoveUserInterfaceObject(object.RuntimeSerialNumber()) : object.UnregisterFromAllDocuments();
}

// --- [CANVAS]

namespace {

auto show(CRhinoUserInterfaceObject& canvas, const Hover& hover) -> void {
    canvas.SetCursor(hover.cursor);
    canvas.SetTooltip(hover.tooltip.Array());
}

}

Canvas::Canvas(std::weak_ptr<Overlay> overlay) noexcept
    : overlay_{std::move(overlay)} {
    SetReceivesTrackpadScrollEvents(true);
    SetReceivesMouseWheelEvents(true);
    SetDisplayOrder(1);
}

auto Canvas::Draw(CRhinoDisplayPipeline& pipeline) -> void {
    const drawing::Clock::time_point now = drawing::Clock::now();
    values::contain([&] {
        const values::Protected_region region;
        const auto owner = overlay_.lock();
        const auto state = owner ? drawing::lock_scene(owner->display) : nullptr;
        const auto drawn = viewport::active_viewport_of(pipeline).and_then(
            [&](const CRhinoViewport& active) { return values::borrowed(state && !drawing::output_pass(pipeline) && owner->shows(active) ? &active : nullptr); });
        std::ranges::for_each(drawn, [&](const CRhinoViewport& port) {
            owner->last_at = now;
            const auto showing = [&](const std::shared_ptr<drawing::List>& list) { return !waits(*owner, *list, port); };
            std::ranges::for_each(
                owner->lists() | std::views::filter(showing), [&](const std::shared_ptr<drawing::List>& list) { drawing::List_access{.state = state, .list = list}.draw(pipeline, {}, now); });
            const auto changed = owner->idle_pointer().and_then(
                [&](const Pointer_position& pointer) { return !refreshing_ && pointer.viewport == port.RuntimeSerialNumber() ? std::optional{key_of(*owner, port, pointer)} : std::nullopt; });
            const bool lost_editor = owner->entry && !viewport::viewport_of(owner->entry->IsBoundToViewport());
            const bool stale_hit = changed && (!last_hit_ || last_hit_->key != *changed);
            const auto outdated = values::borrowed(!refreshing_ && (lost_editor || stale_hit) ? this : nullptr);
            std::ranges::for_each(outdated, [&](Canvas& stale) {
                stale.refreshing_ = true;
                values::post([weak = overlay_, now] {
                    const auto current = weak.lock();
                    const auto mounted = values::borrowed(current.get()).and_then([](const Overlay& overlay) static { return values::borrowed(overlay.canvas.get()); });
                    std::ranges::for_each(mounted, [&](Canvas& canvas) {
                        canvas.refreshing_ = false;
                        canvas.redefined(*current, std::max(now, current->last_at));
                    });
                });
            });
        });
    });
}

auto Canvas::key_of(const Overlay& owner, const CRhinoViewport& viewport, const Pointer_position& pointer) -> Mouse_key {
    const auto* const pipeline = viewport.DisplayPipeline();
    const auto& projection = pipeline != nullptr && viewport::active_viewport_of(*pipeline).transform(serial_of) == viewport.RuntimeSerialNumber() ? pipeline->VP() : viewport.VP();
    const auto digest = [&](std::uint64_t mixed, const std::shared_ptr<drawing::List>& list) {
        const auto evaluation = list->evaluation(pointer.viewport);
        const auto words = std::array<std::uint64_t, 8>{
            list->handle.index,
            list->handle.generation,
            list->defined,
            list->revision,
            waits(owner, *list, viewport),
            evaluation.transform(&drawing::Evaluation::revision).value_or(0U),
            evaluation.transform(&drawing::Evaluation::refreshes).value_or(0U),
            evaluation.and_then([](const drawing::Evaluation& value) static { return value.frame.transform(&drawing::Frame::serial); }).value_or(0U)
        };
        return std::ranges::fold_left(words, mixed, drawing::mixed);
    };
    return {
        .revision = std::ranges::fold_left(owner.lists(), std::uint64_t{}, digest),
        .viewport = pointer.viewport,
        .at = pointer.device,
        .projection = drawing::Digest::of(viewport.ViewportId(), projection),
        .scale = {pipeline != nullptr ? pipeline->DpiScale() : 1.0F}
    };
}

auto Canvas::hit(const Overlay& owner, const CRhinoViewport& viewport, const Pointer_position& pointer, drawing::Clock::time_point now) -> std::optional<Pointer_hit> {
    return drawing::current(last_hit_, key_of(owner, viewport, pointer), [&](const Mouse_key&) { return locate_in(owner, viewport, ON_2dPoint{pointer.device}, now); }).hit;
}

auto Canvas::clear_hover() -> void {
    hovered_ = {};
    show(*this, Hover{});
}

auto Canvas::redefined(Overlay& overlay, drawing::Clock::time_point now) -> void {
    const values::Protected_region region;
    const auto capture = overlay.gesture.authority();
    const auto editor = overlay.entry;
    std::ranges::for_each(values::borrowed(editor.get()), [&](Entry& entry) { entry.refresh(overlay, now); });
    abandon(overlay, now, capture && capture == overlay.gesture.authority() && !viewport_for(overlay, overlay.focus_document));
    const auto refreshed = [&](const Pointer_position& at) {
        const auto viewport = viewport::viewport_of(at.viewport);
        const auto repick = [&](const CRhinoViewport& shown) {
            approach(overlay, at, now);
            std::ranges::for_each(hover_in(overlay, hovered_, hit(overlay, shown, at, now), now), [this](const Hover& hover) { show(*this, hover); });
        };
        const auto shown = viewport.and_then([&](const CRhinoViewport& port) { return values::borrowed(overlay.shows(port) && contains(port, at.device) ? &port : nullptr); });
        shown ? repick(*shown) : unpoint(overlay, now, false);
    };
    std::ranges::for_each(overlay.idle_pointer(), refreshed);
}

auto Canvas::IsMouseOver(const CRhinoMouseEventArgs& mouse) -> bool {
    const drawing::Clock::time_point now = drawing::Clock::now();
    return values::contain(false, [&] {
        const values::Protected_region region;
        const std::shared_ptr<Overlay> owner = overlay_.lock();
        const CRhinoViewport* const viewport = mouse.Viewport();
        const auto check = [&](Overlay& shown) {
            const auto pointer = Pointer_position::of(*viewport, mouse);
            const auto admit = [&] {
                const auto idle = values::borrowed(stage_of(shown.gesture) == Stage::idle && is_primary(mouse) ? &shown : nullptr);
                std::ranges::for_each(idle, [&](Overlay& ready) { approach(ready, pointer, now); });
                const auto picked = hit(shown, *viewport, pointer, now);
                return is_primary(mouse) ? picked.has_value() || CRhinoUserInterfaceObject::IsMouseOver(mouse)
                                         : mouse.MouseButton() == CRhinoMouseCallback::right_mouse_button && shown.has_secondary(picked);
            };
            return contains(*viewport, pointer.device) && admit();
        };
        return owner != nullptr && stage_of(owner->gesture) != Stage::commanded && ((HasMouseCapture() && is_primary(mouse)) || (viewport != nullptr && owner->shows(*viewport) && check(*owner)));
    });
}

auto Canvas::CameraDepth(const ON_Plane& camera) const -> double {
    const drawing::Clock::time_point now = drawing::Clock::now();
    return values::contain(ON_UNSET_VALUE, [&] {
        const std::shared_ptr<Overlay> owner = overlay_.lock();
        const auto depth = [&](const Overlay& shown) {
            return std::ranges::fold_left(shown.lists(), CRhinoUserInterfaceObject::CameraDepth(camera), [&](double nearest, const std::shared_ptr<drawing::List>& list) {
                double closest = ON_UNSET_VALUE;
                double farthest = ON_UNSET_VALUE;
                const bool measured = camera.GetDistanceToBoundingBox(drawing::bounds_of(*list, std::nullopt, now), &closest, &farthest);
                return measured && (!ON_IsValid(nearest) || closest < nearest) ? closest : nearest;
            });
        };
        return owner == nullptr ? CRhinoUserInterfaceObject::CameraDepth(camera) : depth(*owner);
    });
}

// --- [POINTERS]

namespace {

auto navigating(Overlay& overlay) -> std::optional<Overlay&> { return values::borrowed(!overlay.entry && overlay.navigated() ? &overlay : nullptr); }

auto point_in(const Overlay& owner, const CRhinoViewport& viewport, std::optional<ON_2dPoint> at, std::optional<double> dpi = {}) -> void {
    const auto sampled = interaction::pointer_contact(viewport, std::nullopt, at, dpi);
    const auto observed = [](const std::shared_ptr<drawing::List>& list) static { return magic_enum::enum_flags_test(list->rows->presence, rhino_presence_flags_observe); };
    const auto report = [&](const std::shared_ptr<drawing::List>& list) {
        const auto part = list->interaction.hover_viewport == viewport.RuntimeSerialNumber() ? list->interaction.hovered : std::nullopt;
        const auto id = part.transform([&](std::uint32_t index) { return list->rows->parts[index].id; }).value_or(0U);
        auto event = interaction::Event::in(rhino_display_event_kind_hovered, viewport);
        event.contact = rhino_display_contact{
            .hold = 0U,
            .initiating_part = id,
            .editing_part = id,
            .captured_definition = list->defined,
            .definition = list->defined,
            .origin = sampled,
            .sampled = sampled,
            .part = part.value_or(std::numeric_limits<std::uint32_t>::max()),
            .reserved = 0U
        };
        interaction::notify(*list, event);
    };
    std::ranges::for_each(owner.lists() | std::views::filter(observed), report);
}

}

auto Canvas::unpoint(Overlay& owner, drawing::Clock::time_point now, bool interrupt) -> void {
    owner.last_at = now;
    const auto previous = std::exchange(owner.pointer, std::nullopt);
    last_hit_.reset();
    const auto capture = interrupt ? owner.gesture.authority() : nullptr;
    const auto editor = owner.entry;
    const auto interrupted = values::borrowed(capture && editor && editor->authority() == capture ? editor.get() : nullptr);
    std::ranges::for_each(interrupted, [&](Entry& entry) { entry.close(owner, now); });
    abandon(owner, now, capture && capture == owner.gesture.authority());
    std::ranges::for_each(hover_in(owner, hovered_, std::nullopt, now), [this](const Hover& hover) { show(*this, hover); });
    const auto left = owner.pointer || owner.gesture.authority() ? std::nullopt : previous.and_then([](const Pointer_position& pointer) static { return viewport::viewport_of(pointer.viewport); });
    std::ranges::for_each(left, [&](const CRhinoViewport& port) { point_in(owner, port, std::nullopt); });
}

auto Canvas::on_pointer(const CRhinoMouseEventArgs& mouse, drawing::Clock::time_point now, bool continuing, auto work, std::invocable auto built_in) -> void {
    values::contain([&] {
        const values::Protected_region region;
        std::invoke(std::move(built_in));
        const auto owner = overlay_.lock();
        std::ranges::for_each(values::borrowed(owner.get()), [&](Overlay& overlay) {
            const bool captured = continuing && (overlay.gesture.held<Pressing>() || overlay.gesture.held<Solving>());
            const auto port = values::borrowed(mouse.Viewport());
            const auto pointer = port.transform([&](const CRhinoViewport& viewport) { return Pointer_position::of(viewport, mouse); });
            const bool shown = pointer && overlay.shows(*port) && contains(*port, pointer->device);
            const auto deliver = [&](const CRhinoViewport& viewport, const Pointer_position& at) {
                const auto pick = [&] { return shown ? hit(overlay, viewport, at, now) : std::nullopt; };
                overlay.last_at = now;
                const auto previous = std::exchange(overlay.pointer, shown ? std::optional{at} : std::nullopt);
                const auto departed = stage_of(overlay.gesture) == Stage::idle && overlay.navigated_at != at ? navigating(overlay) : std::nullopt;
                std::ranges::for_each(departed, [now](Overlay& left) { left.blur(now); });
                std::invoke(std::move(work), overlay, viewport, at, now, pick);
                const auto moved = shown && previous != at && overlay.pointer == at && stage_of(overlay.gesture) == Stage::idle ? viewport::viewport_of(at.viewport) : std::nullopt;
                std::ranges::for_each(moved, [&](const CRhinoViewport& entered) { point_in(overlay, entered, ON_2dPoint{at.device}, static_cast<double>(mouse.DpiScale())); });
            };
            pointer && (shown || captured) ? deliver(*port, *pointer) : unpoint(overlay, now, stage_of(overlay.gesture) == Stage::held);
        });
    });
}

auto Canvas::OnMouseEnter(const CRhinoMouseEventArgs& mouse) -> void {
    on_pointer(
        mouse,
        drawing::Clock::now(),
        false,
        [&](Overlay& overlay, const CRhinoViewport&, const Pointer_position&, drawing::Clock::time_point now, auto pick) {
            std::ranges::for_each(hover_in(overlay, hovered_, pick(), now), [this](const Hover& hover) { show(*this, hover); });
            CRhinoUserInterfaceObject::OnMouseEnter(mouse);
        },
        [] static {});
}

auto Canvas::OnMouseLeave(const CRhinoMouseEventArgs& mouse) -> void {
    const drawing::Clock::time_point now = drawing::Clock::now();
    values::contain([&] {
        const values::Protected_region region;
        CRhinoUserInterfaceObject::OnMouseLeave(mouse);
        const auto owner = overlay_.lock();
        const auto leaving = values::borrowed(mouse.Viewport()).transform([](const CRhinoViewport& viewport) { return viewport.RuntimeSerialNumber(); });
        const auto exited =
            values::borrowed(owner.get()).and_then([&](Overlay& shown) { return values::borrowed(!leaving || !shown.pointer || shown.pointer->viewport == *leaving ? &shown : nullptr); });
        std::ranges::for_each(exited, [&](Overlay& shown) { unpoint(shown, now, !HasMouseCapture() && (shown.gesture.held<Pressing>() || shown.gesture.held<Solving>())); });
    });
}

auto Canvas::OnMouseDown(const CRhinoMouseEventArgs& mouse) -> void {
    on_pointer(
        mouse,
        drawing::Clock::now(),
        false,
        [&](Overlay& overlay, const CRhinoViewport& viewport, const Pointer_position& pointer, drawing::Clock::time_point now, auto pick) {
            std::ranges::for_each(navigating(overlay), [now](Overlay& left) { left.blur(now); });
            std::ranges::for_each(values::borrowed(mouse.Document()), [&](CRhinoDoc& document) { handle_mouse_down(overlay, document, viewport, mouse, pointer, pick(), now); });
        },
        [&] { CRhinoUserInterfaceObject::OnMouseDown(mouse); });
}

auto Canvas::OnMouseMove(const CRhinoMouseEventArgs& mouse) -> void {
    on_pointer(
        mouse,
        drawing::Clock::now(),
        true,
        [&](Overlay& overlay, const CRhinoViewport&, const Pointer_position& pointer, drawing::Clock::time_point now, auto pick) {
            const auto editor = overlay.entry;
            const bool solving = overlay.gesture.held<Solving>().has_value();
            const auto changed = editor && solving ? std::nullopt : handle_mouse_move(overlay, hovered_, mouse, pointer, solving ? std::nullopt : pick(), now);
            std::ranges::for_each(changed, [&](const Hover& hover) {
                show(*this, hover);
                CRhinoUserInterfaceObject::OnMouseLeave(mouse);
                CRhinoUserInterfaceObject::OnMouseEnter(mouse);
            });
        },
        [&] { CRhinoUserInterfaceObject::OnMouseMove(mouse); });
}

auto Canvas::OnMouseUp(const CRhinoMouseEventArgs& mouse) -> void {
    on_pointer(
        mouse,
        drawing::Clock::now(),
        true,
        [&](Overlay& overlay, const CRhinoViewport&, const Pointer_position& pointer, drawing::Clock::time_point now, auto pick) {
            const auto capture = overlay.gesture.authority();
            const auto editor = overlay.entry;
            const auto finishing = values::borrowed(capture && editor && editor->authority() == capture && is_primary(mouse) ? editor.get() : nullptr);
            std::ranges::for_each(finishing, [&](Entry& entry) { entry.finish_pointer(overlay, now); });
            const auto retained = values::borrowed(capture == overlay.gesture.authority() ? &overlay : nullptr);
            std::ranges::for_each(retained, [&](Overlay& held) { handle_mouse_up(held, mouse, pointer, pick(), now); });
            const auto changed = hover_in(overlay, hovered_, pick(), now);
            show(*this, changed.or_else([this] { return hovered_.appearance; }).value_or(Hover{.cursor = nil, .tooltip = {}}));
        },
        [&] { CRhinoUserInterfaceObject::OnMouseUp(mouse); });
}

auto Canvas::OnMouseDoubleClick(const CRhinoMouseEventArgs& mouse) -> void {
    on_pointer(
        mouse,
        drawing::Clock::now(),
        false,
        [&](Overlay& overlay, const CRhinoViewport&, const Pointer_position&, drawing::Clock::time_point now, auto pick) {
            std::ranges::for_each(pick(), [&](const Pointer_hit& hit) { return handle_double_click(overlay, mouse, hit.part(), now); });
            last_hit_.reset();
        },
        [&] { CRhinoUserInterfaceObject::OnMouseDoubleClick(mouse); });
}

auto Canvas::scroll(const CRhinoMouseEventArgs& mouse, NSEvent* _Nullable event, drawing::Clock::time_point now, std::invocable auto built_in, std::invocable<NSEvent*, Scroll_phase> auto decode)
    -> void {
    values::contain([&] {
        const values::Protected_region region;
        const auto phase = scroll_phase_of(event);
        std::invoke(std::move(built_in));
        std::ranges::for_each(phase, [&](Scroll_phase reached) {
            const auto scroll = std::invoke(std::move(decode), event, reached);
            on_pointer(
                mouse,
                now,
                false,
                [&](Overlay& shown, const CRhinoViewport&, const Pointer_position&, drawing::Clock::time_point at, auto pick) {
                    std::ranges::for_each(navigating(shown), [at](Overlay& left) { left.blur(at); });
                    step_scroll(shown, mouse, pick().transform(&Pointer_hit::part), scroll, at);
                },
                [] static {});
        });
    });
}

auto Canvas::OnMouseWheel(const CRhinoMouseEventArgs& mouse, int delta) -> void {
    scroll(
        mouse,
        NSApp.currentEvent,
        drawing::Clock::now(),
        [&] { CRhinoUserInterfaceObject::OnMouseWheel(mouse, delta); },
        [delta](NSEvent* event, Scroll_phase phase) {
            const double distance = event.type == NSEventTypeScrollWheel ? event.deltaY : static_cast<double>((delta > 0) - (delta < 0));
            return Scroll{.distance = distance, .precise = false, .phase = phase};
        });
}

auto Canvas::OnTrackpadScroll(const CRhinoMouseEventArgs& mouse, float horizontal, float vertical) -> void {
    scroll(
        mouse,
        NSApp.currentEvent,
        drawing::Clock::now(),
        [&] { CRhinoUserInterfaceObject::OnTrackpadScroll(mouse, horizontal, vertical); },
        [vertical](NSEvent* event, Scroll_phase phase) {
            const bool wheel = event != nil && event.type == NSEventTypeScrollWheel;
            const bool precise = wheel && event.hasPreciseScrollingDeltas;
            return Scroll{.distance = precise ? event.scrollingDeltaY : wheel ? event.deltaY : static_cast<double>(vertical), .precise = precise, .phase = phase};
        });
}

auto Canvas::OnRunCommand(const CRhinoCommandContext& context, const CRhinoMouseEventArgs& mouse) -> CRhinoCommand::result {
    const drawing::Clock::time_point now = drawing::Clock::now();
    return values::contain(CRhinoCommand::failure, [&] {
        const values::Protected_region region;
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const auto state = overlay ? drawing::lock_scene(overlay->display) : nullptr;
        CRhinoDoc* const document = context.Document();
        const auto run_in = [&] {
            overlay->last_at = now;
            return handle_run_command(*overlay, *state, *document, mouse, now);
        };
        const auto handled = overlay != nullptr && state != nullptr && document != nullptr ? run_in() : std::nullopt;
        return handled ? *handled : CRhinoUserInterfaceObject::OnRunCommand(context, mouse);
    });
}

// --- [KEYBOARD]

namespace {

auto type_in(Overlay& overlay, CRhinoDoc& document, Part target, unsigned int viewport, wchar_t key, drawing::Clock::time_point now) -> bool {
    const auto accelerate = [&] {
        auto fields = overlay.fields(target, viewport);
        const auto at = std::ranges::find(fields, std::towupper(static_cast<wint_t>(key)), &drawing::Field::accelerator);
        return at != fields.end() && enter_value(overlay, document, target, std::nullopt, now, *at, viewport).has_value();
    };
    const bool numeric = std::iswdigit(static_cast<wint_t>(key)) != 0 || std::wstring_view{L"-+.(="}.contains(key);
    return numeric ? enter_value(overlay, document, target, key, now, std::nullopt, viewport).has_value() : accelerate();
}

auto active_focus() noexcept -> std::weak_ptr<Overlay>& {
    [[clang::no_destroy]] static std::weak_ptr<Overlay> current;
    return current;
}

auto record_focus(Overlay& overlay) -> void {
    active_focus() = overlay.weak_from_this();
    const auto serial = overlay.entry ? overlay.entry->DocumentRuntimeSerialNumber() : overlay.focus ? overlay.focus_document : overlay.binding.document;
    overlay.focus_document = serial != CRhinoDoc::NullRuntimeSerialNumber ? serial : CRhinoDoc::ModelessUserInterfaceDocSerialNumber();
    const auto viewport = [&] { return viewport_for(overlay, overlay.focus_document).transform(serial_of).value_or(0U); };
    overlay.focus_viewport = overlay.entry ? overlay.entry->IsBoundToViewport() : overlay.focus_viewport != 0U ? overlay.focus_viewport : viewport();
}

}

auto Canvas::OnCharacter(unsigned int character, unsigned int flags) -> bool { return on_key(Key_delivery::character, character, flags, drawing::Clock::now()); }

auto Canvas::OnKeyDown(unsigned int key, unsigned int flags) -> bool { return on_key(Key_delivery::key_down, key, flags, drawing::Clock::now()); }

auto Canvas::on_key(Key_delivery delivery, unsigned int key, unsigned int flags, drawing::Clock::time_point now) -> bool {
    return values::contain(false, [&] {
        const values::Protected_region region;
        const bool handled = delivery == Key_delivery::character ? CRhinoUserInterfaceObject::OnCharacter(key, flags) : CRhinoUserInterfaceObject::OnKeyDown(key, flags);
        const auto owner = overlay_.lock();
        const auto dispatch = [&](Overlay& shown) {
            const Key_stroke stroke = key_stroke_of(delivery, key, flags, NSApp.currentEvent);
            const auto deliver = [&](const CRhinoMouseEventArgs& mouse) {
                auto* const document = mouse.Document();
                const auto stage = stage_of(shown.gesture);
                const auto typed = [&](wchar_t character) {
                    const auto* const viewport = mouse.Viewport();
                    const auto target = stage == Stage::held ? held_of(shown.gesture) : shown.focused().or_else([&] {
                        return shown.pointer.and_then([&](const Pointer_position& pointer) {
                            return viewport != nullptr && pointer.viewport == viewport->RuntimeSerialNumber() && shown.shows(*viewport) && contains(*viewport, pointer.device)
                                       ? hit(shown, *viewport, pointer, now).transform(&Pointer_hit::part)
                                       : std::nullopt;
                        });
                    });
                    return viewport != nullptr && target && type_in(shown, *document, *target, viewport->RuntimeSerialNumber(), character, now);
                };
                shown.last_at = now;
                const bool blocked = document == nullptr || stage == Stage::commanded || (stage == Stage::idle && (document->InGet() != nullptr || document->InCommand() > 0));
                return !blocked && ((stroke.navigation && handle_key(shown, *document, mouse, *stroke.navigation, now)) || (stroke.typed && typed(*stroke.typed)));
            };
            const bool used = (stroke.event != nil && consumed_key_ == stroke.event) || mouse_at(shown, shown.focus_document).transform(deliver).value_or(false);
            consumed_key_ = used ? stroke.event : nil;
            return used;
        };
        return handled || (owner && !owner->entry && dispatch(*owner));
    });
}

auto Overlay::blur(drawing::Clock::time_point now) -> void {
    opener.reset();
    navigated_at.reset();
    const auto previous = std::exchange(focus_viewport, 0U);
    const auto left = std::exchange(focus, std::nullopt).and_then([this](const Part_reference& part) { return access_to(part.at.list); }).and_then([previous](drawing::List_access held) {
        return held.list->interaction.focus_viewport == previous ? std::optional{std::move(held)} : std::nullopt;
    });
    std::ranges::for_each(left, [now](const drawing::List_access& held) {
        interaction::interact(*held.list, now, [](drawing::Interaction& next) static {
            next.focused.reset();
            next.focus_viewport = 0U;
        });
    });
}

auto Canvas::enter(CRhinoDoc& document, Direction direction, drawing::Clock::time_point now, FocusReason reason) -> bool {
    return values::contain(false, [&] {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const auto entry = values::borrowed(overlay.get()).and_then([&](const Overlay& shown) {
            return viewport_for(shown, document.RuntimeSerialNumber()).and_then([&](const CRhinoViewport& port) {
                return next_of(stops_of(shown, port), std::nullopt, direction).transform([&](Part part) { return std::pair{part, port.RuntimeSerialNumber()}; });
            });
        });
        std::ranges::for_each(entry, [&](const auto& target) {
            const auto [part, serial] = target;
            overlay->last_at = now;
            take_focus(*overlay, document, part, reason, now, serial);
        });
        return entry.has_value();
    });
}

auto Canvas::OnKeyboardFocusChanged(bool focused) -> void {
    const auto now = drawing::Clock::now();
    values::contain([&] {
        const values::Protected_region region;
        CRhinoUserInterfaceObject::OnKeyboardFocusChanged(focused);
        const auto owner = overlay_.lock();
        std::ranges::for_each(values::borrowed(owner.get()), [&](Overlay& overlay) {
            overlay.last_at = now;
            const auto gain = [&] {
                record_focus(overlay);
                return values::require(!overlay.focused(), values::Rhino_error::declined).and_then([&] { return values::document_of(overlay.focus_document); }).and_then([&](CRhinoDoc& target) {
                    const Direction direction = (interaction::modifiers() & NSEventModifierFlagShift) == 0U ? Direction::forward : Direction::backward;
                    return values::require(enter(target, direction, now, KeyboardFocusReason()), values::Rhino_error::declined);
                });
            };
            const auto lose = [&] {
                return values::require(!overlay.entry, values::Rhino_error::declined).transform([&] {
                    const auto capture = !HasMouseCapture() && stage_of(overlay.gesture) == Stage::held ? overlay.gesture.authority() : nullptr;
                    overlay.blur(now);
                    abandon(overlay, now, capture && capture == overlay.gesture.authority());
                });
            };
            return focused ? gain() : lose();
        });
    });
}

auto Entry::OnKeyboardFocusChanged(bool focused) -> void {
    const auto now = drawing::Clock::now();
    values::contain([&] {
        const values::Protected_region region;
        CRhinoUserInterfaceTextBox::OnKeyboardFocusChanged(focused);
        const auto owner = overlay_.lock();
        const auto current = values::borrowed(owner.get()).and_then([this](Overlay& overlay) { return values::borrowed(overlay.entry.get() == this ? &overlay : nullptr); });
        std::ranges::for_each(current, [&](Overlay& overlay) {
            const auto lose = [&] { changed_ ? static_cast<void>(accept(overlay, now, false)) : close(overlay, now); };
            focused ? record_focus(overlay) : lose();
        });
    });
}

auto Canvas::AcceptsKeyboardFocus() const -> bool {
    return values::contain(false, [&] {
        const values::Protected_region region;
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const auto ready = [&] {
            return overlay && viewport_for(*overlay, overlay->focus_document).transform([&](const CRhinoViewport& viewport) { return !stops_of(*overlay, viewport).empty(); }).value_or(false);
        };
        return CRhinoUserInterfaceObject::AcceptsKeyboardFocus() || ready();
    });
}

auto focused_input(unsigned int document) -> std::optional<Focused_input> {
    const auto owner = active_focus().lock();
    const bool entering = owner && owner->entry && owner->entry->HasKeyboardFocus();
    const bool focused = entering || (owner && owner->canvas && owner->canvas->HasKeyboardFocus());
    const bool same = focused && owner->focus_document == document;
    return focused ? std::optional{Focused_input{.focused = same, .entering = same && entering}} : std::nullopt;
}

// --- [OVERLAYS]

namespace {

auto unobstructed(const drawing::Scene& scene, const CRhinoViewport& viewport) -> bool {
    return std::ranges::none_of(scene.hosts.entries() | std::views::values, [&](const auto& host) { return host->excludes(viewport); });
}

}

Overlay::Overlay(std::weak_ptr<drawing::Scene> state, std::weak_ptr<const Overlays> shown, const Binding& bound, drawing::Clock::time_point now) noexcept
    : display{std::move(state)}, siblings{std::move(shown)}, binding{bound}, last_at{now} {}

Overlay::~Overlay() noexcept {
    const values::Protected_region region;
    const auto ended = std::exchange(canvas, nullptr);
    values::Protected_region::end(ended);
    values::contain([this] { std::ranges::for_each(values::borrowed(entry.get()), [this](Entry& current) { current.close(*this, last_at); }); });
    values::contain([this] { abandon(*this, last_at); });
    values::contain([&] { std::ranges::for_each(values::borrowed(ended.get()), retire); });
}

auto Overlay::mount() -> std::expected<void, values::Rhino_error> {
    const auto install = [&] {
        auto next = std::make_shared<Canvas>(weak_from_this());
        return values::require(adopt(binding, next), values::Rhino_error::declined).transform([&] { canvas = std::move(next); });
    };
    return canvas ? std::expected<void, values::Rhino_error>{} : install();
}

auto Overlay::attach(const std::shared_ptr<drawing::List>& list, rhino_handle host) -> void {
    const auto existing = [&] {
        const auto found = std::ranges::find(*attached, list, &Attached::list);
        return values::borrowed(found == attached->end() ? nullptr : found->get());
    };
    const auto insert = [&] {
        auto entries = attached ? std::make_shared<std::vector<std::shared_ptr<Attached>>>(*attached) : std::make_shared<std::vector<std::shared_ptr<Attached>>>();
        std::erase_if(*entries, [](const std::shared_ptr<Attached>& held) static { return held->list == nullptr; });
        const auto weak = weak_from_this();
        const auto target = list->handle;
        auto monitor = std::make_unique<interaction::Gestures>(
            list,
            [weak, target](const CRhinoViewport& port) {
                const auto owner = weak.lock();
                return owner && owner->shows(port) && owner->list_of(target);
            },
            [weak, target](std::uint32_t part, const CRhinoMouseEventArgs& mouse, drawing::Clock::time_point at) {
                const auto owner = weak.lock();
                const auto* const port = mouse.Viewport();
                return owner && port != nullptr && contains(*port, mouse.MousePositionDP()) && handle_double_click(*owner, mouse, {.list = target, .part = part}, at);
            },
            [weak](interaction::Hold held, drawing::Clock::time_point at) {
                const auto owner = weak.lock();
                return values::present(owner.get(), values::Rhino_error::missing).and_then([&](Overlay& overlay) {
                    overlay.last_at = at;
                    return commit(overlay, std::move(held), at);
                });
            });
        entries->push_back(std::make_shared<Attached>(Attached{.list = list, .hosts = {host}, .gestures = std::move(monitor)}));
        attached = std::move(entries);
    };
    const auto shared = attached ? existing() : std::nullopt;
    shared ? shared->hosts.push_back(host) : insert();
}

auto Overlay::detach(rhino_handle list, rhino_handle host, drawing::Clock::time_point now) -> void {
    const auto attached_list = [&] {
        const auto found = std::ranges::find_if(*attached, [list](const std::shared_ptr<Attached>& held) { return held->list && held->list->handle == list; });
        return values::borrowed(found == attached->end() ? nullptr : found->get());
    };
    const auto detached = [host](Attached& held) {
        const bool last = std::erase(held.hosts, host) != 0U && held.hosts.empty();
        auto released = last ? std::exchange(held.list, nullptr) : nullptr;
        std::ranges::for_each(values::borrowed(released.get()), [&](const drawing::List&) { held.gestures.reset(); });
        return released;
    };
    const auto ended = (attached ? attached_list() : std::nullopt).transform(detached).value_or(nullptr);
    std::ranges::for_each(values::borrowed(ended.get()), [&](drawing::List& left) {
        const auto capture = gesture.authority();
        const auto blurred = focus && focus->at.list == list ? std::exchange(focus, std::nullopt) : std::nullopt;
        const auto previous = blurred ? std::exchange(focus_viewport, 0U) : 0U;
        std::ranges::for_each(blurred, [this](const Part_reference&) {
            opener.reset();
            navigated_at.reset();
        });
        const auto editor = entry && entry->target().at.list == list ? entry : nullptr;
        std::ranges::for_each(values::borrowed(editor.get()), [&](Entry& shown) { shown.close(*this, now); });
        abandon(*this, now, capture && capture == gesture.authority() && capture->list.lock().get() == &left);
        const auto viewport = binding.viewport != 0U ? std::optional{binding.viewport} : pointer.transform(&Pointer_position::viewport);
        interaction::interact(left, now, [blurred, previous, viewport](drawing::Interaction& next) {
            const bool hovered = viewport == next.hover_viewport;
            const bool focused = blurred && previous == next.focus_viewport;
            const bool pointed = viewport && next.pointer && next.pointer->viewport == *viewport;
            next = drawing::Interaction{
                .pointer = pointed ? std::nullopt : next.pointer,
                .station = next.station,
                .modifiers = next.modifiers,
                .hovered = hovered ? std::nullopt : next.hovered,
                .hover_viewport = hovered ? 0U : next.hover_viewport,
                .focused = focused ? std::nullopt : next.focused,
                .focus_viewport = focused ? 0U : next.focus_viewport,
                .pressed = next.pressed
            };
        });
        const auto document = blurred && !focus && !entry && canvas ? values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(focus_document)) : std::nullopt;
        std::ranges::for_each(document, [&](CRhinoDoc& shown) { canvas->release_keyboard_focus(shown); });
        std::ranges::for_each(values::borrowed(canvas.get()), [&](Canvas& shown) { shown.redefined(*this, now); });
    });
}

auto Overlay::interrupt_scroll(rhino_handle list, std::uint64_t hold) const -> void {
    const auto snapshot = attached;
    const auto monitored = [list](const std::shared_ptr<Attached>& held) { return held->list && held->list->handle == list && held->gestures; };
    std::ranges::for_each(values::borrowed(snapshot.get()) | std::views::join | std::views::filter(monitored), [hold](const std::shared_ptr<Attached>& held) { held->gestures->interrupt(hold); });
}

auto Overlay::shows(const CRhinoViewport& viewport) const -> bool {
    const auto state = drawing::lock_scene(display);
    auto registered = lists();
    return state && binding.shows(viewport) && unobstructed(*state, viewport) && registered.begin() != registered.end();
}

auto Overlay::list_of(rhino_handle list) const -> std::shared_ptr<drawing::List> {
    auto shown = lists();
    const auto found = std::ranges::find(shown, list, &drawing::List::handle);
    return found == shown.end() ? nullptr : *found;
}

// --- [HOSTS]

namespace {

auto binding_of(const rhino_overlay& overlay) -> std::expected<Binding, values::Rhino_error> {
    const auto id = std::bit_cast<ON_UUID>(overlay.viewport);
    return values::build_from([&overlay](unsigned int document, unsigned int bound) { return Binding{.owner = std::bit_cast<ON_UUID>(overlay.owner), .document = document, .viewport = bound}; },
        overlay.document == CRhinoDoc::NullRuntimeSerialNumber
            ? std::expected<unsigned int, values::Rhino_error>{CRhinoDoc::NullRuntimeSerialNumber}
            : values::document_of(overlay.document).and_then([](const CRhinoDoc& document) -> std::expected<unsigned int, values::Rhino_error> {
                  return values::require(!document.IsHeadless(), values::Rhino_error::unsupported).transform([&document] { return document.RuntimeSerialNumber(); });
              }),
        ON_UuidIsNil(id) ? std::expected<unsigned int, values::Rhino_error>{0U} : viewport::resolve_viewport(overlay.document, overlay.viewport).transform(serial_of));
}

auto attach_overlay(drawing::Scene& display, Overlays& shown, const Binding& binding, const std::shared_ptr<drawing::List>& list, drawing::Clock::time_point now)
    -> std::expected<rhino_handle, values::Rhino_error> {
    std::erase_if(shown.overlays, [](const std::weak_ptr<Overlay>& held) { return held.expired(); });
    auto existing = shown.overlays | std::views::transform(&std::weak_ptr<Overlay>::lock);
    const auto found = ON_UuidIsNil(binding.owner) ? existing.end() : std::ranges::find_if(existing, [&binding](const auto& other) { return other && other->binding == binding; });
    const auto create = [&] {
        auto made = std::make_shared<Overlay>(display.weak_from_this(), shown.weak_from_this(), binding, now);
        shown.overlays.push_back(made);
        return made;
    };
    const std::shared_ptr<Overlay> current = found == existing.end() ? create() : *found;
    current->last_at = now;
    return current->mount().and_then([&] { return display.lists.copy(list->handle); }).and_then([&](const std::shared_ptr<drawing::List>& attached) {
        return drawing::add_host(display, [&](rhino_handle host) { return std::make_unique<Attachment>(attached, current, host); });
    });
}

}

Attachment::Attachment(const std::shared_ptr<drawing::List>& list, std::shared_ptr<Overlay> overlay, rhino_handle host)
    : Host{list->handle}, overlay_{std::move(overlay)}, host_{host} {
    overlay_->attach(list, host_);
}

Attachment::~Attachment() noexcept {
    values::contain([this] { overlay_->detach(list(), host_, overlay_->last_at); });
}

auto Attachment::attached(const CRhinoViewport& viewport) const -> bool { return overlay_->binding.shows(viewport); }

auto Attachment::shows(const CRhinoViewport& viewport) const -> bool {
    const auto current = overlay_->list_of(list());
    return current && overlay_->shows(viewport) && !waits(*overlay_, *current, viewport);
}

auto Attachment::outputs(const CRhinoDisplayPipeline& pipeline) const -> bool {
    const auto state = drawing::lock_scene(overlay_->display);
    const auto port = viewport::active_viewport_of(pipeline).or_else([&] {
        const auto* const model = pipeline.GeometrySource();
        const auto view = viewport::resolve_viewport(model != nullptr ? model->RuntimeSerialNumber() : overlay_->binding.document, std::bit_cast<rhino_uuid>(pipeline.VP().ViewportId()));
        return view.transform([](const CRhinoViewport& resolved) { return values::borrowed(&resolved); }).value_or(std::nullopt);
    });
    return state && overlay_->binding.outputs(pipeline) && port.transform([&](const CRhinoViewport& view) { return unobstructed(*state, view); }).value_or(true);
}

auto Attachment::redefined(drawing::Clock::time_point now) -> void {
    struct Opener {
        std::reference_wrapper<CRhinoDoc> document;
        Part part;
    };

    struct Departure {
        std::optional<CRhinoDoc&> document;
        std::optional<Opener> opener;
    };

    values::contain([this, now] {
        overlay_->last_at = now;
        Overlay& owner = *overlay_;
        const auto canvas = owner.canvas;
        const auto viewport = owner.focus_viewport;
        const auto port = viewport::viewport_of(viewport);
        const auto live = [&](const Held_part& held) {
            return port && owner.shows(*port) && drawing::belongs_to(held.row(), port->ViewportId()) && !drawing::is_disabled(*held.list, held.index) && !held.list->marked[held.index].hidden
                   && !magic_enum::enum_flags_test(held.rows->presence, rhino_presence_flags_hidden) && held.rows->facts[held.index].responsive;
        };
        const auto opener_in = [&](CRhinoDoc& document) {
            const auto opener = canvas && canvas->HasKeyboardFocus() ? owner.opener : std::nullopt;
            return opener.and_then([&](const Part_reference& part) { return owner.part_of(part); }).and_then([&](const Held_part& held) {
                return live(held) && held.row().input.kind != rhino_input_kind_passive ? std::optional{Opener{.document = document, .part = held.part()}} : std::nullopt;
            });
        };
        const auto departure_from = [&](const Part_reference& focused) {
            const bool lost = focused.at.list == list() && !owner.entry && !std::ranges::any_of(owner.part_of(focused), live);
            const auto document = values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(owner.focus_document));
            return lost ? std::optional{Departure{.document = document, .opener = document.and_then(opener_in)}} : std::nullopt;
        };
        std::ranges::for_each(owner.focus.and_then(departure_from), [&](const Departure& departure) {
            const auto leave = [&] {
                owner.blur(now);
                const auto released =
                    departure.document.and_then([&](CRhinoDoc& shown) { return values::borrowed(canvas && !owner.focus && !owner.entry && owner.canvas == canvas ? &shown : nullptr); });
                std::ranges::for_each(released, [&](CRhinoDoc& shown) { canvas->release_keyboard_focus(shown); });
            };
            departure.opener ? take_focus(owner, departure.opener->document, departure.opener->part, CRhinoUserInterfaceObject::FocusReason::Navigation, now, viewport) : leave();
        });
        std::ranges::for_each(values::borrowed(owner.canvas.get()), [&](Canvas& shown) { shown.redefined(owner, now); });
    });
}

auto add_ui_object(drawing::Scene& display, Overlays& overlays, rhino_handle list, const rhino_overlay& overlay, drawing::Clock::time_point now) -> std::expected<rhino_handle, values::Rhino_error> {
    return values::build_from(
        [&](const std::shared_ptr<drawing::List>& found, const Binding& binding) { return attach_overlay(display, overlays, binding, found, now); }, display.lists.copy(list), binding_of(overlay));
}

}
