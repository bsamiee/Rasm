#include "rhino/interactive/hosts/overlay.hpp"

#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>
#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstdint>
#include <cwctype>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <string_view>
#include <utility>

#include "rhino/interactive/gestures/monitors.hpp"
#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/gestures/transforms.hpp"
#include "rhino/interactive/hosts/attachments.h"
#include "rhino/interactive/hosts/attachments.hpp"
#include "rhino/interactive/hosts/interactions.hpp"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"
#include "rhino/viewport/displays.hpp"

namespace rhino::interactive::hosts {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto show(CRhinoUserInterfaceObject& canvas, const Hover& hover) -> void {
    canvas.SetCursor(hover.cursor);
    canvas.SetTooltip(hover.tooltip.Array());
}

auto type_in(Overlay& overlay, CRhinoDoc& document, Part target, wchar_t key, scene::Clock::time_point now) -> bool {
    const auto accelerate = [&] {
        auto fields = overlay.fields(target);
        const auto at = std::ranges::find(fields, std::towupper(static_cast<wint_t>(key)), &scene::Field::accelerator);
        return at != fields.end() && enter_value(overlay, document, target, std::nullopt, now, *at).has_value();
    };
    const bool numeric = std::iswdigit(static_cast<wint_t>(key)) != 0 || std::wstring_view{L"-+.(="}.contains(key);
    return numeric ? enter_value(overlay, document, target, key, now).has_value() : accelerate();
}

auto active_focus() noexcept -> std::weak_ptr<Overlay>& {
    [[clang::no_destroy]] static std::weak_ptr<Overlay> current;
    return current;
}

auto record_focus(Overlay& overlay) -> void {
    active_focus() = overlay.weak_from_this();
    const auto serial = overlay.entry ? overlay.entry->DocumentRuntimeSerialNumber() : overlay.focus ? overlay.focus_document : overlay.binding.document;
    overlay.focus_document = serial != CRhinoDoc::NullRuntimeSerialNumber ? serial : CRhinoDoc::ModelessUserInterfaceDocSerialNumber();
}

auto binding_of(const rhino_overlay& overlay) -> std::expected<Binding, values::Rhino_error> {
    const auto viewport = std::bit_cast<ON_UUID>(overlay.viewport);
    return values::build_from([&overlay](unsigned int document, unsigned int bound) { return Binding{.owner = std::bit_cast<ON_UUID>(overlay.owner), .document = document, .viewport = bound}; },
        overlay.document == CRhinoDoc::NullRuntimeSerialNumber
            ? std::expected<unsigned int, values::Rhino_error>{CRhinoDoc::NullRuntimeSerialNumber}
            : values::document_of(overlay.document).and_then([](const CRhinoDoc& document) -> std::expected<unsigned int, values::Rhino_error> {
                  return values::require(!document.IsHeadless(), values::Rhino_error::unsupported).transform([&document] { return document.RuntimeSerialNumber(); });
              }),
        ON_UuidIsNil(viewport) ? std::expected<unsigned int, values::Rhino_error>{0U}
                               : bound_viewport(overlay.document, overlay.viewport).transform([](const CRhinoViewport& found) { return found.RuntimeSerialNumber(); }));
}

auto attach_overlay(scene::Scene& display, Overlays& shown, const Binding& binding, const std::shared_ptr<scene::List>& list, scene::Clock::time_point now)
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
    return current->attach(list).and_then([&] -> std::expected<rhino_handle, values::Rhino_error> {
        auto cleanup = boost::scope::make_scope_exit([&] noexcept { values::contain([&] { current->detach(list->handle, now); }); }, true);
        return scene::add_host(display, [&](rhino_handle) { return std::make_unique<Attachment>(list->handle, current); }).transform([&](rhino_handle host) {
            cleanup.set_active(false);
            return host;
        });
    });
}

}

// --- [SERVICES] ------------------------------------------------------------------------

// --- [CANVAS]

Canvas::Canvas(std::weak_ptr<Overlay> overlay) noexcept
    : overlay_{std::move(overlay)} {
    SetReceivesTrackpadScrollEvents(true);
    SetReceivesMouseWheelEvents(true);
    SetDisplayOrder(1);
}

