#include "rhino/interactive/hosts/overlay.hpp"

#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>
#include <boost/scope/scope_exit.hpp>
#include <boost/scope/scope_fail.hpp>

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
#include <vector>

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

auto active_focus() noexcept -> std::optional<Active_focus>& {
    [[clang::no_destroy]] static std::optional<Active_focus> current;
    return current;
}

auto on_pointer(
    const std::weak_ptr<Overlay>& overlay, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now, std::invocable auto built_in, std::invocable<Overlay&, const CRhinoViewport&> auto work)
    -> void {
    values::contain([&] {
        const values::Protected_region region;
        std::invoke(built_in);
        const auto owner = overlay.lock();
        const CRhinoDisplayPipeline* const pipeline = mouse.Pipeline();
        const CRhinoViewport* const viewport = pipeline == nullptr ? mouse.Viewport() : pipeline->GetRhinoVP();
        const auto run_work = [&](const CRhinoViewport& view) {
            owner->last_at = now;
            owner->pointer = Pointer_position{.viewport = view.RuntimeSerialNumber(), .at = mouse.MousePositionLP(), .device = mouse.MousePositionDP()};
            std::invoke(work, *owner, view);
        };
        owner != nullptr&& viewport != nullptr && owner->shows(*viewport) ? run_work(*viewport) : skip();
    });
}

auto focus_changed(Overlay& overlay, CRhinoDoc& document, bool focused, scene::Clock::time_point now) -> void {
    overlay.last_at = now;
    const std::optional<Part> inside = overlay.focus.and_then([&](Part focus) {
        const bool owned = std::ranges::any_of(overlay.targets, [&](const Target& target) {
            const std::shared_ptr<scene::List> list = overlay.list_of(target.list);
            return list != nullptr && target.list == focus.list && owns(*list->rows, target, focus.part);
        });
        return owned ? std::optional{focus} : std::nullopt;
    });
    const auto enter_stop = [&] {
        const Direction direction = (gestures::modifiers() & NSEventModifierFlagShift) == 0U ? Direction::forward : Direction::backward;
        std::ranges::for_each(next_of(stops_of(overlay), std::nullopt, direction), [&](Part part) { take_focus(overlay, document, part, CRhinoUserInterfaceObject::KeyboardFocusReason(), now); });
    };
    const auto clear_stop = [&] {
        std::ranges::for_each(inside, [&](Part part) {
            overlay.focus.reset();
            overlay.with_list(part.list, [now](scene::List& shown) { gestures::interact(shown, now, [](scene::Interaction& next) { next.focused.reset(); }); });
        });
    };
    focused ? (inside ? skip() : enter_stop()) : clear_stop();
}

auto layout(Overlay& overlay) -> void {
    overlay.targets = overlay.lists | std::views::transform([](const std::shared_ptr<scene::List>& list) {
        return Target{.list = list->handle, .parts = {.first = 0U, .count = static_cast<std::uint32_t>(list->rows->parts.size())}};
    }) | std::ranges::to<std::vector>();
    overlay.layout_revision += 1U;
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
        const auto drawn = [&](const Target& target) {
            const std::shared_ptr<scene::List> list = shown.list_of(target.list);
            const CRhinoViewport* const viewport = pipeline.GetRhinoVP();
            return list != nullptr && (viewport == nullptr || !waits(shown, *list, *viewport));
        };
        std::ranges::for_each(shown.targets | std::views::filter(drawn), [&](const Target& target) {
            std::ranges::for_each(scene::access_of(shown.display, target.list), [&](const scene::List_access& access) { access.draw(pipeline, selection_of(target), now); });
        });
    });
}

auto Canvas::Draw(CRhinoDisplayPipeline& pipeline) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    values::contain([&] { pipeline.RequiresCompleteDraw() || pipeline.IsPrinting() || pipeline.InViewCapture() ? skip() : draw(pipeline, now); });
}

