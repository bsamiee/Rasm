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
#include <span>
#include <string_view>
#include <utility>
#include <variant>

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

namespace rhino::interactive::hosts {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Active_focus {
    std::reference_wrapper<const CRhinoUserInterfaceObject> object;
    unsigned int document;
    bool entering;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto skip = [] static noexcept {};

auto show(CRhinoUserInterfaceObject& canvas, const Hover& hover) -> void {
    canvas.SetCursor(hover.cursor);
    canvas.SetTooltip(hover.tooltip.Array());
}

auto active_focus() noexcept -> std::optional<Active_focus>& {
    [[clang::no_destroy]] static std::optional<Active_focus> current;
    return current;
}

auto on_pointer(
    const std::weak_ptr<Overlay>& overlay, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now, std::invocable auto built_in,
    std::invocable<Overlay&, const CRhinoViewport&, const Pointer_position&> auto work)
    -> void {
    values::contain([&] {
        const values::Protected_region region;
        std::invoke(built_in);
        const auto owner = overlay.lock();
        const CRhinoViewport* const viewport = mouse.Viewport();
        const auto run_work = [&](const CRhinoViewport& view) {
            owner->last_at = now;
            const Pointer_position pointer = Pointer_position::of(view, mouse);
            owner->pointer = pointer;
            std::invoke(work, *owner, view, pointer);
        };
        const auto lost = [&] {
            if (owner && stage_of(owner->gesture) == Stage::held) {
                abandon(*owner, owner->gesture, now);
            }
        };
        owner != nullptr && viewport != nullptr && owner->shows(*viewport) ? run_work(*viewport) : lost();
    });
}

auto focus_changed(Overlay& overlay, CRhinoDoc& document, bool focused, scene::Clock::time_point now) -> void {
    overlay.last_at = now;
    const auto inside = overlay.focus.and_then([&](Part focus) { return overlay.part_of(focus) ? std::optional{focus} : std::nullopt; });
    const auto enter_stop = [&] {
        const Direction direction = (gestures::modifiers() & NSEventModifierFlagShift) == 0U ? Direction::forward : Direction::backward;
        std::ranges::for_each(next_of(stops_of(overlay, active_viewport(document)), std::nullopt, direction),
            [&](Part part) { take_focus(overlay, document, part, CRhinoUserInterfaceObject::KeyboardFocusReason(), now); });
    };
    const auto clear_stop = [&] {
        std::ranges::for_each(inside, [&](Part part) {
            overlay.focus.reset();
            overlay.with_list(part.list, [now](scene::List& shown) { gestures::interact(shown, now, [](scene::Interaction& next) { next.focused.reset(); }); });
        });
    };
    focused ? (inside ? skip() : enter_stop()) : clear_stop();
}

auto binding_of(const rhino_overlay& overlay) -> std::expected<Binding, values::Rhino_error> {
    const auto viewport = std::bit_cast<ON_UUID>(overlay.viewport);
    return values::build_from([&overlay](unsigned int document, unsigned int bound) { return Binding{.owner = std::bit_cast<ON_UUID>(overlay.owner), .document = document, .viewport = bound}; },
        overlay.document == CRhinoDoc::NullRuntimeSerialNumber
            ? std::expected<unsigned int, values::Rhino_error>{CRhinoDoc::NullRuntimeSerialNumber}
            : values::document_of(overlay.document).and_then([](const CRhinoDoc& document) -> std::expected<unsigned int, values::Rhino_error> {
                  return values::require(!document.IsHeadless(), values::Rhino_error::unsupported).transform([&document] { return document.RuntimeSerialNumber(); });
              }),
        ON_UuidIsNil(viewport)
            ? std::expected<unsigned int, values::Rhino_error>{0U}
            : values::present(CRhinoViewport::FromViewportId(viewport), values::Rhino_error::missing).transform([](const CRhinoViewport& found) { return found.RuntimeSerialNumber(); }));
}

auto attach_overlay(scene::Scene& display, Overlays& shown, const Binding& binding, const std::shared_ptr<scene::List>& list, scene::Clock::time_point now)
    -> std::expected<rhino_handle, values::Rhino_error> {
    std::erase_if(shown.overlays, [](const std::weak_ptr<Overlay>& held) { return held.expired(); });
    auto matching = shown.overlays
                    | std::views::take(ON_UuidIsNil(binding.owner) ? 0 : std::ssize(shown.overlays))
                    | std::views::transform([&binding](const auto& held) -> std::optional<std::shared_ptr<Overlay>> {
                          auto other = held.lock();
                          return other && other->binding == binding ? std::optional{std::move(other)} : std::nullopt;
                      })
                    | std::views::join;
    const auto found = matching.begin();
    const auto create = [&] {
        auto made = std::make_shared<Overlay>(display.weak_from_this(), shown.weak_from_this(), binding, now);
        shown.overlays.push_back(made);
        return made;
    };
    const std::shared_ptr<Overlay> current = found == matching.end() ? create() : *found;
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

Canvas::~Canvas() { track_focus(*this, 0U, false, false); }

auto Canvas::draw(CRhinoDisplayPipeline& pipeline, scene::Clock::time_point now) -> void {
    CRhinoUserInterfaceObject::Draw(pipeline);
    const std::shared_ptr<Overlay> owner = overlay_.lock();
    std::ranges::for_each(values::borrowed(owner.get()), [&](Overlay& shown) {
        shown.last_at = now;
        const CRhinoViewport* const viewport = pipeline.GetRhinoVP();
        const auto drawn = [&](const std::shared_ptr<scene::List>& list) { return viewport == nullptr || !waits(shown, *list, *viewport); };
        std::ranges::for_each(shown.lists() | std::views::filter(drawn), [&](const std::shared_ptr<scene::List>& list) {
            std::ranges::for_each(scene::access_of(shown.display, list->handle), [&](const scene::List_access& access) { access.draw(pipeline, {}, now); });
        });
    });
}

auto Canvas::Draw(CRhinoDisplayPipeline& pipeline) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    values::contain([&] { pipeline.RequiresCompleteDraw() || pipeline.IsPrinting() || pipeline.InViewCapture() ? skip() : draw(pipeline, now); });
}

auto Canvas::hit(const Overlay& owner, const CRhinoViewport& viewport, const Pointer_position& pointer, scene::Clock::time_point now) -> std::optional<Pointer_hit> {
    const Mouse_key key{
        .revision = std::ranges::fold_left(owner.lists() | std::views::transform(&scene::List::revision), owner.layout_revision, scene::mixed),
        .viewport = pointer.viewport,
        .frame = CRhinoDisplayPipeline::DrawFrameBufferSerialNumber(),
        .at = pointer.device
    };
    return scene::current(last_hit_, key, [&](const Mouse_key&) { return locate_in(owner, viewport, ON_2dPoint{pointer.device}, now); }).hit;
}

auto Canvas::redefined(Overlay& overlay, scene::Clock::time_point now) -> void {
    const auto refreshed = [&](const Pointer_position& at) {
        const auto viewport =
            values::borrowed(CRhinoViewport::FromRuntimeSerialNumber(at.viewport)).and_then([&](const CRhinoViewport& shown) { return values::borrowed(overlay.shows(shown) ? &shown : nullptr); });
        const auto picked = viewport.and_then([&](const CRhinoViewport& shown) { return hit(overlay, shown, at, now); });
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
            const auto primary = [&] {
                stage_of(shown.gesture) == Stage::idle ? approach(shown, pointer, now) : skip();
                return HasMouseCapture() || picked().has_value() || CRhinoUserInterfaceObject::IsMouseOver(mouse);
            };
            const auto secondary = [&] {
                return picked()
                    .transform(&Pointer_hit::part)
                    .and_then([&](Part part) { return shown.part_of(part); })
                    .transform([](const Held_row<rhino_part>& held) { return held.row.get().secondary.count != 0U; })
                    .value_or(false);
            };
            switch (mouse.MouseButton()) {
            case CRhinoMouseCallback::no_mouse_button:
            case CRhinoMouseCallback::left_mouse_button:
                return primary();
            case CRhinoMouseCallback::right_mouse_button:
                return secondary();
            case CRhinoMouseCallback::middle_mouse_button:
            case CRhinoMouseCallback::x_mouse_button:
                return false;
            }
            return false;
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

auto Canvas::OnMouseEnter(const CRhinoMouseEventArgs& mouse) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    on_pointer(overlay_, mouse, now, skip, [&](Overlay& overlay, const CRhinoViewport& viewport, const Pointer_position& pointer) {
        std::ranges::for_each(hover_in(overlay, hovered_, hit(overlay, viewport, pointer, now), now), [this](const Hover& hover) { show(*this, hover); });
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
            const bool dragging = shown.gesture.visit(values::Overloaded{
                [](const values::One_of<Pressing, Solving> auto&) static { return true; },
                [](const values::One_of<std::monostate, Waiting, Running, Stepping> auto&) static { return false; }
            });
            const auto release = [&] { abandon(shown, shown.gesture, now); };
            !HasMouseCapture() && dragging ? release() : skip();
            std::ranges::for_each(hover_in(shown, hovered_, std::nullopt, now), [this](const Hover& hover) { show(*this, hover); });
        });
    });
}

auto Canvas::enter(CRhinoDoc& document, Direction direction, scene::Clock::time_point now) -> bool {
    return values::contain(false, [&] {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const ON_UUID viewport = active_viewport(document);
        const auto entry = values::borrowed(overlay.get()).and_then([&](const Overlay& shown) { return next_of(stops_of(shown, viewport), std::nullopt, direction); });
        std::ranges::for_each(entry, [&](Part part) {
            overlay->last_at = now;
            take_focus(*overlay, document, part, CRhinoUserInterfaceObject::FocusReason::Navigation, now);
        });
        return entry.has_value();
    });
}

auto Canvas::OnMouseDown(const CRhinoMouseEventArgs& mouse) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    on_pointer(
        overlay_,
        mouse,
        now,
        [&] { CRhinoUserInterfaceObject::OnMouseDown(mouse); },
        [&](Overlay& overlay, const CRhinoViewport& viewport, const Pointer_position& pointer) {
            std::ranges::for_each(values::borrowed(mouse.Document()), [&](CRhinoDoc& document) { handle_mouse_down(overlay, document, viewport, mouse, pointer, hit(overlay, viewport, pointer, now), now); });
        });
}