auto Canvas::Draw(CRhinoDisplayPipeline& pipeline) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    values::contain([&] {
        const std::shared_ptr<Overlay> owner = captures(pipeline) ? nullptr : overlay_.lock();
        std::ranges::for_each(values::borrowed(owner.get()), [&](Overlay& shown) {
            shown.last_at = now;
            const CRhinoViewport* const viewport = pipeline.GetRhinoVP();
            const auto drawn = [&](const std::shared_ptr<scene::List>& list) { return viewport == nullptr || !waits(shown, *list, *viewport); };
            std::ranges::for_each(shown.lists() | std::views::filter(drawn), [&](const std::shared_ptr<scene::List>& list) {
                std::ranges::for_each(scene::access_of(shown.display, list->handle), [&](const scene::List_access& access) { access.draw(pipeline, {}, now); });
            });
        });
    });
}

auto Canvas::hit(const Overlay& owner, const CRhinoViewport& viewport, const Pointer_position& pointer, scene::Clock::time_point now) -> std::optional<Pointer_hit> {
    const Mouse_key key{
        .revision = std::ranges::fold_left(owner.lists() | std::views::transform([](const auto& list) { return list->revision; }), owner.layout_revision, scene::mixed),
        .viewport = pointer.viewport,
        .frame = CRhinoDisplayPipeline::DrawFrameBufferSerialNumber(),
        .at = pointer.device,
        .projection = viewport.VP().ViewProjectionContentHash()
    };
    return scene::current(last_hit_, key, [&](const Mouse_key&) { return locate_in(owner, viewport, ON_2dPoint{pointer.device}, now); }).hit;
}

auto Canvas::redefined(Overlay& overlay, scene::Clock::time_point now) -> void {
    const auto refreshed = [&](const Pointer_position& at) {
        const auto viewport = viewport::viewport_of(at.viewport).and_then([&](const CRhinoViewport& shown) { return values::borrowed(overlay.shows(shown) ? &shown : nullptr); });
        const auto picked = viewport.and_then([&](const CRhinoViewport& shown) {
            approach(overlay, at, now);
            return hit(overlay, shown, at, now);
        });
        return hover_in(overlay, hovered_, picked, now);
    };
    const auto changed = stage_of(overlay.gesture) == Stage::idle ? overlay.pointer.and_then(refreshed) : std::nullopt;
    std::ranges::for_each(changed, [this](const Hover& hover) { show(*this, hover); });
}

auto Canvas::IsMouseOver(const CRhinoMouseEventArgs& mouse) -> bool {
    const scene::Clock::time_point now = scene::Clock::now();
    return values::contain(false, [&] {
        const std::shared_ptr<Overlay> owner = overlay_.lock();
        const CRhinoViewport* const viewport = mouse.Viewport();
        const auto check = [&](Overlay& shown) {
            const auto pointer = Pointer_position::of(*viewport, mouse);
            const auto picked = [&] { return hit(shown, *viewport, pointer, now); };
            const auto primary = [&] { return HasMouseCapture() || picked().has_value() || CRhinoUserInterfaceObject::IsMouseOver(mouse); };
            const auto idle = [&] {
                approach(shown, pointer, now);
                return primary();
            };
            return is_primary(mouse) ? (stage_of(shown.gesture) == Stage::idle ? idle() : primary()) : mouse.MouseButton() == CRhinoMouseCallback::right_mouse_button && shown.has_secondary(picked());
        };
        return owner != nullptr && viewport != nullptr && owner->shows(*viewport) && stage_of(owner->gesture) != Stage::commanded && check(*owner);
    });
}

auto Canvas::CameraDepth(const ON_Plane& camera) const -> double {
    const scene::Clock::time_point now = scene::Clock::now();
    return values::contain(ON_UNSET_VALUE, [&] {
        const std::shared_ptr<Overlay> owner = overlay_.lock();
        const auto depth = [&](const Overlay& shown) {
            return std::ranges::fold_left(shown.lists(), CRhinoUserInterfaceObject::CameraDepth(camera), [&](double nearest, const std::shared_ptr<scene::List>& list) {
                double closest = ON_UNSET_VALUE;
                double farthest = ON_UNSET_VALUE;
                const bool measured = camera.GetDistanceToBoundingBox(scene::bounds_of(*list, std::nullopt, now), &closest, &farthest);
                return measured && (!ON_IsValid(nearest) || closest < nearest) ? closest : nearest;
            });
        };
        return owner == nullptr ? CRhinoUserInterfaceObject::CameraDepth(camera) : depth(*owner);
    });
}