auto Canvas::hit(const Overlay& owner, const CRhinoMouseEventArgs& mouse) -> std::optional<Part> {
    const auto pick = [&] {
        const Mouse_key key{
            .revision = std::ranges::fold_left(owner.targets,
                owner.layout_revision,
                [&](std::uint64_t digest, const Target& target) {
                    const std::shared_ptr<scene::List> list = owner.list_of(target.list);
                    return scene::mixed(digest, list == nullptr ? 0U : list->revision);
                }),
            .viewport = values::borrowed(mouse.Viewport()).transform([](const CRhinoViewport& viewport) { return viewport.RuntimeSerialNumber(); }).value_or(0U),
            .frame = CRhinoDisplayPipeline::DrawFrameBufferSerialNumber(),
            .at = mouse.MousePositionDP()
        };
        return scene::current(last_hit_, key, [&](const Mouse_key&) { return locate_in(owner, mouse); }).part;
    };
    const bool solving =
        owner.gesture.visit(values::Overloaded{[](const Solving&) { return true; }, [](const values::One_of<std::monostate, Waiting, Running, Pressing, Stepping> auto&) { return false; }});
    return last_hit_ && solving ? last_hit_->part : pick();
}

auto Canvas::IsMouseOver(const CRhinoMouseEventArgs& mouse) -> bool {
    const scene::Clock::time_point now = scene::Clock::now();
    return values::contain(false, [&] {
        const std::shared_ptr<Overlay> owner = overlay_.lock();
        const auto check = [&](Overlay& shown) {
            const auto found = hit(shown, mouse);
            const auto primary = [&] {
                const auto reveal = [&] { approach(shown, mouse, now); };
                stage_of(shown.gesture) == Stage::idle ? reveal() : skip();
                return found.has_value() || CRhinoUserInterfaceObject::IsMouseOver(mouse);
            };
            const auto secondary = [&] {
                return found.and_then([&](Part part) { return shown.part_of(part); }).transform([](const Held_row<rhino_part>& held) { return held.row.get().secondary.count != 0U; }).value_or(false);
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
        return owner != nullptr && stage_of(owner->gesture) != Stage::commanded && check(*owner);
    });
}

auto Canvas::CameraDepth(const ON_Plane& camera) const -> double {
    const scene::Clock::time_point now = scene::Clock::now();
    return values::contain(ON_UNSET_VALUE, [&] {
        const std::shared_ptr<Overlay> owner = overlay_.lock();
        const auto depth = [&](const Overlay& shown) {
            return std::ranges::fold_left(shown.targets, CRhinoUserInterfaceObject::CameraDepth(camera), [&](double nearest, const Target& target) {
                const std::shared_ptr<scene::List> list = shown.list_of(target.list);
                double closest = ON_UNSET_VALUE;
                double farthest = ON_UNSET_VALUE;
                const bool measured = list != nullptr && camera.GetDistanceToBoundingBox(scene::bounds_of(*list, std::nullopt, now), &closest, &farthest);
                return measured && (!ON_IsValid(nearest) || closest < nearest) ? closest : nearest;
            });
        };
        return owner == nullptr ? CRhinoUserInterfaceObject::CameraDepth(camera) : depth(*owner);
    });
}

auto Canvas::OnMouseEnter(const CRhinoMouseEventArgs& mouse) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    on_pointer(
        overlay_, mouse, now, [&] { CRhinoUserInterfaceObject::OnMouseEnter(mouse); }, [&](Overlay& overlay, const CRhinoViewport&) { return hover_in(overlay, hovered_, hit(overlay, mouse), now); });
}

auto Canvas::OnMouseLeave(const CRhinoMouseEventArgs& mouse) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    values::contain([&] {
        const values::Protected_region region;
        CRhinoUserInterfaceObject::OnMouseLeave(mouse);
        const auto owner = overlay_.lock();
        std::ranges::for_each(values::borrowed(owner.get()), [&](Overlay& shown) {
            shown.last_at = now;
            return hover_in(shown, hovered_, std::nullopt, now);
        });
    });
}

auto Canvas::enter(CRhinoDoc& document, Direction direction, scene::Clock::time_point now) -> bool {
    return values::contain(false, [&] {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const auto entry = values::borrowed(overlay.get()).and_then([&](const Overlay& shown) { return next_of(stops_of(shown), std::nullopt, direction); });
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
        [&](Overlay& overlay, const CRhinoViewport& viewport) {
            std::ranges::for_each(values::borrowed(mouse.Document()), [&](CRhinoDoc& document) { handle_mouse_down(overlay, document, viewport, mouse, hit(overlay, mouse), now); });
        });
}

auto Canvas::OnMouseMove(const CRhinoMouseEventArgs& mouse) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    on_pointer(
        overlay_,
        mouse,
        now,
        [&] { CRhinoUserInterfaceObject::OnMouseMove(mouse); },
        [&](Overlay& overlay, const CRhinoViewport&) {
            std::ranges::for_each(handle_mouse_move(overlay, hovered_, mouse, hit(overlay, mouse), now), [&](const Hover&) {
                CRhinoUserInterfaceObject::OnMouseLeave(mouse);
                CRhinoUserInterfaceObject::OnMouseEnter(mouse);
            });
        });
}