auto Canvas::OnMouseMove(const CRhinoMouseEventArgs& mouse) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    on_pointer(
        overlay_,
        mouse,
        now,
        [&] { CRhinoUserInterfaceObject::OnMouseMove(mouse); },
        [&](Overlay& overlay, const CRhinoViewport& viewport, const Pointer_position& pointer) {
            const auto picked = overlay.gesture.visit<std::optional<Pointer_hit>>(values::Overloaded{
                [](const Solving&) static { return std::nullopt; },
                [&](const values::One_of<std::monostate, Waiting, Running, Pressing, Stepping> auto&) { return hit(overlay, viewport, pointer, now); }
            });
            std::ranges::for_each(handle_mouse_move(overlay, hovered_, mouse, pointer, picked, now), [&](const Hover& hover) {
                show(*this, hover);
                CRhinoUserInterfaceObject::OnMouseLeave(mouse);
                CRhinoUserInterfaceObject::OnMouseEnter(mouse);
            });
        });
}

auto Canvas::OnMouseUp(const CRhinoMouseEventArgs& mouse) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    on_pointer(overlay_, mouse, now, [&] { CRhinoUserInterfaceObject::OnMouseUp(mouse); }, [&](Overlay& overlay, const CRhinoViewport& viewport, const Pointer_position& pointer) {
        handle_mouse_up(overlay, mouse, pointer, hit(overlay, viewport, pointer, now), now);
        const auto picked = hit(overlay, viewport, pointer, now);
        const auto changed = hover_in(overlay, hovered_, picked, now);
        show(*this, changed.or_else([this] { return hovered_.appearance; }).value_or(Hover{.cursor = nil, .tooltip = {}}));
    });
}

