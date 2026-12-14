#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>
#include <boost/scope/scope_exit.hpp>
#include <boost/scope/scope_fail.hpp>

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/main_thread.hpp"
#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"
#include "rhino/interactive/gestures/drags.hpp"
#include "rhino/interactive/hosts.h"
#include "rhino/interactive/hosts/overlay/cells.hpp"
#include "rhino/interactive/hosts/overlay/interactions.hpp"
#include "rhino/interactive/hosts/overlay/overlay.hpp"
#include "rhino/interactive/hosts/overlay/panels.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"

namespace rasm::rhino::ui {

// --- [SERVICES] ------------------------------------------------------------------------

// --- [OBJECTS]

template <std::derived_from<CRhinoUserInterfaceObject> Base>
Defined_user_interface_object<Base>::Defined_user_interface_object(std::weak_ptr<Overlay> overlay) noexcept
    : overlay_{std::move(overlay)} {
    this->SetReceivesTrackpadScrollEvents(true);
    this->SetReceivesMouseWheelEvents(true);
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::draw(CRhinoDisplayPipeline& pipeline, scene::Clock::time_point now) -> void {
    Base::Draw(pipeline);
    const std::shared_ptr<Overlay> owner = overlay_.lock();
    std::ranges::for_each(borrowed(owner.get()), [&](Overlay& shown) {
        shown.last_at = now;
        const auto port = port_of(pipeline);
        std::ranges::for_each(targets(), [&](const Target& target) {
            std::ranges::for_each(scene::access_of(shown.display, target.list), [&](const scene::List_access& access) { access.draw(pipeline, selection_of(target, port), now); });
        });
    });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::Draw(CRhinoDisplayPipeline& pipeline) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    contain([&] { draw(pipeline, now); });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::port_at(const CRhinoMouseEventArgs& mouse) const -> std::optional<ON_4iRect> {
    const CRhinoDisplayPipeline* const pipeline = mouse.Pipeline();
    return borrowed(pipeline).and_then([this](const CRhinoDisplayPipeline& drawn) { return port_of(drawn); });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::hit(const Overlay& owner, const CRhinoMouseEventArgs& mouse, std::span<const Target> current, std::optional<ON_4iRect> port) -> std::optional<Part> {
    const auto viewport = mouse.Viewport() == nullptr ? 0U : mouse.Viewport()->RuntimeSerialNumber();
    const auto frame = CRhinoDisplayPipeline::DrawFrameBufferSerialNumber();
    const ON_2fPoint at = mouse.MousePositionDP();
    const auto revision = std::ranges::fold_left(current, owner.layout_revision, [&](std::uint64_t key, const Target& target) {
        const std::shared_ptr<scene::List> list = owner.list_of(target.list);
        return (key * 1099511628211ULL) ^ (list == nullptr ? 0U : list->revision);
    });
    const bool same = last_hit_ && last_hit_->viewport == viewport && last_hit_->frame == frame && last_hit_->at == at && last_hit_->revision == revision;
    last_hit_ = same ? last_hit_ : std::optional{Mouse_hit{.viewport = viewport, .frame = frame, .revision = revision, .at = at, .part = locate_in(owner, mouse, current, port)}};
    return last_hit_->part;
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::IsMouseOver(const CRhinoMouseEventArgs& mouse) -> bool {
    return contain(false, [&] {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        return overlay != nullptr && stage_of(overlay->gesture) != Stage::commanded && !covered(*overlay, mouse)
               && (Base::IsMouseOver(mouse) || hit(*overlay, mouse, targets(), port_at(mouse)).has_value());
    });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::CameraDepth(const ON_Plane& camera) const -> double {
    const scene::Clock::time_point now = scene::Clock::now();
    return contain(ON_UNSET_VALUE, [&] {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        return std::ranges::fold_left(
            targets() | std::views::filter([&overlay](const Target& target) { return overlay != nullptr && !target.cell; }), Base::CameraDepth(camera), [&](double nearest, const Target& target) {
                const std::shared_ptr<scene::List> list = overlay->list_of(target.list);
                double closest = ON_UNSET_VALUE;
                double farthest = ON_UNSET_VALUE;
                const bool measured = list != nullptr && camera.GetDistanceToBoundingBox(scene::bounds_of(*list, std::nullopt, now), &closest, &farthest);
                return measured && (!ON_IsValid(nearest) || closest < nearest) ? closest : nearest;
            });
    });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::on_pointer(const CRhinoMouseEventArgs& mouse,
    scene::Clock::time_point now,
    std::invocable auto built_in,
    std::invocable<Overlay&, const CRhinoViewport&, std::optional<ON_4iRect>> auto work) -> void {
    contain([&] {
        const Protected_region region;
        std::invoke(built_in);
        const auto owner = overlay_.lock();
        const CRhinoDisplayPipeline* const pipeline = mouse.Pipeline();
        const CRhinoViewport* const viewport = pipeline == nullptr ? mouse.Viewport() : pipeline->GetRhinoVP();
        std::ranges::for_each(borrowed(owner && viewport != nullptr && owner->shows(*viewport) ? viewport : nullptr), [&](const CRhinoViewport& view) {
            owner->last_at = now;
            owner->pointer = Pointer_position{.viewport = view.RuntimeSerialNumber(), .at = mouse.MousePositionLP(), .device = mouse.MousePositionDP()};
            std::invoke(work, *owner, view, port_at(mouse));
        });
    });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::OnMouseEnter(const CRhinoMouseEventArgs& mouse) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    on_pointer(
        mouse, now, [&] { Base::OnMouseEnter(mouse); }, [&](Overlay& overlay, const CRhinoViewport&, std::optional<ON_4iRect> port) {
            const auto owned = targets();
            hover_in(overlay, *this, hovered_, owned, hit(overlay, mouse, owned, port), now);
        });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::OnMouseLeave(const CRhinoMouseEventArgs& mouse) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    contain([&] {
        const Protected_region region;
        Base::OnMouseLeave(mouse);
        const auto owner = overlay_.lock();
        std::ranges::for_each(borrowed(owner.get()), [&](Overlay& shown) {
            shown.last_at = now;
            hover_in(shown, *this, hovered_, targets(), std::nullopt, now);
        });
    });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::enter(CRhinoDoc& document, Direction direction, scene::Clock::time_point now) -> bool {
    return contain(false, [&] {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const auto entry = borrowed(overlay.get()).and_then([&](const Overlay& shown) { return next_of(stops_of(shown, targets()), std::nullopt, direction); });
        std::ranges::for_each(entry, [&](Part part) {
            overlay->last_at = now;
            take_focus(*overlay, *this, document, part, CRhinoUserInterfaceObject::FocusReason::Navigation, now);
        });
        return entry.has_value();
    });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::OnMouseDown(const CRhinoMouseEventArgs& mouse) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    on_pointer(
        mouse, now, [&] { Base::OnMouseDown(mouse); }, [&](Overlay& overlay, const CRhinoViewport& viewport, std::optional<ON_4iRect> port) {
            std::ranges::for_each(
                borrowed(mouse.Document()), [&](CRhinoDoc& document) { handle_mouse_down(overlay, *this, document, viewport, mouse, hit(overlay, mouse, targets(), port), now); });
        });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::OnMouseMove(const CRhinoMouseEventArgs& mouse) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    on_pointer(
        mouse, now, [&] { Base::OnMouseMove(mouse); }, [&](Overlay& overlay, const CRhinoViewport&, std::optional<ON_4iRect> port) {
            const auto owned = targets();
            const auto found = overlay.gesture.visit<std::optional<Part>>(Overloaded{
                [](const Solving&) { return std::nullopt; },
                [&](const auto&) { return hit(overlay, mouse, owned, port); },
            });
            const bool moved = handle_mouse_move(overlay, *this, hovered_, owned, mouse, found, now);
            std::ranges::for_each(borrowed(moved ? &mouse : nullptr), [this](const CRhinoMouseEventArgs& event) {
                Base::OnMouseLeave(event);
                Base::OnMouseEnter(event);
            });
        });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::OnMouseUp(const CRhinoMouseEventArgs& mouse) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    on_pointer(
        mouse,
        now,
        [&] { Base::OnMouseUp(mouse); },
        [&](Overlay& overlay, const CRhinoViewport&, std::optional<ON_4iRect> port) { handle_mouse_up(overlay, mouse, targets(), port, now); });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::OnMouseDoubleClick(const CRhinoMouseEventArgs& mouse) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    on_pointer(
        mouse, now, [&] { Base::OnMouseDoubleClick(mouse); }, [&](Overlay& overlay, const CRhinoViewport&, std::optional<ON_4iRect> port) {
            const bool entered = borrowed(mouse.Document())
                                     .and_then([&](CRhinoDoc& document) {
                                         return hit(overlay, mouse, targets(), port).transform([&](Part found) { return handle_double_click(overlay.shared_from_this(), document, found, now); });
                                     })
                                     .value_or(false);
            last_hit_ = entered ? std::nullopt : last_hit_;
        });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::step(const CRhinoMouseEventArgs& mouse, const Scroll& scroll, NSEvent* event, scene::Clock::time_point now) -> void {
    const auto owner = overlay_.lock();
    const bool coasting = event != nil && event.type == NSEventTypeScrollWheel && event.momentumPhase != NSEventPhaseNone;
    std::ranges::for_each(borrowed(coasting ? nullptr : owner.get()), [&](Overlay& shown) {
        shown.last_at = now;
        const auto port = port_at(mouse);
        step_scroll(shown, mouse, hit(shown, mouse, targets(), port), port, scroll, now);
    });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::OnMouseWheel(const CRhinoMouseEventArgs& mouse, int delta) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    contain([&] {
        NSEvent* const event = NSApp.currentEvent;
        Base::OnMouseWheel(mouse, delta);
        const Protected_region region;
        step(mouse, {.distance = static_cast<double>(std::clamp(delta, -1, 1)), .precise = false, .phase = scroll_phase_of(event)}, event, now);
    });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::OnTrackpadScroll(const CRhinoMouseEventArgs& mouse, float horizontal, float vertical) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    contain([&] {
        NSEvent* const event = NSApp.currentEvent;
        Base::OnTrackpadScroll(mouse, horizontal, vertical);
        const Protected_region region;
        const bool wheel = event != nil && event.type == NSEventTypeScrollWheel;
        const bool precise = wheel && event.hasPreciseScrollingDeltas;
        const double distance = precise ? event.scrollingDeltaY : wheel ? event.deltaY : static_cast<double>(vertical);
        step(mouse, {.distance = distance, .precise = precise, .phase = scroll_phase_of(event)}, event, now);
    });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::OnRunCommand(const CRhinoCommandContext& context, const CRhinoMouseEventArgs& mouse) -> CRhinoCommand::result {
    const scene::Clock::time_point now = scene::Clock::now();
    return contain(CRhinoCommand::failure, [&] {
        const Protected_region region;
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const std::shared_ptr<scene::State> state = overlay == nullptr ? nullptr : overlay->display.lock();
        CRhinoDoc* const document = context.Document();
        const auto handled = borrowed(overlay && state && document ? document : nullptr).and_then([&](CRhinoDoc& target) {
            overlay->last_at = now;
            return handle_run_command(*overlay, *state, target, mouse, now);
        });
        return handled ? *handled : Base::OnRunCommand(context, mouse);
    });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::OnCharacter(unsigned int character, unsigned int flags) -> bool {
    const auto now = scene::Clock::now();
    return contain(false, [&] {
        const Protected_region region;
        return Base::OnCharacter(character, flags) || on_key(Key_delivery::character, character, flags, now);
    });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::OnKeyDown(unsigned int key, unsigned int flags) -> bool {
    const auto now = scene::Clock::now();
    return contain(false, [&] {
        const Protected_region region;
        return Base::OnKeyDown(key, flags) || on_key(Key_delivery::key_down, key, flags, now);
    });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::on_key(Key_delivery delivery, unsigned int key, unsigned int flags, scene::Clock::time_point now) -> bool {
    const auto owner = overlay_.lock();
    return borrowed(owner.get())
        .and_then([&](Overlay& shown) {
            const auto dispatch = [&](const Key_stroke& stroke) {
                const auto mouse = mouse_at(shown, shown.focus_document);
                return borrowed(mouse ? mouse->Document() : nullptr)
                    .transform([&](CRhinoDoc& document) {
                        shown.last_at = now;
                        const bool used = handle_key(shown, *this, document, targets(), *mouse, stroke, now);
                        const bool typed = !used && delivery == Key_delivery::character && key >= '0' && key <= '9' && stroke.modifiers == 0U && shown.focus && stage_of(shown.gesture) == Stage::idle;
                        return used || (typed && enter_value(owner, document, shown.focus->part, now, static_cast<wchar_t>(key)));
                    })
                    .value_or(false);
            };
            return key_stroke_of(delivery, key, flags, NSApp.currentEvent).transform([&](const Key_stroke& stroke) {
                const bool used = (stroke.event != nil && shown.consumed_key == stroke.event) || dispatch(stroke);
                shown.consumed_key = used && stroke.event != nil ? stroke.event : shown.consumed_key;
                return used;
            });
        })
        .value_or(false);
}

namespace {

auto focus_changed(Overlay& overlay, Focusable& self, CRhinoDoc& document, std::span<const Target> held, bool focused, scene::Clock::time_point now) -> void {
    overlay.last_at = now;
    const std::optional<Part> inside = overlay.focus.and_then([&](const Focus& focus) {
        const bool owned = std::ranges::any_of(held, [&](const Target& target) {
            const std::shared_ptr<scene::List> list = overlay.list_of(target.list);
            return list != nullptr && target.list == focus.part.list && owns(*list->rows, target, focus.part.part);
        });
        return owned ? std::optional{focus.part} : std::nullopt;
    });
    const Direction direction = (input::modifiers() & NSEventModifierFlagShift) == 0U ? Direction::forward : Direction::backward;
    const std::optional<Part> entry = focused && !inside ? next_of(stops_of(overlay, held), std::nullopt, direction) : std::nullopt;
    std::ranges::for_each(entry, [&](Part part) { take_focus(overlay, self, document, part, CRhinoUserInterfaceObject::KeyboardFocusReason(), now); });
    std::ranges::for_each(!focused ? inside : std::nullopt, [&](Part part) {
        overlay.focus.reset();
        overlay.with_list(part.list, [now](scene::List& shown) { update_interaction(shown, now, [](scene::Interaction& next) { next.focused.reset(); }); });
    });
}

}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::OnKeyboardFocusChanged(bool focused) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    contain([&] {
        Base::OnKeyboardFocusChanged(focused);
        const Protected_region region;
        const auto serial = this->DocumentRuntimeSerialNumber();
        const std::shared_ptr<Overlay> owner = overlay_.lock();
        std::ranges::for_each(borrowed(owner.get()), [&](Overlay& overlay) {
            overlay.shortcuts = !focused ? nullptr : overlay.shortcuts != nullptr ? std::move(overlay.shortcuts) : std::make_unique<Shortcuts>(overlay_);
            std::ranges::for_each(borrowed(CRhinoDoc::FromRuntimeSerialNumber(serial == 0U ? overlay.focus_document : serial)),
                [&](CRhinoDoc& document) { focus_changed(overlay, *this, document, targets(), focused, now); });
        });
    });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::AcceptsKeyboardFocus() const -> bool {
    return contain(false, [&] {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        return Base::AcceptsKeyboardFocus() || (overlay != nullptr && std::ranges::any_of(targets(), [&overlay](const Target& target) {
            const std::shared_ptr<scene::List> list = overlay->list_of(target.list);
            return list != nullptr && std::ranges::any_of(scene::indices_of(target.parts), [&](std::uint32_t part) { return eligible(*list, target, part); });
        }));
    });
}

template class Defined_user_interface_object<CRhinoUserInterfaceObject>;

template class Defined_user_interface_object<CRhinoUserInterfaceLabel>;

namespace {

class Canvas final : public Defined_user_interface_object<CRhinoUserInterfaceObject> {
public:
    using Defined_user_interface_object::Defined_user_interface_object;

    auto covered(const Overlay& overlay, const CRhinoMouseEventArgs& mouse) const -> bool override { return claims(overlay, mouse); }

    auto targets() const -> std::span<const Target> override {
        const auto shown = this->overlay();
        return shown == nullptr ? std::span<const Target>{} : std::span<const Target>{shown->targets};
    }

    auto port_of(const CRhinoDisplayPipeline&) const -> std::optional<ON_4iRect> override { return std::nullopt; }
};

}

// --- [OVERLAYS]

Overlay::Overlay(std::weak_ptr<scene::State> state, const Binding& bound, scene::Clock::time_point now, scene::Clock::time_point boot) noexcept
    : display{std::move(state)}, binding{bound}, last_at{now}, boot_epoch{boot} {}

Overlay::~Overlay() noexcept {
    contain([this] {
        shortcuts.reset();
        std::ranges::for_each(borrowed(canvas.get()), retire);
        std::ranges::for_each(borrowed(typed.get()), retire);
    });
}

auto Overlay::attach(rasm_rhino_handle list) -> std::expected<void, Refusal> {
    ensure_slot(lists);
    const bool fresh = canvas == nullptr;
    const decltype(canvas) shown = fresh ? std::make_shared<Canvas>(weak_from_this()) : canvas;
    auto previous_targets = targets;
    return require(!fresh || adopt(binding, shown), Refusal::declined).transform([&] {
        canvas = shown;
        lists.push_back(list);
        const auto rollback = boost::scope::make_scope_fail([&] {
            lists.pop_back();
            targets = std::move(previous_targets);
            canvas = fresh ? nullptr : shown;
            std::ranges::for_each(borrowed(fresh ? shown.get() : nullptr), retire);
        });
        layout(*this);
    });
}

auto Overlay::detach(rasm_rhino_handle list, std::optional<scene::Clock::time_point> now) -> void {
    const scene::Clock::time_point timestamp = now.value_or(last_at);
    const bool concerned = gesture.visit(Overloaded{
        [](const One_of<std::monostate, Running> auto&) { return false; },
        [list](const Pressing& pressing) { return pressing.part.list == list; },
        [list](const One_of<Solving, Stepping> auto& held) { return held.list == list; },
        [list](const Waiting& waiting) {
            return waiting.visit(Overloaded{
                [](const Raising&) { return false; },
                [list](const One_of<Dragging, Committing> auto& pending) { return pending.list == list; },
            });
        },
    });
    revert(*this, concerned ? std::exchange(gesture, std::monostate{}) : Gesture{}, timestamp);
    std::ranges::for_each(focus && focus->part.list == list ? std::exchange(focus, std::nullopt) : std::nullopt, [this](const Focus&) { shortcuts.reset(); });
    std::ranges::for_each(borrowed(typed && typed->target.list == list ? typed.get() : nullptr), [this](const Typed_entry& entry) { end_typed(entry); });
    std::erase(lists, list);
    layout(*this);
}

auto Overlay::shows(const CRhinoViewport& viewport) const -> bool {
    return (binding.document == CRhinoDoc::NullRuntimeSerialNumber || binding.document == viewport.DocumentRuntimeSerialNumber())
           && (binding.viewport == 0U || binding.viewport == viewport.RuntimeSerialNumber());
}

auto Overlay::list_of(rasm_rhino_handle list) const -> std::shared_ptr<scene::List> {
    const std::shared_ptr<scene::State> state = display.lock();
    return state == nullptr ? nullptr : state->lists.find(list).transform([](const std::shared_ptr<scene::List>& found) { return found; }).value_or(nullptr);
}

auto Overlay::end_typed(const Typed_entry& entry) -> void {
    auto ended = typed.get() == &entry ? std::exchange(typed, nullptr) : nullptr;
    std::ranges::for_each(borrowed(ended.get()), [](Typed_entry& held) { retire(held); });
    Protected_region::end(std::move(ended));
}

// --- [HOSTS]

Attachment::Attachment(rasm_rhino_handle list, std::shared_ptr<Overlay> overlay)
    : Host{list},
      overlay_{std::move(overlay)},
      gestures_{overlay_->list_of(list),
          overlay_->binding.document,
          [weak = std::weak_ptr{overlay_}, list](std::uint32_t part, CRhinoDoc& document, scene::Clock::time_point at) {
              const auto held = weak.lock();
              return held && enter_value(held, document, Part{.list = list, .part = part}, at);
          },
          [weak = std::weak_ptr{overlay_}, list](input::Hold held, scene::Clock::time_point at) {
              const auto shown = weak.lock();
              std::ranges::for_each(borrowed(shown.get()), [&](Overlay& owner) {
                  const auto mouse = mouse_at(owner, held.document);
                  Waiting waiting{Committing{.list = list, .held = std::move(held)}};
                  owner.last_at = at;
                  mouse ? run(owner, *mouse, std::move(waiting), at) : revert(owner, std::move(waiting), at);
              });
          }} {}

Attachment::~Attachment() noexcept {
    contain([this] { overlay_->detach(list(), overlay_->last_at); });
}

auto Attachment::shows(const CRhinoViewport& viewport) const -> bool {
    return contain(false, [this, &viewport] { return overlay_->shows(viewport); });
}

auto Attachment::redefined() -> void {
    contain([this] {
        const auto kept = [this](Part part) { return part.list != list() || overlay_->part_of(part).has_value(); };
        const auto steps = [this](const Typed_entry& entry) {
            const auto held = overlay_->part_of(entry.target);
            return entry.target.list != list() || (held && held->row.get().step.count != 0U);
        };
        overlay_->focus = overlay_->focus.and_then([&](const Focus& focus) { return kept(focus.part) ? std::optional{focus} : std::nullopt; });
        std::ranges::for_each(borrowed(overlay_->typed.get()), [&](const Typed_entry& entry) {
            std::ranges::for_each(borrowed(steps(entry) ? nullptr : &entry), [this](const Typed_entry& ended) { overlay_->end_typed(ended); });
        });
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
    CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(object.DocumentRuntimeSerialNumber());
    document != nullptr ? static_cast<void>(document->RemoveUserInterfaceObject(object.RuntimeSerialNumber())) : static_cast<void>(object.UnregisterFromAllDocuments());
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

auto attach_overlay(scene::State& state, std::vector<std::weak_ptr<Overlay>>& overlays, const Binding& binding, rasm_rhino_handle list, scene::Clock::time_point now, scene::Clock::time_point boot)
    -> std::expected<rasm_rhino_handle, Refusal> {
    std::erase_if(overlays, [](const std::weak_ptr<Overlay>& held) { return held.expired(); });
    auto matching = overlays
                    | std::views::take(ON_UuidIsNil(binding.owner) ? 0 : std::ssize(overlays))
                    | std::views::transform([&binding](const auto& held) -> std::optional<std::shared_ptr<Overlay>> {
                          auto other = held.lock();
                          return other && other->binding == binding ? std::optional{std::move(other)} : std::nullopt;
                      })
                    | std::views::join;
    const auto found = matching.begin();
    const bool created = found == matching.end();
    const auto shared = [&] {
        ensure_slot(overlays);
        return std::make_shared<Overlay>(state.weak_from_this(), binding, now, boot);
    };
    const std::shared_ptr<Overlay> current = created ? shared() : *found;
    current->last_at = now;
    return current->attach(list).and_then([&] -> std::expected<rasm_rhino_handle, Refusal> {
        auto cleanup = boost::scope::make_scope_exit([&] noexcept { contain([&] { current->detach(list, now); }); }, true);
        return scene::add_host(state, [&](rasm_rhino_handle) { return std::make_unique<Attachment>(list, current); }).transform([&](rasm_rhino_handle host) {
            std::ranges::for_each(created ? std::optional{current} : std::nullopt, [&overlays](const std::shared_ptr<Overlay>& made) { overlays.push_back(made); });
            cleanup.set_active(false);
            return host;
        });
    });
}

}

auto add_ui_object(scene::State& scene_state, State& state, rasm_rhino_handle list, const rasm_rhino_overlay& overlay, scene::Clock::time_point now, scene::Clock::time_point boot)
    -> std::expected<rasm_rhino_handle, Refusal> {
    return scene_state.lists.find(list).and_then([&overlay](const std::shared_ptr<scene::List>&) { return binding_of(overlay); }).and_then([&](const Binding& binding) {
        return attach_overlay(scene_state, state.overlays, binding, list, now, boot);
    });
}

auto focus_ui_object(scene::State& scene_state, State& state, std::uint32_t document, scene::Clock::time_point now) -> std::expected<void, Refusal> {
    const Protected_region region;

    struct Candidate {
        std::shared_ptr<Overlay> overlay;
        double distance;
    };

    const auto candidates = [&](const CRhinoViewport& viewport, ON_2iPoint middle, const ON_Xform& screen) {
        const ON_2dPoint center{static_cast<double>(middle.x), static_cast<double>(middle.y)};
        const auto distance = [&](const Overlay& overlay) {
            return std::ranges::fold_left(overlay.lists, ON_UNSET_POSITIVE_VALUE, [&](double nearest, rasm_rhino_handle handle) {
                const auto list = scene_state.lists.find(handle);
                ON_BoundingBox box = list ? scene::bounds_of(*list->get(), viewport, now) : ON_BoundingBox::EmptyBoundingBox;
                return box.IsValid() && box.Transform(screen) ? std::min(nearest, ON_2dPoint{box.Center()}.DistanceTo(center)) : nearest;
            });
        };
        auto shown = state.overlays | std::views::transform(&std::weak_ptr<Overlay>::lock)
                     | std::views::filter([&viewport](const std::shared_ptr<Overlay>& held) { return held != nullptr && held->shows(viewport); })
                     | std::views::transform([&](const std::shared_ptr<Overlay>& held) { return Candidate{.overlay = held, .distance = distance(*held)}; })
                     | std::ranges::to<std::vector>();
        std::ranges::stable_sort(shown, {}, &Candidate::distance);
        return shown;
    };
    return document_of(document).and_then([&](CRhinoDoc& target) {
        return present(target.ActiveView(), Refusal::missing).and_then([&](const CRhinoView& view) {
            const CRhinoViewport& viewport = view.ActiveViewport();
            ON_Xform screen;
            const auto middle = viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen) ? center_of(viewport) : std::nullopt;
            const auto nearest = middle ? candidates(viewport, *middle, screen) : std::vector<Candidate>{};
            return require(!nearest.empty(), Refusal::missing).and_then([&] {
                return require(std::ranges::any_of(nearest,
                                   [&](const Candidate& held) {
                                       return held.overlay->canvas->enter(target, Direction::forward, now) || enter_panels(*held.overlay, target, Direction::forward, now);
                                   }),
                    Refusal::declined);
            });
        });
    });
}

}