auto Canvas::OnMouseUp(const CRhinoMouseEventArgs& mouse) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    on_pointer(overlay_, mouse, now, [&] { CRhinoUserInterfaceObject::OnMouseUp(mouse); }, [&](Overlay& overlay, const CRhinoViewport&) { handle_mouse_up(overlay, mouse, now); });
}

auto Canvas::OnMouseDoubleClick(const CRhinoMouseEventArgs& mouse) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    on_pointer(
        overlay_,
        mouse,
        now,
        [&] { CRhinoUserInterfaceObject::OnMouseDoubleClick(mouse); },
        [&](Overlay& overlay, const CRhinoViewport&) {
            std::ranges::for_each(hit(overlay, mouse), [&](Part part) { return handle_double_click(overlay, mouse, part, now); });
            last_hit_.reset();
        });
}

auto Canvas::step(const CRhinoMouseEventArgs& mouse, const Scroll& scroll, scene::Clock::time_point now) -> void {
    const auto owner = overlay_.lock();
    std::ranges::for_each(values::borrowed(owner.get()), [&](Overlay& shown) {
        shown.last_at = now;
        step_scroll(shown, mouse, hit(shown, mouse), scroll, now);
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
                        const bool navigated = std::ranges::any_of(shown.lists, [](const std::shared_ptr<scene::List>& list) { return list->interaction.focused.has_value(); });
                        const bool blocked =
                            stage_of(shown.gesture) == Stage::commanded || (stage_of(shown.gesture) == Stage::idle && (document.InGet() != nullptr || (document.InCommand() > 0 && !navigated)));
                        const auto typed = [&] {
                            const bool plain = (stroke.modifiers & ~static_cast<std::uint32_t>(NSEventModifierFlagShift)) == 0U;
                            const bool numeric = std::iswdigit(static_cast<wint_t>(key)) != 0 || std::wstring_view{L"-+.(="}.contains(static_cast<wchar_t>(key));
                            const auto target = shown.gesture.visit(values::Overloaded{
                                [&](const values::One_of<Pressing, Solving, Stepping> auto&) { return held_of(shown.gesture); },
                                [&](const std::monostate&) { return shown.focus.or_else([&] { return hit(shown, *mouse); }); },
                                [](const values::One_of<Waiting, Running> auto&) -> std::optional<Part> { return std::nullopt; }
                            });
                            const auto open = [&](Part part) {
                                const auto choose = [&](const Held_row<rhino_part>& row) {
                                    const auto runs = scene::slice(row.rows->readout_runs, row.row.get().readout);
                                    const auto found = std::ranges::find(runs, std::towupper(static_cast<wint_t>(key)), &rhino_readout_run::accelerator);
                                    const auto select = [&] {
                                        const auto fields = fields_of(shown, part);
                                        const auto at = std::ranges::find(fields, found->field.first, &scene::Field::component);
                                        return at != fields.end() && enter_value(shown, document, part, std::nullopt, now, static_cast<std::size_t>(at - fields.begin()));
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
            std::ranges::for_each(values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(target)), [&](CRhinoDoc& document) { focus_changed(overlay, document, focused, now); });
        });
    });
}

auto Canvas::AcceptsKeyboardFocus() const -> bool {
    return values::contain(false, [&] {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        return CRhinoUserInterfaceObject::AcceptsKeyboardFocus() || (overlay != nullptr && std::ranges::any_of(overlay->targets, [&overlay](const Target& target) {
            const std::shared_ptr<scene::List> list = overlay->list_of(target.list);
            return list != nullptr && std::ranges::any_of(scene::indices_of(target.parts), [&](std::uint32_t part) { return eligible(*list, target, part); });
        }));
    });
}

// --- [OVERLAYS]

Overlay::Overlay(std::weak_ptr<scene::Scene> state, std::weak_ptr<const Overlays> shown, const Binding& bound, scene::Clock::time_point now) noexcept
    : display{std::move(state)}, siblings{std::move(shown)}, binding{bound}, last_at{now} {}

Overlay::~Overlay() noexcept {
    values::contain([this] {
        end_entry(*this);
        std::ranges::for_each(values::borrowed(canvas.get()), retire);
    });
}

auto Overlay::attach(const std::shared_ptr<scene::List>& list) -> std::expected<void, values::Rhino_error> {
    values::ensure_slot(lists);
    const auto made = canvas == nullptr ? std::make_shared<Canvas>(weak_from_this()) : nullptr;
    auto previous_targets = targets;
    return values::require(made == nullptr || adopt(binding, made), values::Rhino_error::declined).transform([&] {
        auto previous_canvas = canvas;
        canvas = made == nullptr ? previous_canvas : made;
        lists.push_back(list);
        const auto rollback = boost::scope::make_scope_fail([&] {
            lists.pop_back();
            targets = std::move(previous_targets);
            canvas = std::move(previous_canvas);
            std::ranges::for_each(values::borrowed(made.get()), retire);
        });
        layout(*this);
    });
}

auto Overlay::detach(rhino_handle list, std::optional<scene::Clock::time_point> now) -> void {
    const scene::Clock::time_point timestamp = now.value_or(last_at);
    const std::shared_ptr<scene::List> ended = list_of(list);
    const bool concerned = gesture.visit(values::Overloaded{
        [](const values::One_of<std::monostate, Running> auto&) { return false; },
        [list](const Pressing& pressing) { return pressing.part.list == list; },
        [&ended](const values::One_of<Solving, Stepping> auto& active) { return active.held->list == ended; },
        [&](const Waiting& waiting) {
            return waiting.visit(values::Overloaded{
                [](const Raising&) { return false; },
                [list](const Dragging& dragging) { return dragging.list == list; },
                [&ended](const Committing& committing) { return committing.held->list == ended; }
            });
        }
    });
    const auto cancel = [&] { abandon(*this, gesture, timestamp); };
    const auto close = [&] { end_entry(*this); };
    concerned ? cancel() : skip();
    focus = focus.and_then([list](Part held) { return held.list == list ? std::nullopt : std::optional{held}; });
    entry != nullptr && entry->target().list == list ? close() : skip();
    std::erase(lists, ended);
    layout(*this);
}

auto Overlay::shows(const CRhinoViewport& viewport) const -> bool {
    return covers(binding.document, binding.viewport == 0U ? std::span<const unsigned int>{} : std::span<const unsigned int>{&binding.viewport, 1U}, viewport);
}

auto Overlay::list_of(rhino_handle list) const -> std::shared_ptr<scene::List> {
    const auto found = std::ranges::find(lists, list, [](const std::shared_ptr<scene::List>& held) { return held->handle; });
    return found == lists.end() ? nullptr : *found;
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
              std::ranges::for_each(values::borrowed(shown.get()), [&](Overlay& owner) {
                  owner.last_at = at;
                  return mouse_at(owner, held->document).transform([&](const CRhinoMouseEventArgs& mouse) { return run(owner, mouse, Committing{.held = std::move(held)}, at); });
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
        const auto original = values::borrowed(CRhinoViewport::FromRuntimeSerialNumber(bound.viewport));
        return (port && port->RuntimeSerialNumber() == bound.viewport) || (view && view->ActiveViewport().RuntimeSerialNumber() == bound.viewport)
               || (original && ON_UuidCompare(original->VP().ViewportId(), pipeline.VP().ViewportId()) == 0);
    };
    return (bound.document == CRhinoDoc::NullRuntimeSerialNumber || document == bound.document) && (bound.viewport == 0U || viewport_matches());
}

auto Attachment::shows(const CRhinoViewport& viewport) const -> bool {
    return values::contain(false, [this, &viewport] { return overlay_->shows(viewport); });
}

auto Attachment::redefined() -> void {
    values::contain([this] {
        overlay_->focus = overlay_->focus.and_then([this](Part held) { return held.list == list() && !overlay_->part_of(held) ? std::nullopt : std::optional{held}; });
        const bool stale = overlay_->entry != nullptr && overlay_->entry->target().list == list() && !overlay_->part_of(overlay_->entry->target());
        const auto close = [this] { end_entry(*overlay_); };
        stale ? close() : skip();
        std::ranges::for_each(values::borrowed(overlay_->entry.get()), [this](Entry& shown) { shown.restyle(overlay_->last_at); });
        layout(*overlay_);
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