auto Canvas::OnMouseDoubleClick(const CRhinoMouseEventArgs& mouse) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    on_pointer(
        overlay_,
        mouse,
        now,
        [&] { CRhinoUserInterfaceObject::OnMouseDoubleClick(mouse); },
        [&](Overlay& overlay, const CRhinoViewport& viewport, const Pointer_position& pointer) {
            std::ranges::for_each(hit(overlay, viewport, pointer, now).transform(&Pointer_hit::part), [&](Part part) { return handle_double_click(overlay, mouse, part, now); });
            last_hit_.reset();
        });
}

auto Canvas::step(const CRhinoMouseEventArgs& mouse, const Scroll& scroll, scene::Clock::time_point now) -> void {
    on_pointer(overlay_, mouse, now, skip, [&](Overlay& shown, const CRhinoViewport& viewport, const Pointer_position& pointer) {
        step_scroll(shown, mouse, hit(shown, viewport, pointer, now).transform(&Pointer_hit::part), scroll, now);
    });
}

auto Canvas::OnMouseWheel(const CRhinoMouseEventArgs& mouse, int delta) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    values::contain([&] {
        const auto phase = scroll_phase_of(NSApp.currentEvent);
        CRhinoUserInterfaceObject::OnMouseWheel(mouse, delta);
        const values::Protected_region region;
        std::ranges::for_each(phase, [&](Scroll_phase reached) { step(mouse, {.distance = static_cast<double>(std::clamp(delta, -1, 1)), .precise = false, .phase = reached}, now); });
    });
}