auto Canvas::on_pointer(const CRhinoMouseEventArgs& mouse, auto work, std::invocable auto... built_in) -> void {
    const auto now = scene::Clock::now();
    values::contain([&] {
        const values::Protected_region region;
        (std::invoke(std::move(built_in)), ...);
        const auto owner = overlay_.lock();
        std::ranges::for_each(values::borrowed(owner.get()), [&](Overlay& overlay) {
            const auto deliver = [&](const CRhinoViewport& viewport) {
                const auto pointer = Pointer_position::of(viewport, mouse);
                overlay.last_at = now;
                overlay.pointer = pointer;
                std::invoke(std::move(work), overlay, viewport, pointer, now, [&] { return hit(overlay, viewport, pointer, now); });
            };
            const auto* const viewport = mouse.Viewport();
            viewport&& overlay.shows(*viewport) ? deliver(*viewport) : abandon(overlay, now, stage_of(overlay.gesture) == Stage::held);
        });
    });
}

auto Canvas::OnMouseEnter(const CRhinoMouseEventArgs& mouse) -> void {
    on_pointer(mouse, [&](Overlay& overlay, const CRhinoViewport&, const Pointer_position&, scene::Clock::time_point now, auto pick) {
        std::ranges::for_each(hover_in(overlay, hovered_, pick(), now), [this](const Hover& hover) { show(*this, hover); });
        CRhinoUserInterfaceObject::OnMouseEnter(mouse);
    });
}

auto Canvas::OnMouseLeave(const CRhinoMouseEventArgs& mouse) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    values::contain([&] {
        const values::Protected_region region;
        last_hit_.reset();
        CRhinoUserInterfaceObject::OnMouseLeave(mouse);
        const auto owner = overlay_.lock();
        const auto leaving = values::borrowed(mouse.Viewport()).transform([](const CRhinoViewport& viewport) { return viewport.RuntimeSerialNumber(); });
        const auto exited =
            values::borrowed(owner.get()).and_then([&](Overlay& shown) { return values::borrowed(!leaving || !shown.pointer || shown.pointer->viewport == *leaving ? &shown : nullptr); });
        std::ranges::for_each(exited, [&](Overlay& shown) {
            shown.last_at = now;
            shown.pointer.reset();
            abandon(shown, now, !HasMouseCapture() && (shown.gesture.held<Pressing>() || shown.gesture.held<Solving>()));
            std::ranges::for_each(hover_in(shown, hovered_, std::nullopt, now), [this](const Hover& hover) { show(*this, hover); });
        });
    });
}

auto Canvas::enter(CRhinoDoc& document, Direction direction, scene::Clock::time_point now, FocusReason reason) -> bool {
    return values::contain(false, [&] {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const ON_UUID viewport = active_viewport(document);
        const auto entry = values::borrowed(overlay.get()).and_then([&](const Overlay& shown) { return next_of(stops_of(shown, viewport), std::nullopt, direction); });
        std::ranges::for_each(entry, [&](Part part) {
            overlay->last_at = now;
            take_focus(*overlay, document, part, reason, now);
        });
        return entry.has_value();
    });
}

auto Canvas::OnMouseDown(const CRhinoMouseEventArgs& mouse) -> void {
    on_pointer(
        mouse,
        [&](Overlay& overlay, const CRhinoViewport& viewport, const Pointer_position& pointer, scene::Clock::time_point now, auto pick) {
            std::ranges::for_each(values::borrowed(mouse.Document()), [&](CRhinoDoc& document) { handle_mouse_down(overlay, document, viewport, mouse, pointer, pick(), now); });
        },
        [&] { CRhinoUserInterfaceObject::OnMouseDown(mouse); });
}

