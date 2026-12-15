#include "rhino/interactive/hosts/overlay.hpp"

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

#include "rhino/interactive/gestures/monitors.hpp"
#include "rhino/interactive/gestures/pointers.hpp"
#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/hosts/dispatch.hpp"
#include "rhino/interactive/hosts/hosts.h"
#include "rhino/interactive/hosts/interactions.hpp"
#include "rhino/interactive/lists/styles.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"
#include "rhino/values/retirement.hpp"

namespace rhino::interactive::hosts {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr values::Correspondence styles{
    values::Row{.encoded = AnimationStyle::Linear, .decoded = rasm_rhino_easing_linear},
    values::Row{.encoded = AnimationStyle::EaseIn, .decoded = rasm_rhino_easing_ease_in},
    values::Row{.encoded = AnimationStyle::EaseInOut, .decoded = rasm_rhino_easing_ease_in_out}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto animate(Overlay& overlay, CRhinoUserInterfaceObject& object, scene::List& list, std::optional<CRhinoDoc&> document) -> void {
    const auto held = [&list](const Eased& entry) { return entry.list == list.handle; };
    auto begun = scene::indices_of(list.values) | std::views::transform([&list](std::uint32_t component) {
        const rasm_rhino_transition& transition = list.values[component].transition;
        return (transition.seconds > 0.0 ? styles.encode(transition.easing) : std::nullopt).transform([component](AnimationStyle style) { return std::pair{component, style}; });
    }) | std::views::join;
    std::ranges::for_each(begun, [&](const auto& start) {
        const auto [component, style] = start;
        const scene::Value moved = list.values[component];
        const auto prior = std::ranges::find_if(overlay.eased, [&](const Eased& entry) { return held(entry) && entry.component == component; });
        Eased& eased = prior == overlay.eased.end() ? overlay.eased.emplace_back(list.handle, component, moved.requested, std::make_unique<CRhinoAnimatingDouble>(moved.current)) : *prior;
        eased.target = moved.requested;
        object.Animate(*eased.value, eased.target, moved.transition.seconds, style, document ? &*document : nullptr);
        scene::track(list, component, eased.value->Value(), eased.target);
    });
    const auto edit = list.editing.lock();
    std::erase_if(overlay.eased, [&](const Eased& entry) {
        const auto superseded = [&] {
            const scene::Value& value = list.values[entry.component];
            return (edit && edit->components.contains(entry.component)) || value.transition.seconds > 0.0 || !scene::identical(value.requested, entry.target);
        };
        return held(entry) && (entry.component >= list.values.size() || superseded());
    });
    std::ranges::for_each(overlay.eased | std::views::filter(held), [&list](const Eased& entry) {
        const double shown = entry.value->Value();
        scene::track(list, entry.component, scene::equal(shown, entry.target) ? entry.target : shown, entry.target);
    });
    std::erase_if(overlay.eased, [&](const Eased& entry) { return held(entry) && scene::equal(entry.value->Value(), entry.target); });
}

}

// --- [SERVICES] ------------------------------------------------------------------------

Focusable::~Focusable() = default;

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
    std::ranges::for_each(values::borrowed(owner.get()), [&](Overlay& shown) {
        shown.last_at = now;
        const auto document = values::borrowed(pipeline.GetRhinoVP()).and_then([](const CRhinoViewport& viewport) {
            return values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(viewport.DocumentRuntimeSerialNumber()));
        });
        std::ranges::for_each(targets(), [&](const Target& target) {
            std::ranges::for_each(scene::access_of(shown.display, target.list), [&](const scene::List_access& access) {
                animate(shown, *this, *access.list, document);
                access.draw(pipeline, selection_of(target), now);
            });
        });
    });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::Draw(CRhinoDisplayPipeline& pipeline) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    values::contain([&] { draw(pipeline, now); });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::hit(const Overlay& owner, const CRhinoMouseEventArgs& mouse, std::span<const Target> current) -> std::optional<Part> {
    const auto pick = [&] {
        const Mouse_key key{
            .viewport = values::borrowed(mouse.Viewport()).transform([](const CRhinoViewport& viewport) { return viewport.RuntimeSerialNumber(); }).value_or(0U),
            .frame = CRhinoDisplayPipeline::DrawFrameBufferSerialNumber(),
            .revision = std::ranges::fold_left(current,
                owner.layout_revision,
                [&](std::uint64_t digest, const Target& target) {
                    const std::shared_ptr<scene::List> list = owner.list_of(target.list);
                    return scene::mixed(digest, list == nullptr ? 0U : list->revision);
                }),
            .at = mouse.MousePositionDP()
        };
        return scene::current(last_hit_, key, [&](const Mouse_key&) { return locate_in(owner, mouse, current); }).part;
    };
    const bool solving =
        owner.gesture.visit(values::Overloaded{[](const Solving&) { return true; }, [](const values::One_of<std::monostate, Waiting, Running, Pressing, Stepping> auto&) { return false; }});
    return last_hit_ && solving ? last_hit_->part : pick();
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::IsMouseOver(const CRhinoMouseEventArgs& mouse) -> bool {
    return values::contain(false, [&] {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        return overlay != nullptr && stage_of(overlay->gesture) != Stage::commanded && (Base::IsMouseOver(mouse) || hit(*overlay, mouse, targets()).has_value());
    });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::CameraDepth(const ON_Plane& camera) const -> double {
    const scene::Clock::time_point now = scene::Clock::now();
    return values::contain(ON_UNSET_VALUE, [&] {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        return std::ranges::fold_left(targets() | std::views::filter([&overlay](const Target&) { return overlay != nullptr; }), Base::CameraDepth(camera), [&](double nearest, const Target& target) {
            const std::shared_ptr<scene::List> list = overlay->list_of(target.list);
            double closest = ON_UNSET_VALUE;
            double farthest = ON_UNSET_VALUE;
            const bool measured = list != nullptr && camera.GetDistanceToBoundingBox(scene::bounds_of(*list, std::nullopt, now), &closest, &farthest);
            return measured && (!ON_IsValid(nearest) || closest < nearest) ? closest : nearest;
        });
    });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::on_pointer(
    const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now, std::invocable auto built_in, std::invocable<Overlay&, const CRhinoViewport&> auto work) -> void {
    values::contain([&] {
        const values::Protected_region region;
        std::invoke(built_in);
        const auto owner = overlay_.lock();
        const CRhinoDisplayPipeline* const pipeline = mouse.Pipeline();
        const CRhinoViewport* const viewport = pipeline == nullptr ? mouse.Viewport() : pipeline->GetRhinoVP();
        const auto shown = values::borrowed(viewport).and_then([&owner](const CRhinoViewport& view) { return values::borrowed(owner && owner->shows(view) ? &view : nullptr); });
        std::ranges::for_each(shown, [&](const CRhinoViewport& view) {
            owner->last_at = now;
            owner->pointer = Pointer_position{.viewport = view.RuntimeSerialNumber(), .at = mouse.MousePositionLP(), .device = mouse.MousePositionDP()};
            std::invoke(work, *owner, view);
        });
    });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::OnMouseEnter(const CRhinoMouseEventArgs& mouse) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    on_pointer(
        mouse,
        now,
        [&] { Base::OnMouseEnter(mouse); },
        [&](Overlay& overlay, const CRhinoViewport&) {
            const auto owned = targets();
            return hover_in(overlay, *this, hovered_, owned, hit(overlay, mouse, owned), now);
        });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::OnMouseLeave(const CRhinoMouseEventArgs& mouse) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    values::contain([&] {
        const values::Protected_region region;
        Base::OnMouseLeave(mouse);
        const auto owner = overlay_.lock();
        std::ranges::for_each(values::borrowed(owner.get()), [&](Overlay& shown) {
            shown.last_at = now;
            return hover_in(shown, *this, hovered_, targets(), std::nullopt, now);
        });
    });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::enter(CRhinoDoc& document, Direction direction, scene::Clock::time_point now) -> bool {
    return values::contain(false, [&] {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const auto entry = values::borrowed(overlay.get()).and_then([&](const Overlay& shown) { return next_of(stops_of(shown, targets()), std::nullopt, direction); });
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
        mouse,
        now,
        [&] { Base::OnMouseDown(mouse); },
        [&](Overlay& overlay, const CRhinoViewport& viewport) {
            std::ranges::for_each(values::borrowed(mouse.Document()), [&](CRhinoDoc& document) { handle_mouse_down(overlay, *this, document, viewport, mouse, hit(overlay, mouse, targets()), now); });
        });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::OnMouseMove(const CRhinoMouseEventArgs& mouse) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    on_pointer(
        mouse,
        now,
        [&] { Base::OnMouseMove(mouse); },
        [&](Overlay& overlay, const CRhinoViewport&) {
            const auto owned = targets();
            std::ranges::for_each(handle_mouse_move(overlay, *this, hovered_, owned, mouse, hit(overlay, mouse, owned), now), [&](const Hover&) {
                Base::OnMouseLeave(mouse);
                Base::OnMouseEnter(mouse);
            });
        });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::OnMouseUp(const CRhinoMouseEventArgs& mouse) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    on_pointer(mouse, now, [&] { Base::OnMouseUp(mouse); }, [&](Overlay& overlay, const CRhinoViewport&) { handle_mouse_up(overlay, mouse, targets(), now); });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::OnMouseDoubleClick(const CRhinoMouseEventArgs& mouse) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    on_pointer(
        mouse,
        now,
        [&] { Base::OnMouseDoubleClick(mouse); },
        [&](Overlay& overlay, const CRhinoViewport&) {
            std::ranges::for_each(hit(overlay, mouse, targets()), [&](Part part) { return handle_double_click(overlay, mouse, part, now); });
            last_hit_.reset();
        });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::step(const CRhinoMouseEventArgs& mouse, const Scroll& scroll, scene::Clock::time_point now) -> void {
    const auto owner = overlay_.lock();
    std::ranges::for_each(values::borrowed(owner.get()), [&](Overlay& shown) {
        shown.last_at = now;
        step_scroll(shown, mouse, hit(shown, mouse, targets()), scroll, now);
    });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::OnMouseWheel(const CRhinoMouseEventArgs& mouse, int delta) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    values::contain([&] {
        const auto phase = scroll_phase_of(NSApp.currentEvent);
        Base::OnMouseWheel(mouse, delta);
        const values::Protected_region region;
        std::ranges::for_each(phase, [&](Scroll_phase reached) { step(mouse, {.distance = static_cast<double>(std::clamp(delta, -1, 1)), .precise = false, .phase = reached}, now); });
    });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::OnTrackpadScroll(const CRhinoMouseEventArgs& mouse, float horizontal, float vertical) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    values::contain([&] {
        NSEvent* const event = NSApp.currentEvent;
        const auto phase = scroll_phase_of(event);
        Base::OnTrackpadScroll(mouse, horizontal, vertical);
        const values::Protected_region region;
        const bool wheel = event != nil && event.type == NSEventTypeScrollWheel;
        const bool precise = wheel && event.hasPreciseScrollingDeltas;
        const double distance = precise ? event.scrollingDeltaY : wheel ? event.deltaY : static_cast<double>(vertical);
        std::ranges::for_each(phase, [&](Scroll_phase reached) { step(mouse, {.distance = distance, .precise = precise, .phase = reached}, now); });
    });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::OnRunCommand(const CRhinoCommandContext& context, const CRhinoMouseEventArgs& mouse) -> CRhinoCommand::result {
    const scene::Clock::time_point now = scene::Clock::now();
    return values::contain(CRhinoCommand::failure, [&] {
        const values::Protected_region region;
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const std::shared_ptr<scene::Scene> state = overlay == nullptr ? nullptr : overlay->display.lock();
        CRhinoDoc* const document = context.Document();
        const auto handled = values::borrowed(overlay && state && document ? document : nullptr).and_then([&](CRhinoDoc& target) {
            overlay->last_at = now;
            return handle_run_command(*overlay, *state, target, mouse, now);
        });
        return handled ? *handled : Base::OnRunCommand(context, mouse);
    });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::OnCharacter(unsigned int character, unsigned int flags) -> bool {
    const auto now = scene::Clock::now();
    return values::contain(false, [&] {
        const values::Protected_region region;
        return Base::OnCharacter(character, flags) || on_key(Key_delivery::character, character, flags, now);
    });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::OnKeyDown(unsigned int key, unsigned int flags) -> bool {
    const auto now = scene::Clock::now();
    return values::contain(false, [&] {
        const values::Protected_region region;
        return Base::OnKeyDown(key, flags) || on_key(Key_delivery::key_down, key, flags, now);
    });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::on_key(Key_delivery delivery, unsigned int key, unsigned int flags, scene::Clock::time_point now) -> bool {
    const auto owner = overlay_.lock();
    return values::borrowed(owner.get())
        .and_then([&](Overlay& shown) {
            const auto dispatch = [&](const Key_stroke& stroke) {
                const auto mouse = mouse_at(shown, shown.focus_document);
                return values::borrowed(mouse ? mouse->Document() : nullptr)
                    .transform([&](CRhinoDoc& document) {
                        shown.last_at = now;
                        const bool used = handle_key(shown, *this, document, targets(), *mouse, stroke, now);
                        const bool typed = !used && delivery == Key_delivery::character && key >= '0' && key <= '9' && stroke.modifiers == 0U && stage_of(shown.gesture) == Stage::idle;
                        std::ranges::for_each(typed ? shown.focus : std::nullopt, [&](const Focus& focus) { return handle_double_click(shown, *mouse, focus.part, now); });
                        return used;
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
    const Direction direction = (gestures::modifiers() & NSEventModifierFlagShift) == 0U ? Direction::forward : Direction::backward;
    const auto entered = [&] { return focused && !inside ? next_of(stops_of(overlay, held), std::nullopt, direction) : std::nullopt; };
    const auto left = [&] { return focused ? std::nullopt : inside; };
    std::ranges::for_each(entered(), [&](Part part) { take_focus(overlay, self, document, part, CRhinoUserInterfaceObject::KeyboardFocusReason(), now); });
    std::ranges::for_each(left(), [&](Part part) {
        overlay.focus.reset();
        overlay.with_list(part.list, [now](scene::List& shown) { gestures::interact(shown, now, [](scene::Interaction& next) { next.focused.reset(); }); });
    });
}

}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::OnKeyboardFocusChanged(bool focused) -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    values::contain([&] {
        Base::OnKeyboardFocusChanged(focused);
        const values::Protected_region region;
        const auto serial = this->DocumentRuntimeSerialNumber();
        const std::shared_ptr<Overlay> owner = overlay_.lock();
        std::ranges::for_each(values::borrowed(owner.get()), [&](Overlay& overlay) {
            std::ranges::for_each(values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(serial == 0U ? overlay.focus_document : serial)),
                [&](CRhinoDoc& document) { focus_changed(overlay, *this, document, targets(), focused, now); });
        });
    });
}

template <std::derived_from<CRhinoUserInterfaceObject> Base>
auto Defined_user_interface_object<Base>::AcceptsKeyboardFocus() const -> bool {
    return values::contain(false, [&] {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        return Base::AcceptsKeyboardFocus() || (overlay != nullptr && std::ranges::any_of(targets(), [&overlay](const Target& target) {
            const std::shared_ptr<scene::List> list = overlay->list_of(target.list);
            return list != nullptr && std::ranges::any_of(scene::indices_of(target.parts), [&](std::uint32_t part) { return eligible(*list, target, part); });
        }));
    });
}

template class Defined_user_interface_object<CRhinoUserInterfaceObject>;

namespace {

class Canvas final : public Defined_user_interface_object<CRhinoUserInterfaceObject> {
public:
    using Defined_user_interface_object::Defined_user_interface_object;

    auto targets() const -> std::span<const Target> override {
        const auto shown = this->overlay();
        return shown == nullptr ? std::span<const Target>{} : std::span<const Target>{shown->targets};
    }
};

auto layout(Overlay& overlay) -> void {
    overlay.targets = overlay.lists | std::views::transform([](const std::shared_ptr<scene::List>& list) {
        return Target{.list = list->handle, .parts = {.first = 0U, .count = static_cast<std::uint32_t>(list->rows->parts.size())}};
    }) | std::ranges::to<std::vector>();
    overlay.layout_revision += 1U;
}

}

// --- [OVERLAYS]

Overlay::Overlay(std::weak_ptr<scene::Scene> state, const Binding& bound, scene::Clock::time_point now) noexcept
    : display{std::move(state)}, binding{bound}, last_at{now} {}

Overlay::~Overlay() noexcept {
    values::contain([this] {
        focus.reset();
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

auto Overlay::detach(rasm_rhino_handle list, std::optional<scene::Clock::time_point> now) -> void {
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
    const auto ending = [&] { return values::borrowed(concerned ? &gesture : nullptr); };
    std::ranges::for_each(ending(), [&](Gesture& held) { abandon(*this, held, timestamp); });
    focus = std::exchange(focus, std::nullopt).and_then([list](Focus held) { return held.part.list == list ? std::nullopt : std::optional{std::move(held)}; });
    std::erase_if(eased, [list](const Eased& entry) { return entry.list == list; });
    std::erase(lists, ended);
    layout(*this);
}

auto Overlay::shows(const CRhinoViewport& viewport) const -> bool {
    return covers(binding.document, binding.viewport == 0U ? std::span<const unsigned int>{} : std::span<const unsigned int>{&binding.viewport, 1U}, viewport);
}

auto Overlay::list_of(rasm_rhino_handle list) const -> std::shared_ptr<scene::List> {
    const auto found = std::ranges::find(lists, list, [](const std::shared_ptr<scene::List>& held) { return held->handle; });
    return found == lists.end() ? nullptr : *found;
}

// --- [HOSTS]

Attachment::Attachment(rasm_rhino_handle list, std::shared_ptr<Overlay> overlay)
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

auto Attachment::shows(const CRhinoViewport& viewport) const -> bool {
    return values::contain(false, [this, &viewport] { return overlay_->shows(viewport); });
}

auto Attachment::redefined() -> void {
    values::contain([this] {
        overlay_->focus = std::exchange(overlay_->focus, std::nullopt).and_then([this](Focus held) {
            return held.part.list == list() && !overlay_->part_of(held.part) ? std::nullopt : std::optional{std::move(held)};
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

auto binding_of(const rasm_rhino_overlay& overlay) -> std::expected<Binding, values::Rhino_error> {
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

auto attach_overlay(scene::Scene& display, std::vector<std::weak_ptr<Overlay>>& overlays, const Binding& binding, const std::shared_ptr<scene::List>& list, scene::Clock::time_point now)
    -> std::expected<rasm_rhino_handle, values::Rhino_error> {
    std::erase_if(overlays, [](const std::weak_ptr<Overlay>& held) { return held.expired(); });
    auto matching = overlays
                    | std::views::take(ON_UuidIsNil(binding.owner) ? 0 : std::ssize(overlays))
                    | std::views::transform([&binding](const auto& held) -> std::optional<std::shared_ptr<Overlay>> {
                          auto other = held.lock();
                          return other && other->binding == binding ? std::optional{std::move(other)} : std::nullopt;
                      })
                    | std::views::join;
    const auto found = matching.begin();
    const auto create = [&] {
        auto made = std::make_shared<Overlay>(display.weak_from_this(), binding, now);
        overlays.push_back(made);
        return made;
    };
    const std::shared_ptr<Overlay> current = found == matching.end() ? create() : *found;
    current->last_at = now;
    return current->attach(list).and_then([&] -> std::expected<rasm_rhino_handle, values::Rhino_error> {
        auto cleanup = boost::scope::make_scope_exit([&] noexcept { values::contain([&] { current->detach(list->handle, now); }); }, true);
        return scene::add_host(display, [&](rasm_rhino_handle) { return std::make_unique<Attachment>(list->handle, current); }).transform([&](rasm_rhino_handle host) {
            cleanup.set_active(false);
            return host;
        });
    });
}

}

auto add_ui_object(scene::Scene& display, Overlays& overlays, rasm_rhino_handle list, const rasm_rhino_overlay& overlay, scene::Clock::time_point now)
    -> std::expected<rasm_rhino_handle, values::Rhino_error> {
    return values::build_from([&](const std::shared_ptr<scene::List>& found, const Binding& binding) { return attach_overlay(display, overlays.overlays, binding, found, now); },
        display.lists.find(list),
        binding_of(overlay));
}

}