auto Canvas::OnTrackpadScroll(const CRhinoMouseEventArgs& mouse, float horizontal, float vertical) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    values::contain([&] {
        NSEvent* const event = NSApp.currentEvent;
        const auto phase = scroll_phase_of(event);
        CRhinoUserInterfaceObject::OnTrackpadScroll(mouse, horizontal, vertical);
        const values::Protected_region region;
        const bool wheel = event != nil && event.type == NSEventTypeScrollWheel;
        const bool precise = wheel && event.hasPreciseScrollingDeltas;
        const double distance = precise ? event.scrollingDeltaY : wheel ? event.deltaY : static_cast<double>(vertical);
        std::ranges::for_each(phase, [&](Scroll_phase reached) { step(mouse, {.distance = distance, .precise = precise, .phase = reached}, now); });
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

auto Canvas::OnCharacter(unsigned int character, unsigned int flags) -> bool {
    const auto now = scene::Clock::now();
    return values::contain(false, [&] {
        const values::Protected_region region;
        return CRhinoUserInterfaceObject::OnCharacter(character, flags) || on_key(Key_delivery::character, character, flags, now);
    });
}

auto Canvas::OnKeyDown(unsigned int key, unsigned int flags) -> bool {
    const auto now = scene::Clock::now();
    return values::contain(false, [&] {
        const values::Protected_region region;
        return CRhinoUserInterfaceObject::OnKeyDown(key, flags) || on_key(Key_delivery::key_down, key, flags, now);
    });
}

auto Canvas::on_key(Key_delivery delivery, unsigned int key, unsigned int flags, scene::Clock::time_point now) -> bool {
    const auto owner = overlay_.lock();
    return values::borrowed(owner.get())
        .transform([&](Overlay& shown) {
            const Key_stroke stroke = key_stroke_of(delivery, key, flags, NSApp.currentEvent);
            const auto dispatch = [&] {
                const auto mouse = mouse_at(shown, shown.focus_document);
                return values::borrowed(mouse ? mouse->Document() : nullptr)
                    .transform([&](CRhinoDoc& document) {
                        shown.last_at = now;
                        const auto stage = stage_of(shown.gesture);
                        const bool blocked = stage == Stage::commanded || (stage == Stage::idle && (document.InGet() != nullptr || document.InCommand() > 0));
                        const auto typed = [&] {
                            const bool plain = (stroke.modifiers & ~static_cast<std::uint32_t>(NSEventModifierFlagShift)) == 0U;
                            const bool numeric = std::iswdigit(static_cast<wint_t>(key)) != 0 || std::wstring_view{L"-+.(="}.contains(static_cast<wchar_t>(key));
                            const auto target = shown.gesture.visit(values::Overloaded{
                                [&](const values::One_of<Pressing, Solving, Stepping> auto&) { return held_of(shown.gesture); },
                                [&](const std::monostate&) {
                                    return shown.focus.or_else([&] {
                                        return values::borrowed(mouse->Viewport()).and_then([&](const CRhinoViewport& viewport) {
                                            return hit(shown, viewport, Pointer_position::of(viewport, *mouse), now).transform(&Pointer_hit::part);
                                        });
                                    });
                                },
                                [](const values::One_of<Waiting, Running> auto&) -> std::optional<Part> { return std::nullopt; }
                            });
                            const auto open = [&](Part part) {
                                const auto choose = [&](const Held_row<rhino_part>& row) {
                                    const auto runs = scene::slice(row.rows->readout_runs, row.row.get().readout);
                                    const auto found = std::ranges::find(runs, std::towupper(static_cast<wint_t>(key)), &rhino_readout_run::accelerator);
                                    const auto select = [&] {
                                        auto fields = shown.fields(part);
                                        const auto at = std::ranges::find(fields, found->field.first, [](const Indexed_field& value) { return value.field.component; });
                                        return at != fields.end() && enter_value(shown, document, part, std::nullopt, now, *at);
                                    };
                                    return found != runs.end() && found->field.count != 0U && select();
                                };
                                return numeric ? enter_value(shown, document, part, static_cast<wchar_t>(key), now) : shown.part_of(part).transform(choose).value_or(false);
                            };
                            return delivery == Key_delivery::character && plain && key != 0U && target.transform(open).value_or(false);
                        };
                        return !blocked && (handle_key(shown, document, *mouse, stroke, now) || typed());
                    })
                    .value_or(false);
            };
            const bool used = (stroke.event != nil && shown.consumed_key == stroke.event) || dispatch();
            const auto mark = [&] { shown.consumed_key = stroke.event; };
            used&& stroke.event != nil ? mark() : skip();
            return used;
        })
        .value_or(false);
}

auto Canvas::OnKeyboardFocusChanged(bool focused) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    values::contain([&] {
        CRhinoUserInterfaceObject::OnKeyboardFocusChanged(focused);
        const values::Protected_region region;
        const auto serial = DocumentRuntimeSerialNumber();
        const std::shared_ptr<Overlay> owner = overlay_.lock();
        const unsigned int target = serial != 0U ? serial
                                    : owner != nullptr && owner->focus_document != 0U
                                        ? owner->focus_document
                                        : values::borrowed(RhinoApp().ActiveDoc()).transform([](const CRhinoDoc& active) { return active.RuntimeSerialNumber(); }).value_or(0U);
        track_focus(*this, target, false, focused);
        std::ranges::for_each(values::borrowed(owner.get()), [&](Overlay& overlay) {
            if (!focused && stage_of(overlay.gesture) == Stage::held && !HasMouseCapture()) {
                abandon(overlay, overlay.gesture, now);
            }
            std::ranges::for_each(values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(target)), [&](CRhinoDoc& document) { focus_changed(overlay, document, focused, now); });
        });
    });
}