auto Canvas::OnMouseMove(const CRhinoMouseEventArgs& mouse) -> void {
    on_pointer(
        mouse,
        [&](Overlay& overlay, const CRhinoViewport&, const Pointer_position& pointer, scene::Clock::time_point now, auto pick) {
            const auto picked = overlay.gesture.held<Solving>() ? std::nullopt : pick();
            std::ranges::for_each(handle_mouse_move(overlay, hovered_, mouse, pointer, picked, now), [&](const Hover& hover) {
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
        [&](Overlay& overlay, const CRhinoViewport&, const Pointer_position& pointer, scene::Clock::time_point now, auto pick) {
            handle_mouse_up(overlay, mouse, pointer, pick(), now);
            const auto changed = hover_in(overlay, hovered_, pick(), now);
            show(*this, changed.or_else([this] { return hovered_.appearance; }).value_or(Hover{.cursor = nil, .tooltip = {}}));
        },
        [&] { CRhinoUserInterfaceObject::OnMouseUp(mouse); });
}

auto Canvas::OnMouseDoubleClick(const CRhinoMouseEventArgs& mouse) -> void {
    on_pointer(
        mouse,
        [&](Overlay& overlay, const CRhinoViewport&, const Pointer_position&, scene::Clock::time_point now, auto pick) {
            std::ranges::for_each(pick(), [&](const Pointer_hit& hit) { return handle_double_click(overlay, mouse, hit.part(), now); });
            last_hit_.reset();
        },
        [&] { CRhinoUserInterfaceObject::OnMouseDoubleClick(mouse); });
}

auto Canvas::scroll(const CRhinoMouseEventArgs& mouse, std::invocable auto built_in, std::invocable<NSEvent*, Scroll_phase> auto decode) -> void {
    values::contain([&] {
        NSEvent* const event = NSApp.currentEvent;
        const auto phase = scroll_phase_of(event);
        std::invoke(std::move(built_in));
        std::ranges::for_each(phase, [&](Scroll_phase reached) {
            const auto scroll = std::invoke(std::move(decode), event, reached);
            on_pointer(mouse, [&](Overlay& shown, const CRhinoViewport&, const Pointer_position&, scene::Clock::time_point now, auto pick) {
                step_scroll(shown, mouse, pick().transform(&Pointer_hit::part), scroll, now);
            });
        });
    });
}

auto Canvas::OnMouseWheel(const CRhinoMouseEventArgs& mouse, int delta) -> void {
    scroll(
        mouse,
        [&] { CRhinoUserInterfaceObject::OnMouseWheel(mouse, delta); },
        [delta](NSEvent*, Scroll_phase phase) { return Scroll{.distance = static_cast<double>(std::clamp(delta, -1, 1)), .precise = false, .phase = phase}; });
}

auto Canvas::OnTrackpadScroll(const CRhinoMouseEventArgs& mouse, float horizontal, float vertical) -> void {
    scroll(
        mouse,
        [&] { CRhinoUserInterfaceObject::OnTrackpadScroll(mouse, horizontal, vertical); },
        [vertical](NSEvent* event, Scroll_phase phase) {
            const bool wheel = event != nil && event.type == NSEventTypeScrollWheel;
            const bool precise = wheel && event.hasPreciseScrollingDeltas;
            return Scroll{.distance = precise ? event.scrollingDeltaY : wheel ? event.deltaY : static_cast<double>(vertical), .precise = precise, .phase = phase};
        });
}

auto Canvas::OnRunCommand(const CRhinoCommandContext& context, const CRhinoMouseEventArgs& mouse) -> CRhinoCommand::result {
    const scene::Clock::time_point now = scene::Clock::now();
    return values::contain(CRhinoCommand::failure, [&] {
        const values::Protected_region region;
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const std::shared_ptr<scene::Scene> state = overlay == nullptr ? nullptr : overlay->display.lock();
        CRhinoDoc* const document = context.Document();
        const auto run_in = [&] {
            overlay->last_at = now;
            return handle_run_command(*overlay, *state, *document, mouse, now);
        };
        const auto handled = overlay != nullptr && state != nullptr && document != nullptr ? run_in() : std::nullopt;
        return handled ? *handled : CRhinoUserInterfaceObject::OnRunCommand(context, mouse);
    });
}

auto Canvas::OnCharacter(unsigned int character, unsigned int flags) -> bool { return on_key(Key_delivery::character, character, flags, scene::Clock::now()); }

auto Canvas::OnKeyDown(unsigned int key, unsigned int flags) -> bool { return on_key(Key_delivery::key_down, key, flags, scene::Clock::now()); }

auto Canvas::on_key(Key_delivery delivery, unsigned int key, unsigned int flags, scene::Clock::time_point now) -> bool {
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
                    const auto target = stage == Stage::held ? held_of(shown.gesture) : shown.focused().or_else([&] {
                        const auto* const viewport = mouse.Viewport();
                        return viewport != nullptr ? hit(shown, *viewport, Pointer_position::of(*viewport, mouse), now).transform(&Pointer_hit::part) : std::nullopt;
                    });
                    return target && type_in(shown, *document, *target, character, now);
                };
                shown.last_at = now;
                const bool blocked = document == nullptr || stage == Stage::commanded || (stage == Stage::idle && (document->InGet() != nullptr || document->InCommand() > 0));
                return !blocked && ((stroke.navigation && handle_key(shown, *document, mouse, *stroke.navigation, now)) || (stroke.typed && typed(*stroke.typed)));
            };
            const bool used = (stroke.event != nil && shown.consumed_key == stroke.event) || mouse_at(shown, shown.focus_document).transform(deliver).value_or(false);
            shown.consumed_key = used ? stroke.event : nil;
            return used;
        };
        return handled || (owner && dispatch(*owner));
    });
}

auto Canvas::OnKeyboardFocusChanged(bool focused) -> void {
    const auto now = scene::Clock::now();
    values::contain([&] {
        const values::Protected_region region;
        CRhinoUserInterfaceObject::OnKeyboardFocusChanged(focused);
        const auto owner = overlay_.lock();
        std::ranges::for_each(values::borrowed(owner.get()), [&](Overlay& overlay) {
            overlay.last_at = now;
            const auto gain = [&] {
                record_focus(overlay);
                const auto document = overlay.focused() ? std::nullopt : values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(overlay.focus_document));
                std::ranges::for_each(document, [&](CRhinoDoc& target) {
                    const Direction direction = (gestures::modifiers() & NSEventModifierFlagShift) == 0U ? Direction::forward : Direction::backward;
                    return enter(target, direction, now, KeyboardFocusReason());
                });
            };
            const auto lose = [&] {
                abandon(overlay, now, !HasMouseCapture() && stage_of(overlay.gesture) == Stage::held);
                std::ranges::for_each(std::exchange(overlay.focus, std::nullopt), [&](const Part_reference& part) {
                    overlay.with_list(part.at.list, [now](scene::List& shown) { gestures::interact(shown, now, [](scene::Interaction& next) { next.focused.reset(); }); });
                });
            };
            focused ? gain() : lose();
        });
    });
}

auto Entry::OnKeyboardFocusChanged(bool focused) -> void {
    const auto now = scene::Clock::now();
    values::contain([&] {
        const values::Protected_region region;
        CRhinoUserInterfaceTextBox::OnKeyboardFocusChanged(focused);
        const auto owner = overlay_.lock();
        const auto current = values::borrowed(owner.get()).and_then([this](Overlay& overlay) { return values::borrowed(overlay.entry.get() == this ? &overlay : nullptr); });
        std::ranges::for_each(current, [&](Overlay& overlay) {
            const auto edited = [&] {
                const auto& value = held_->list->values[field_.component];
                return !scene::equal(value.current, value.initial);
            };
            focused ? record_focus(overlay) : held_ && edited() ? accept(overlay, now) : close(overlay);
        });
    });
}

auto Canvas::AcceptsKeyboardFocus() const -> bool {
    return values::contain(false, [&] {
        const values::Protected_region region;
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const auto ready = [&] {
            return overlay
                   && viewport_for(*overlay, overlay->focus_document).transform([&](const CRhinoViewport& viewport) { return !stops_of(*overlay, viewport.ViewportId()).empty(); }).value_or(false);
        };
        return CRhinoUserInterfaceObject::AcceptsKeyboardFocus() || ready();
    });
}

// --- [OVERLAYS]

Overlay::Overlay(std::weak_ptr<scene::Scene> state, std::weak_ptr<const Overlays> shown, const Binding& bound, scene::Clock::time_point now) noexcept
    : display{std::move(state)}, siblings{std::move(shown)}, binding{bound}, last_at{now} {}

Overlay::~Overlay() noexcept {
    values::contain([this] {
        abandon(*this, last_at);
        std::ranges::for_each(values::borrowed(entry.get()), [this](Entry& current) { current.close(*this); });
        std::ranges::for_each(values::borrowed(canvas.get()), retire);
    });
}