auto Canvas::AcceptsKeyboardFocus() const -> bool {
    return values::contain(false, [&] {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        return CRhinoUserInterfaceObject::AcceptsKeyboardFocus() || (overlay != nullptr && std::ranges::any_of(overlay->lists(), [](const std::shared_ptr<scene::List>& list) {
            return std::ranges::any_of(scene::indices_of(list->rows->parts), [&](std::uint32_t part) { return eligible(*list, part); });
        }));
    });
}

// --- [OVERLAYS]

Overlay::Overlay(std::weak_ptr<scene::Scene> state, std::weak_ptr<const Overlays> shown, const Binding& bound, scene::Clock::time_point now) noexcept
    : display{std::move(state)}, siblings{std::move(shown)}, binding{bound}, last_at{now} {}

Overlay::~Overlay() noexcept {
    values::contain([this] {
        abandon(*this, gesture, last_at);
        end_entry(*this);
        std::ranges::for_each(values::borrowed(canvas.get()), retire);
    });
}

auto Overlay::attach(const std::shared_ptr<scene::List>& list) -> std::expected<void, values::Rhino_error> {
    const auto existing = std::ranges::find(attached, list, &Attached::list);
    const auto attach_new = [&] {
        values::ensure_slot(attached);
        const auto next = canvas ? canvas : std::make_shared<Canvas>(weak_from_this());
        return values::require(canvas || adopt(binding, next), values::Rhino_error::declined).transform([&] {
            canvas = next;
            attached.push_back({.list = list, .count = 1U});
            ++layout_revision;
        });
    };
    const auto retain = [&] {
        ++existing->count;
        return std::expected<void, values::Rhino_error>{};
    };
    return existing == attached.end() ? attach_new() : retain();
}