auto Overlay::attach(const std::shared_ptr<scene::List>& list) -> std::expected<void, values::Rhino_error> {
    const auto retain = [&] {
        const auto found = std::ranges::find(*attached_, list, &Attached::list);
        return values::borrowed(found == attached_->end() ? nullptr : found->get());
    };
    const auto insert = [&] {
        auto entries = attached_ ? std::make_shared<std::vector<std::shared_ptr<Attached>>>(*attached_) : std::make_shared<std::vector<std::shared_ptr<Attached>>>();
        std::erase_if(*entries, [](const std::shared_ptr<Attached>& held) { return held->list == nullptr; });
        entries->push_back(std::make_shared<Attached>(Attached{.list = list, .count = 1U}));
        const auto next = canvas ? canvas : std::make_shared<Canvas>(weak_from_this());
        return values::require(canvas || adopt(binding, next), values::Rhino_error::declined).transform([&] {
            canvas = next;
            attached_ = std::move(entries);
            ++layout_revision;
        });
    };
    const auto existing = attached_ ? retain() : std::nullopt;
    const auto share = [&] -> std::expected<void, values::Rhino_error> {
        ++existing->count;
        return {};
    };
    return existing ? share() : insert();
}

auto Overlay::detach(rhino_handle list, scene::Clock::time_point now) -> void {
    const auto remove = [&] {
        const auto found = std::ranges::find_if(*attached_, [list](const std::shared_ptr<Attached>& held) { return held->list && held->list->handle == list; });
        return found != attached_->end() && --(*found)->count == 0U ? std::exchange((*found)->list, nullptr) : nullptr;
    };
    const auto ended = attached_ ? remove() : nullptr;
    std::ranges::for_each(values::borrowed(ended.get()), [&](scene::List& left) {
        ++layout_revision;
        abandon(*this, now, held_of(gesture).transform([list](Part held) { return held.list == list; }).value_or(false));
        const bool blurred = focus && focus->at.list == list;
        focus = blurred ? std::nullopt : focus;
        std::ranges::for_each(values::borrowed(entry.get()) | std::views::filter([list](const Entry& shown) { return shown.target().at.list == list; }), [this](Entry& shown) { shown.close(*this); });
        const auto viewport = binding.viewport != 0U ? std::optional{binding.viewport} : pointer.transform(&Pointer_position::viewport);
        gestures::interact(left, now, [blurred, viewport](scene::Interaction& next) {
            next.focused = blurred ? std::nullopt : next.focused;
            const bool hovered = viewport == next.hover_viewport;
            next.hovered = hovered ? std::nullopt : next.hovered;
            next.hover_viewport = hovered ? 0U : next.hover_viewport;
            next.pointer = viewport && next.pointer && next.pointer->viewport == *viewport ? std::nullopt : next.pointer;
        });
        std::ranges::for_each(values::borrowed(canvas.get()), [&](Canvas& shown) { shown.redefined(*this, now); });
    });
}

auto Overlay::shows(const CRhinoViewport& viewport) const -> bool { return covers(binding.document, viewport) && (binding.viewport == 0U || binding.viewport == viewport.RuntimeSerialNumber()); }

auto Overlay::list_of(rhino_handle list) const -> std::shared_ptr<scene::List> {
    auto shown = lists();
    const auto found = std::ranges::find(shown, list, &scene::List::handle);
    return found == shown.end() ? nullptr : *found;
}

// --- [HOSTS]

Attachment::Attachment(rhino_handle list, std::shared_ptr<Overlay> overlay)
    : Host{list},
      overlay_{std::move(overlay)},
      gestures_{
          overlay_->list_of(list),
          overlay_->binding.document,
          [weak = std::weak_ptr{overlay_}, list](std::uint32_t part, CRhinoDoc& document, scene::Clock::time_point at) {
              const auto held = weak.lock();
              const auto mouse = held ? mouse_at(*held, document.RuntimeSerialNumber()) : std::nullopt;
              return mouse && handle_double_click(*held, *mouse, Part{.list = list, .part = part}, at);
          },
          [weak = std::weak_ptr{overlay_}](gestures::Hold held, scene::Clock::time_point at) {
              const auto shown = weak.lock();
              return values::present(shown.get(), values::Rhino_error::missing).and_then([&](Overlay& owner) {
                  owner.last_at = at;
                  return commit(owner, std::move(held), at);
              });
          }
      } {}