auto Overlay::detach(rhino_handle list, std::optional<scene::Clock::time_point> now) -> void {
    const auto found = std::ranges::find(attached, list, [](const Attached& held) { return held.list->handle; });
    const auto release = [&] {
        const auto timestamp = now.value_or(last_at);
        const auto ended = found->list;
        const bool concerned = gesture.visit(values::Overloaded{
            [](const values::One_of<std::monostate, Running> auto&) { return false; },
            [list](const Pressing& pressing) { return pressing.part.list == list; },
            [&ended](const values::One_of<Solving, Stepping> auto& active) { return active.held->list == ended; },
            [list](const Waiting& waiting) { return waiting.drag.list == list; }
        });
        const auto cancel = [&] { abandon(*this, gesture, timestamp); };
        const auto close = [&] { end_entry(*this); };
        concerned ? cancel() : skip();
        focus = focus.and_then([list](Part held) { return held.list == list ? std::nullopt : std::optional{held}; });
        entry != nullptr && entry->target().list == list ? close() : skip();
        std::erase_if(attached, [](const Attached& held) { return held.count == 0U; });
        ++layout_revision;
        gestures::interact(*ended, timestamp, [](scene::Interaction& next) {
            next.hovered.reset();
            next.hover_viewport = 0U;
            next.pointer.reset();
        });
        std::ranges::for_each(values::borrowed(canvas.get()), [&](Canvas& shown) { shown.redefined(*this, timestamp); });
    };
    found != attached.end() && --found->count == 0U ? release() : skip();
}

auto Overlay::shows(const CRhinoViewport& viewport) const -> bool {
    return covers(binding.document, binding.viewport == 0U ? std::span<const unsigned int>{} : std::span<const unsigned int>{&binding.viewport, 1U}, viewport);
}

auto Overlay::list_of(rhino_handle list) const -> std::shared_ptr<scene::List> {
    const auto shown = lists();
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
              const auto finish = [&] {
                  shown->last_at = at;
                  const auto active = held->list;
                  const auto applied = commit(*shown, std::move(held), at);
                  const auto redraw = [&] { scene::redraw(*active); };
                  applied ? skip() : redraw();
              };
              shown ? finish() : skip();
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
        const auto original = values::borrowed(CRhinoViewport::FromRuntimeSerialNumber(bound.viewport));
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
        overlay_->focus = overlay_->focus.and_then([this](Part held) { return held.list == list() && !overlay_->part_of(held) ? std::nullopt : std::optional{held}; });
        const bool stale = overlay_->entry != nullptr && overlay_->entry->target().list == list() && !overlay_->part_of(overlay_->entry->target());
        const auto close = [this] { end_entry(*overlay_); };
        stale ? close() : skip();
        std::ranges::for_each(values::borrowed(overlay_->entry.get()), [this](Entry& shown) { shown.restyle(overlay_->last_at); });
        ++overlay_->layout_revision;
        std::ranges::for_each(values::borrowed(overlay_->canvas.get()), [&](Canvas& canvas) { canvas.redefined(*overlay_, now); });
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FOCUS]

auto track_focus(const CRhinoUserInterfaceObject& object, unsigned int document, bool entering, bool focused) noexcept -> void {
    auto& current = active_focus();
    const auto record = [&] noexcept { current = Active_focus{.object = std::cref(object), .document = document, .entering = entering}; };
    const auto clear = [&] noexcept { current.reset(); };
    focused ? record() : (current && &current->object.get() == &object ? clear() : skip());
}

auto focused_input(unsigned int document) -> std::optional<Focused_input> {
    auto& current = active_focus();
    const auto clear = [&current] { current.reset(); };
    current && !current->object.get().HasKeyboardFocus() ? clear() : skip();
    return current.transform([document](const Active_focus& held) {
        const bool same = held.document == document;
        return Focused_input{.focused = same, .entering = same && held.entering};
    });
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