Attachment::~Attachment() noexcept {
    values::contain([this] { overlay_->detach(list(), overlay_->last_at); });
}

auto Attachment::outputs(const CRhinoDisplayPipeline& pipeline) const -> bool {
    const Binding& bound = overlay_->binding;
    const auto source = values::borrowed(pipeline.GeometrySource());
    const auto port = values::borrowed(pipeline.GetRhinoVP());
    const auto view = values::borrowed(pipeline.GetRhinoView());
    const auto document = source.transform([](const CRhinoDoc& doc) { return doc.RuntimeSerialNumber(); }).or_else([&] {
        return port.transform([](const CRhinoViewport& vp) { return vp.DocumentRuntimeSerialNumber(); });
    });
    const auto viewport_matches = [&] {
        const auto original = viewport::viewport_of(bound.viewport);
        return (port && port->RuntimeSerialNumber() == bound.viewport) || (view && view->ActiveViewport().RuntimeSerialNumber() == bound.viewport)
               || (original && ON_UuidCompare(original->VP().ViewportId(), pipeline.VP().ViewportId()) == 0);
    };
    return (bound.document == CRhinoDoc::NullRuntimeSerialNumber || document == bound.document) && (bound.viewport == 0U || viewport_matches());
}

auto Attachment::shows(const CRhinoViewport& viewport) const -> bool {
    return values::contain(false, [this, &viewport] { return overlay_->shows(viewport); });
}

auto Attachment::redefined(scene::Clock::time_point now) -> void {
    values::contain([this, now] {
        const bool blurred = overlay_->focus && overlay_->focus->at.list == list() && !overlay_->focused();
        overlay_->focus = blurred ? std::nullopt : overlay_->focus;
        ++overlay_->layout_revision;
        std::ranges::for_each(values::borrowed(overlay_->entry.get()) | std::views::filter([this](const Entry& entry) { return entry.target().at.list == list(); }),
            [&](Entry& entry) { overlay_->part_of(entry.target()) ? entry.restyle(now) : entry.close(*overlay_); });
        const auto document = blurred ? values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(overlay_->focus_document)) : std::nullopt;
        std::ranges::for_each(document, [this](CRhinoDoc& shown) { overlay_->canvas->release_keyboard_focus(shown); });
        std::ranges::for_each(values::borrowed(overlay_->canvas.get()), [&](Canvas& canvas) { canvas.redefined(*overlay_, now); });
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FOCUS]

auto focused_input(unsigned int document) -> std::optional<Focused_input> {
    const auto owner = active_focus().lock();
    const bool entering = owner && owner->entry && owner->entry->HasKeyboardFocus();
    const bool focused = entering || (owner && owner->canvas && owner->canvas->HasKeyboardFocus());
    const bool same = focused && owner->focus_document == document;
    return focused ? std::optional{Focused_input{.focused = same, .entering = same && entering}} : std::nullopt;
}

// --- [OBJECTS]

auto adopt(const Binding& binding, const std::shared_ptr<CRhinoUserInterfaceObject>& object) -> bool {
    object->BindToViewport(binding.viewport);
    CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(binding.document);
    return document != nullptr ? document->AddUserInterfaceObject(object, binding.owner) : binding.document == CRhinoDoc::NullRuntimeSerialNumber && object->RegisterForAllDocuments();
}

auto retire(CRhinoUserInterfaceObject& object) -> bool {
    CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(object.DocumentRuntimeSerialNumber());
    return document != nullptr ? document->RemoveUserInterfaceObject(object.RuntimeSerialNumber()) : object.UnregisterFromAllDocuments();
}

auto add_ui_object(scene::Scene& display, Overlays& overlays, rhino_handle list, const rhino_overlay& overlay, scene::Clock::time_point now) -> std::expected<rhino_handle, values::Rhino_error> {
    return values::build_from(
        [&](const std::shared_ptr<scene::List>& found, const Binding& binding) { return attach_overlay(display, overlays, binding, found, now); }, display.lists.find(list), binding_of(overlay));
}

}
