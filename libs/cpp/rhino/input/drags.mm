#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "rhino/input/drags.hpp"

#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSView.h>
#import <Foundation/NSGeometry.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <bit>
#include <chrono>
#include <cmath>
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

#include "rhino/display/lists.h"
#include "rhino/display/lists.hpp"
#include "rhino/display/state.hpp"
#include "rhino/input/input.h"
#include "rhino/runtime/boundary.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/main_thread.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::input {

// --- [SERVICES] ------------------------------------------------------------------------

// --- [LOWERING]

namespace {

auto interaction_with(const display::List& list, std::optional<display::Press> pressed) -> display::Interaction {
    return {
        .hovered = list.interaction.hovered,
        .pressed = pressed,
        .focused = list.interaction.focused,
        .modifiers = list.interaction.modifiers,
    };
}

auto mark_fault(display::List& list, bool refused, display::Clock::time_point now) -> void {
    const std::optional<display::Press> pressed = list.interaction.pressed;
    if (pressed && pressed->faulted != refused) {
        display::enter(list, interaction_with(list, display::Press{.part = pressed->part, .faulted = refused}), now);
    }
}

}

struct Lowering::Loop final {
    auto lower() -> void {
        waiting = false;
        const std::shared_ptr<display::List> lowered = list.lock();
        if (lowered != nullptr && magic_enum::enum_flags_test(lowered->rows.presence, rasm_rhino_presence_flags_follows) && !lowered->pending) {
            const std::expected<void, Refusal> outcome = raise(*lowered, {.kind = rasm_rhino_display_event_kind_moved});
            if (outcome || outcome.error() == Refusal::declined) {
                mark_fault(*lowered, !outcome, marked_at);
            }
            display::redraw(*lowered);
        }
    }

    std::weak_ptr<display::List> list;
    display::Clock::time_point marked_at{};
    bool waiting{};
};

Lowering::Lowering(std::weak_ptr<display::List> list)
    : loop_{std::make_shared<Loop>(std::move(list))} {}

auto Lowering::mark(display::Clock::time_point at) -> void {
    loop_->marked_at = at;
    if (!std::exchange(loop_->waiting, true)) {
        post([weak = std::weak_ptr{loop_}] {
            if (const std::shared_ptr<Loop> loop = weak.lock()) {
                loop->lower();
            }
        });
    }
}

auto Lowering::stop() -> void { loop_.reset(); }

// --- [POINTERS]

namespace {

auto dpi_of(const CRhinoViewport& viewport) -> std::expected<double, Refusal> { return present(viewport.DisplayPipeline(), Refusal::missing).transform(display::dpi_of); }

auto port_of(const CRhinoViewport& viewport, ON_2iPoint window) -> ON_2dPoint {
    viewport.ClientToScreenPort(window);
    return ON_2dPoint{static_cast<double>(window.x), static_cast<double>(window.y)};
}

auto modifiers_of(NSEvent* event) -> std::uint32_t { return static_cast<std::uint32_t>(event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask); }

auto pressure_of(NSEvent* event) -> std::optional<double> { return event.type == NSEventTypeLeftMouseDragged ? std::optional{static_cast<double>(event.pressure)} : std::nullopt; }

auto pointer_through(const CRhinoViewport& viewport, ON_2dPoint screen, std::optional<ON_3dPoint> point, std::optional<const CRhinoGetPoint&> getter, NSEvent* event, display::Clock::time_point now)
    -> std::expected<Pointer, Refusal> {
    ON_Line ray;
    return require(viewport.VP().GetFrustumLine(screen.x, screen.y, ray), Refusal::missing).transform([&] {
        double number = ON_UNSET_VALUE;
        return Pointer{
            .point = point.value_or(ray.ClosestPointTo(viewport.VP().TargetPoint())),
            .ray = ray,
            .screen = screen,
            .snap = getter.and_then([](const CRhinoGetPoint& held) { return held.SnapEvent().m_snap_mode == CRhinoAppSettings::os_none ? std::nullopt : std::optional{held.SnapEvent()}; }),
            .typed = getter && getter->NumberPreview(&number) ? std::optional{number} : std::nullopt,
            .pressure = pressure_of(event),
            .at = now,
            .modifiers = modifiers_of(event),
        };
    });
}

auto pointer_in(const CRhinoViewport& viewport, ON_2iPoint window, std::optional<ON_3dPoint> point, std::optional<const CRhinoGetPoint&> getter, NSEvent* event, display::Clock::time_point now)
    -> std::expected<Pointer, Refusal> {
    return pointer_through(viewport, port_of(viewport, window), point, getter, event, now);
}

}

// --- [GETTERS]

Subject::~Subject() = default;

Defined_drag::Defined_drag(Subject& subject)
    : subject_{subject} {
    AcceptNumber(true);
    ConstrainDistanceFromBasePoint(0.0);
    apply(Settings{}, *this);
    SetCommandPrompt(subject.prompt());
}

auto Defined_drag::CalculateTransform(CRhinoViewport& viewport, const ON_3dPoint&, ON_Xform& xform) -> BOOL32 {
    return contain(BOOL32{FALSE}, [&] -> BOOL32 {
        const std::optional<ON_Xform> moved = pointer_ ? subject_.on_move(viewport, *pointer_) : std::nullopt;
        if (moved) {
            xform = *moved;
        }
        return moved ? TRUE : FALSE;
    });
}

auto Defined_drag::OnMouseDown(CRhinoViewport& viewport, UINT, const ON_3dPoint& point, const ON_2iPoint* window) -> void {
    const display::Clock::time_point now = display::Clock::now();
    NSEvent* const event = NSApp.currentEvent;
    contain([&] {
        pointer_ = window == nullptr ? std::unexpected{Refusal::missing} : pointer_in(viewport, *window, point, *this, event, now);
        if (pointer_) {
            subject_.on_press(*this, viewport, *pointer_);
        }
    });
}

auto Defined_drag::OnMouseMove(CRhinoViewport& viewport, UINT flags, const ON_3dPoint& point, const ON_2iPoint* window) -> void {
    const display::Clock::time_point now = display::Clock::now();
    NSEvent* const event = NSApp.currentEvent;
    contain([&] {
        pointer_ = window == nullptr ? std::unexpected{Refusal::missing} : pointer_in(viewport, *window, point, *this, event, now);
        CRhinoGetXform::OnMouseMove(viewport, flags, point, window);
        if (const std::optional<Pane> pane = subject_.pane()) {
            CRhinoApp& app = RhinoApp();
            if (pane->distance) {
                app.SetStatusBarDistancePane(pane->value);
            } else {
                app.SetStatusBarNumberPane(pane->value);
            }
            if (!pane->drawn && app.AppSettings().CursorToolTipSettings().m_bEnableCursorToolTips) {
                app.SetCursorToolTipNumberPane(pane->value, pane->distance);
            }
        }
    });
}

auto Defined_drag::DynamicDraw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& point) -> void {
    const display::Clock::time_point now = display::Clock::now();
    contain([&] {
        subject_.on_draw(pipeline, point, now);
        CRhinoGetXform::DynamicDraw(pipeline, point);
    });
}

// --- [SUBJECTS]

namespace {

auto format_of(const display::List& list [[clang::lifetimebound]], std::uint32_t component) -> const rasm_rhino_format& { return list.rows.formats[list.rows.components[component].format]; }

auto step_of(const display::List& list, std::uint32_t part) -> std::optional<std::uint32_t> {
    const rasm_rhino_range step = list.rows.parts[part].step;
    return step.count == 0U ? std::nullopt : std::optional{step.first};
}

auto fallback_of(const display::List& list) -> std::optional<std::uint32_t> {
    auto holds = display::indices_of(list.rows.parts) | std::views::filter([&list](std::uint32_t part) { return list.rows.parts[part].input.kind == rasm_rhino_input_kind_hold; });
    return list.interaction.focused.or_else([&holds] -> std::optional<std::uint32_t> {
        const auto first = std::ranges::begin(holds);
        return first != std::ranges::end(holds) && std::ranges::next(first) == std::ranges::end(holds) ? std::optional{*first} : std::nullopt;
    });
}

auto guide(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& from, const ON_3dPoint& to) -> void {
    const ON_Color prior = pipeline.SetObjectColor(RhinoApp().AppSettings().TrackingColor());
    pipeline.DrawDottedLine(from, to);
    pipeline.SetObjectColor(prior);
}

}

// --- [MODELS] --------------------------------------------------------------------------

namespace {

struct Idle_drag {};

struct Pressed_drag {
    Hold held;
    ON_2dPoint origin;
};

struct Active_drag {
    Hold held;
};

using Drag_state = std::variant<Idle_drag, Pressed_drag, Active_drag>;

struct Drag_step {
    Drag_state next;
    std::optional<ON_Xform> transform;
};

}

// --- [SERVICES] ------------------------------------------------------------------------

namespace {

auto moved_past_threshold(const Pressed_drag& pressed, const CRhinoViewport& viewport, const Pointer& pointer) -> bool {
    const double tolerance = RhinoApp().AppSettings().MouseSettings().m_mouse_move_grip_tol;
    return pointer.typed.has_value() || dpi_of(viewport).transform([&](double dpi) { return pressed.origin.DistanceTo(pointer.screen) > tolerance * dpi; }).value_or(false);
}

auto drag_step(Drag_state current, display::List& list, const CRhinoViewport& viewport, const Pointer& pointer, std::optional<std::uint32_t> component) -> Drag_step {
    const auto move_with = [&](Hold& held) -> std::optional<ON_Xform> {
        Pointer typed = pointer;
        typed.typed = component.and_then(
            [&list, &pointer](std::uint32_t step_component) { return pointer.typed.transform([&](double number) { return display::typed_value(format_of(list, step_component), number); }); });
        const std::expected<ON_Xform, Refusal> placed = input::apply_move(list, held, viewport, typed);
        return placed ? std::optional{*placed} : std::nullopt;
    };
    return std::move(current).visit(Overloaded{
        [](Idle_drag idle) -> Drag_step { return {.next = idle, .transform = std::nullopt}; },
        [&](Pressed_drag pressed) -> Drag_step {
            if (!moved_past_threshold(pressed, viewport, pointer)) {
                return {.next = std::move(pressed), .transform = ON_Xform::IdentityTransformation};
            }
            Active_drag active{.held = std::move(pressed.held)};
            const std::optional<ON_Xform> placed = move_with(active.held);
            return {.next = std::move(active), .transform = placed};
        },
        [&](Active_drag active) -> Drag_step {
            const std::optional<ON_Xform> placed = move_with(active.held);
            return {.next = std::move(active), .transform = placed};
        },
    });
}

class Drag_subject final : public Subject {
public:
    Drag_subject(std::shared_ptr<display::List> list, std::optional<display::State&> drawing, std::uint32_t document, display::Clock::time_point now)
        : list_{std::move(list)}, drawing_{drawing}, document_{document}, last_at_{now} {}

    auto last_at() const noexcept -> display::Clock::time_point { return last_at_; }

    // --- [PRESSING]

    auto on_press(CRhinoGetXform& getter, CRhinoViewport& viewport, const Pointer& pointer) -> void override {
        last_at_ = pointer.at;
        const std::optional<std::uint32_t> part =
            held() ? std::nullopt
                   : display::pick(*list_, viewport, pointer.screen, display::Selection{.inputs = hold_inputs}).transform([](const display::Hit& hit) { return hit.part; }).or_else([this] {
                         return fallback_of(*list_);
                     });
        if (std::expected<Hold, Refusal> pressed = part ? press(list_, *part, viewport, pointer, document_) : std::unexpected{Refusal::missing}) {
            take(*std::move(pressed), pointer.screen);
            constrain(getter);
        }
    }

    auto take(Hold held, ON_2dPoint origin) -> void { state_ = Pressed_drag{.held = std::move(held), .origin = origin}; }

    auto constrain(CRhinoGetXform& getter) const -> void {
        if (const std::optional<const Drag&> active = drag()) {
            apply(active->settings, getter);
        }
    }

    auto release() -> std::optional<Hold> {
        return std::exchange(state_, Idle_drag{})
            .visit(Overloaded{
                [](Idle_drag) -> std::optional<Hold> { return std::nullopt; },
                [](Pressed_drag pressed) -> std::optional<Hold> { return std::move(pressed.held); },
                [](Active_drag active) -> std::optional<Hold> { return std::move(active.held); },
            });
    }

    // --- [MOVING]

    auto on_move(CRhinoViewport& viewport, const Pointer& pointer) -> std::optional<ON_Xform> override {
        last_at_ = pointer.at;
        const std::optional<std::uint32_t> target_component = component();
        Drag_step stepped = drag_step(std::exchange(state_, Idle_drag{}), *list_, viewport, pointer, target_component);
        state_ = std::move(stepped.next);
        return stepped.transform;
    }

    // --- [SHOWING]

    auto on_draw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint&, display::Clock::time_point now) -> void override {
        last_at_ = now;
        if (drawing_) {
            display::draw(*list_, *drawing_, pipeline, display::Selection{}, now);
        }
        const std::optional<const Drag&> held = drag();
        if (held && held->capture) {
            guide(pipeline, held->sampled, held->capture->at);
            pipeline.DrawActivePoint(held->capture->at);
            ON_Xform screen;
            if (!held->capture->name.IsEmpty() && pipeline.VP().GetXform(ON::world_cs, ON::screen_cs, screen)) {
                const display::Reader reader{*list_, display::evaluation_of(*list_, pipeline, now), held->part};
                const display::Look look = display::look_of(reader, now);
                const rasm_rhino_style& row = look.row;
                const double dpi = display::dpi_of(pipeline);
                const ON_3dPoint at = screen * held->capture->at;
                const display::Run run = display::measure(held->capture->name, reader.rows(), row, look.font_size, dpi);
                display::label(pipeline, run, display::anchor_of(run, ON_2dPoint{at.x + (look.extent * dpi), at.y}, 0.0, row, dpi), look, false);
            }
        }
        if (held && held->clamped) {
            guide(pipeline, display::evaluation_of(*list_, pipeline, now).placements[held->part].origin, held->sampled);
        }
    }

    auto pane() const -> std::optional<Pane> override {
        return component().transform([this](std::uint32_t component) {
            const rasm_rhino_format& format = format_of(*list_, component);
            return Pane{
                .value = list_->values[component].current / display::typed_value(format, 1.0),
                .distance = format.kind == rasm_rhino_format_kind_length,
                .drawn = drag().transform([this](const Drag& held) { return list_->rows.parts[held.part].readout.count != 0U; }).value_or(false),
            };
        });
    }

    auto prompt() const -> ON_wString override {
        return held()
            .and_then(&Hold::part)
            .or_else([this] { return fallback_of(*list_); })
            .and_then([this](std::uint32_t part) {
                const rasm_rhino_range tooltip = list_->rows.parts[part].tooltip;
                return tooltip.count == 0U ? std::nullopt : std::optional{display::text_of(list_->rows, tooltip)};
            })
            .value_or(ON_wString::EmptyString);
    }

private:
    auto held() const [[clang::lifetimebound]] -> std::optional<const Hold&> {
        return state_.visit(Overloaded{
            [](Idle_drag) -> std::optional<const Hold&> { return std::nullopt; },
            [](const Pressed_drag& pressed) -> std::optional<const Hold&> { return pressed.held; },
            [](const Active_drag& active) -> std::optional<const Hold&> { return active.held; },
        });
    }

    auto drag() const [[clang::lifetimebound]] -> std::optional<const Drag&> {
        const std::optional<const Hold&> active = held();
        return active && active->drag ? std::optional<const Drag&>{*active->drag} : std::nullopt;
    }

    auto component() const -> std::optional<std::uint32_t> {
        return drag().and_then([this](const Drag& active) { return step_of(*list_, active.part); }).or_else([this] {
            return held().and_then([](const Hold& active) { return active.increments.empty() ? std::nullopt : std::optional{active.increments.keys().front()}; });
        });
    }

    std::shared_ptr<display::List> list_;
    std::optional<display::State&> drawing_;
    Drag_state state_{Idle_drag{}};
    std::uint32_t document_;
    display::Clock::time_point last_at_;
};

}

// --- [CARRYING]

namespace {

auto picks_of(const CRhinoDoc& document, const CRhinoViewport& viewport, ON_2iPoint window) -> CRhinoObjRefArray {
    CRhinoObjRefArray picked;
    if (std::optional<CRhinoPickContext> context = context_at(viewport, port_of(viewport, window))) {
        context->m_pick_mode = viewport.DisplayModeIsShaded() ? CRhinoPickContext::shaded_pick : CRhinoPickContext::wireframe_pick;
        context->m_bSkipSelected = false;
        context->UpdateClippingPlanes();
        document.PickObjects(*context, picked, true);
    }
    return picked;
}

auto receiver_of(const CRhinoObjRefArray& picked, rasm_rhino_object_type onto) -> std::optional<CRhinoObjRef> {
    const auto taken = std::ranges::find_if(picked, [onto](const CRhinoObjRef& reference) {
        const CRhinoObject* const object = reference.Object();
        return object != nullptr && (static_cast<std::uint32_t>(object->ObjectType()) & onto) != 0U;
    });
    return taken == picked.end() ? std::nullopt : std::optional{*taken};
}

class Carry_getter final : public CRhinoGetPoint {
public:
    Carry_getter(display::State& state, std::shared_ptr<display::List> list, CRhinoDoc& document, std::uint32_t part, display::Clock::time_point now)
        : state_{state}, list_{std::move(list)}, document_{document}, part_{part}, last_at_{now} {}

    auto last_at() const noexcept -> display::Clock::time_point { return last_at_; }

    auto OnMouseMove(CRhinoViewport& viewport, UINT flags, const ON_3dPoint& point, const ON_2iPoint* window) -> void override {
        const display::Clock::time_point now = display::Clock::now();
        contain([&] {
            last_at_ = now;
            const CRhinoObjRefArray picked = window == nullptr ? CRhinoObjRefArray{} : picks_of(document_, viewport, *window);
            receiver_ = part_ < list_->rows.parts.size() ? receiver_of(picked, input().onto) : std::nullopt;
            mark_fault(*list_, picked.Count() > 0 && !receiver_, now);
            CRhinoGetPoint::OnMouseMove(viewport, flags, point, window);
        });
    }

    auto DynamicDraw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& point) -> void override {
        const display::Clock::time_point now = display::Clock::now();
        contain([&] {
            last_at_ = now;
            display::Evaluation& evaluation = display::evaluation_of(*list_, pipeline, now);
            if (part_ < list_->rows.parts.size() && part_ < evaluation.placements.size()) {
                if (const CRhinoObject* const object = receiver_ ? receiver_->Object() : nullptr) {
                    pipeline.DrawObject(object, nullptr, display::style_look_of(*list_, evaluation, input().candidate_style, rasm_rhino_style_state_hover).stroke);
                }
                pipeline.PushModelTransform(pipeline.ModelTransform() * ON_Xform::TranslationTransformation(point - evaluation.placements[part_].origin));
                const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopModelTransform(); }};
                display::draw(*list_, state_, pipeline, display::Selection{.parts = rasm_rhino_range{.first = part_, .count = 1U}}, now);
            }
            CRhinoGetPoint::DynamicDraw(pipeline, point);
        });
    }

    auto receiver(const CRhinoViewport& viewport, ON_2iPoint window) const -> std::optional<CRhinoObjRef> {
        return part_ < list_->rows.parts.size() ? receiver_of(picks_of(document_, viewport, window), input().onto) : std::nullopt;
    }

private:
    auto input() const -> const rasm_rhino_input& { return list_->rows.parts[part_].input; }

    display::State& state_;
    std::shared_ptr<display::List> list_;
    CRhinoDoc& document_;
    std::optional<CRhinoObjRef> receiver_;
    std::uint32_t part_;
    display::Clock::time_point last_at_;
};

}

// --- [GESTURES]

struct Gesture {
    std::weak_ptr<display::List> list;
    std::function<void(std::uint32_t part, CRhinoDoc& document)> entered;
    std::function<void(Hold held, display::Clock::time_point now)> ended;
    std::optional<Hold> held{};
    std::uint32_t document;
    display::Clock::time_point boot_epoch;
    display::Clock::time_point last_at;
    id monitor{};
};

namespace {

auto view_under(std::uint32_t document, NSEvent* event) -> std::optional<CRhinoView&> {
    NSWindow* const window = event.window;
    CRhinoViewIterator views{document};
    for (CRhinoView* view = views.First(); view != nullptr; view = views.Next()) {
        NSView* const shown = view->OSXView();
        if (shown.window == window && [shown mouse:[shown convertPoint:event.locationInWindow fromView:nil] inRect:shown.bounds]) {
            return *view;
        }
    }
    return std::nullopt;
}

struct Change {
    rasm_rhino_range components;
    double factor;
    double offset;
};

auto change_of(const display::List& list, std::uint32_t part, std::optional<CRhinoView&> view, NSEvent* event) -> std::optional<Change> {
    const bool turns = event.type == NSEventTypeRotate;
    const std::span<const rasm_rhino_motion> held = display::drag_slice(list.rows, part, list.rows.motions, &rasm_rhino_drag::motions);
    const auto found = std::ranges::find_if(
        held, [turns](const rasm_rhino_motion& motion) { return motion.kind == (turns ? rasm_rhino_motion_kind_rotate : rasm_rhino_motion_kind_scale) && (!turns || motion.components.count == 1U); });
    if (found == held.end()) {
        return std::nullopt;
    }
    const bool away = turns && view && plane_of(found->plane).transform([&view](const ON_Plane& plane) { return plane.zaxis * view->ActiveViewport().VP().CameraZ() < 0.0; }).value_or(false);
    return turns ? Change{.components = found->components, .factor = 1.0, .offset = (away ? -1.0 : 1.0) * ON_RadiansFromDegrees(static_cast<double>(event.rotation))}
                 : Change{.components = found->components, .factor = 1.0 + event.magnification, .offset = 0.0};
}

auto pointer_over(const CRhinoView& view, NSEvent* event, display::Clock::time_point now) -> std::expected<Pointer, Refusal> {
    NSView* const shown = view.OSXView();
    const NSPoint local = [shown convertPoint:event.locationInWindow fromView:nil];
    const CRhinoViewport& viewport = view.ActiveViewport();
    return dpi_of(viewport).and_then([&](double dpi) {
        return pointer_in(viewport,
                          ON_2iPoint{static_cast<int>(std::lround(local.x * dpi)), static_cast<int>(std::lround((shown.flipped ? local.y : NSHeight(shown.bounds) - local.y) * dpi))},
                          std::nullopt,
                          std::nullopt,
                          event,
                          now);
    });
}

auto handle_event(Gesture& gesture, NSEvent* event, display::Clock::time_point now) -> bool {
    const std::shared_ptr<display::List> list = gesture.list.lock();
    const std::optional<std::uint32_t> part = gesture.held ? gesture.held->part() : list == nullptr || list->interaction.pressed ? std::nullopt : list->interaction.hovered;
    const std::optional<CRhinoView&> view = part ? view_under(gesture.document, event) : std::nullopt;
    if (list == nullptr || !part || (!gesture.held && !view)) {
        return false;
    }
    if (event.type == NSEventTypePressure) {
        CRhinoDoc* const document = view ? view->GetDocument() : nullptr;
        const bool forced = document != nullptr && event.stage == 2 && event.stageTransition > 0.0
                            && step_of(*list, *part).transform([&list](std::uint32_t component) { return format_of(*list, component).kind != rasm_rhino_format_kind_item; }).value_or(false);
        if (forced) {
            std::invoke(gesture.entered, *part, *document);
        }
        return forced;
    }
    const std::optional<Change> change = change_of(*list, *part, view, event);
    if (change && !gesture.held && view) {
        if (std::expected<Hold, Refusal> pressed =
                pointer_over(*view, event, now).and_then([&](const Pointer& pointer) { return press(list, *part, view->ActiveViewport(), pointer, gesture.document); })) {
            gesture.held.emplace(*std::move(pressed));
        }
    }
    if (!change || !gesture.held) {
        return false;
    }
    for (const std::uint32_t component : display::indices_of(change->components)) {
        move(*list, *gesture.held, component, (list->values[component].current * change->factor) + change->offset, now);
    }
    if ((event.phase & NSEventPhaseEnded) != 0U) {
        std::invoke(gesture.ended, *std::exchange(gesture.held, std::nullopt), now);
    } else if ((event.phase & NSEventPhaseCancelled) != 0U) {
        cancel(*list, *std::exchange(gesture.held, std::nullopt), now);
    }
    return true;
}

}

Gestures::Gestures(std::weak_ptr<display::List> list,
                   std::uint32_t document,
                   std::function<void(std::uint32_t part, CRhinoDoc& document)> entered,
                   std::function<void(Hold held, display::Clock::time_point now)> ended,
                   display::Clock::time_point now,
                   double uptime_seconds)
    : gesture_(std::make_shared<Gesture>(Gesture{
          .list = std::move(list),
          .entered = std::move(entered),
          .ended = std::move(ended),
          .document = document,
          .boot_epoch = now - std::chrono::duration_cast<display::Clock::duration>(std::chrono::duration<double>{uptime_seconds}),
          .last_at = now,
      })) {
    const std::shared_ptr<Gesture> gesture = gesture_;
    gesture_->monitor =
        [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskRotate | NSEventMaskMagnify | NSEventMaskPressure
                                              handler:^NSEvent* _Nullable(NSEvent* _Nonnull event) {
                                                  return contain(false,
                                                                 [&] {
                                                                     const Protected_region region;
                                                                     const display::Clock::time_point event_at =
                                                                         gesture->boot_epoch + std::chrono::duration_cast<display::Clock::duration>(std::chrono::duration<double>{event.timestamp});
                                                                     gesture->last_at = event_at;
                                                                     return handle_event(*gesture, event, event_at);
                                                                 })
                                                             ? nil
                                                             : event;
                                              }];
}

Gestures::~Gestures() {
    if (const id monitor = std::exchange(gesture_->monitor, nil); monitor != nil) {
        [NSEvent removeMonitor:monitor];
    }
    if (const std::shared_ptr<display::List> list = gesture_->list.lock(); list != nullptr && gesture_->held) {
        cancel(*list, *std::exchange(gesture_->held, std::nullopt), gesture_->last_at);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [POINTERS]

auto modifiers() -> std::uint32_t { return modifiers_of(NSApp.currentEvent); }

auto pointer_of(const CRhinoMouseEventArgs& mouse, const ON_3dPoint& point, display::Clock::time_point now) -> Pointer {
    NSEvent* const event = NSApp.currentEvent;
    return {
        .point = point,
        .ray = mouse.MouseFrustumLine(),
        .screen = ON_2dPoint{mouse.MousePositionDP()},
        .pressure = pressure_of(event),
        .at = now,
        .modifiers = modifiers_of(event),
    };
}

auto pointer_at(const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const CRhinoGetPoint&> getter, display::Clock::time_point now) -> std::expected<Pointer, Refusal> {
    ON_Xform screen;
    return require(viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen), Refusal::missing).and_then([&] {
        return pointer_through(viewport, ON_2dPoint{screen * point}, point, getter, NSApp.currentEvent, now);
    });
}

auto context_at(const CRhinoViewport& viewport, ON_2dPoint screen) -> std::optional<CRhinoPickContext> {
    CRhinoPickContext context;
    context.m_view = viewport.ParentView();
    return viewport.VP().GetFrustumLine(screen.x, screen.y, context.m_pick_line) && viewport.SetClippingRegionTransformation(ON_Round(screen.x), ON_Round(screen.y), context.m_pick_region)
               ? std::optional{context}
               : std::nullopt;
}

// --- [EVENTS]

namespace {

auto encode(const Event& event, std::span<const double> values) -> rasm_rhino_display_event {
    return {
        .values = values.empty() ? nullptr : values.data(),
        .text = event.text.empty() ? nullptr : event.text.data(),
        .replacement = event.replacement ? &*event.replacement : nullptr,
        .value_count = values.size(),
        .text_count = event.text.size(),
        .xform = std::bit_cast<rasm_rhino_xform>(event.xform),
        .point = std::bit_cast<rasm_rhino_point>(event.point),
        .object = event.object,
        .edit = event.edit,
        .kind = event.kind,
    };
}

auto release(display::List& list, Hold& held, display::Clock::time_point now) -> void {
    held.lowering.stop();
    if (held.drag) {
        display::enter(list, interaction_with(list, std::nullopt), now);
    }
}

auto abandon(display::List& list, std::uint32_t document) -> void {
    display::restore(list);
    notify(list, {.object = {.document = document, .id = {}}, .kind = rasm_rhino_display_event_kind_canceled});
}

}

auto raise(const display::List& list, const Event& event) -> std::expected<void, Refusal> { return list.registration.ask(encode(event, display::values_of(list, &display::Value::current))); }

auto notify(const display::List& list, const Event& event) -> void { list.registration.notify(encode(event, display::values_of(list, &display::Value::current))); }

auto result_of(const std::expected<void, Refusal>& outcome) noexcept -> CRhinoCommand::result {
    return outcome ? CRhinoCommand::success : outcome.error() == Refusal::declined ? CRhinoCommand::cancel : CRhinoCommand::failure;
}

auto drop(display::List& list, Hold held, display::Clock::time_point now, std::optional<void*&> replacement) -> std::expected<void, Refusal> {
    release(list, held, now);
    const std::expected<void, Refusal> outcome = raise(list, {.replacement = replacement, .object = {.document = held.document, .id = {}}, .kind = rasm_rhino_display_event_kind_dropped});
    if (!outcome) {
        abandon(list, held.document);
    }
    display::hold(list);
    return outcome;
}

auto cancel(display::List& list, Hold held, display::Clock::time_point now) -> void {
    release(list, held, now);
    abandon(list, held.document);
}

// --- [ROUTES]

namespace {

auto accepts(CRhinoGet::result result) noexcept -> bool { return result == CRhinoGet::point || result == CRhinoGet::number || result == CRhinoGet::nothing; }

auto hold(const std::shared_ptr<display::List>& list, std::uint32_t part, const CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, display::Clock::time_point now) -> CRhinoCommand::result {
    const Pointer pointer = pointer_of(mouse, mouse.MousePosition3d(), now);
    const CRhinoViewport* const viewport = mouse.Viewport();
    std::expected<Hold, Refusal> pressed = viewport == nullptr ? std::unexpected{Refusal::missing} : press(list, part, *viewport, pointer, document.RuntimeSerialNumber());
    if (!pressed) {
        return CRhinoCommand::nothing;
    }
    Drag_subject subject{list, std::nullopt, document.RuntimeSerialNumber(), now};
    subject.take(*std::move(pressed), pointer.screen);
    CRhinoGet::result result = CRhinoGet::cancel;
    CRhinoCommand::result command_result = CRhinoCommand::cancel;
    {
        Defined_drag getter{subject};
        subject.constrain(getter);
        getter.SetDocument(document.RuntimeSerialNumber());
        result = getter.GetPoint(nullptr, true);
        command_result = getter.CommandResult();
    }
    const display::Clock::time_point finished = subject.last_at();
    std::optional<Hold> held = subject.release();
    if (held && accepts(result)) {
        return result_of(drop(*list, *std::move(held), finished));
    }
    if (held) {
        cancel(*list, *std::move(held), finished);
    }
    return command_result;
}

auto carry(display::State& state, const std::shared_ptr<display::List>& list, std::uint32_t part, CRhinoDoc& document, display::Clock::time_point now) -> CRhinoCommand::result {
    const rasm_rhino_range tooltip = list->rows.parts[part].tooltip;
    Carry_getter getter{state, list, document, part, now};
    getter.SetDocument(document.RuntimeSerialNumber());
    if (tooltip.count != 0U) {
        getter.SetCommandPrompt(display::text_of(list->rows, tooltip));
    }
    getter.PermitObjectSnap(FALSE);
    display::enter(*list, interaction_with(*list, display::Press{.part = part, .faulted = false}), now);
    const CRhinoGet::result result = getter.GetPoint(nullptr, true);
    const display::Clock::time_point finished = getter.last_at();
    const CRhinoView* const view = getter.View();
    const std::optional<CRhinoObjRef> receiver = result == CRhinoGet::point && view != nullptr ? getter.receiver(view->ActiveViewport(), getter.Point2d()) : std::nullopt;
    const CRhinoObject* const object = receiver ? receiver->Object() : nullptr;
    const CRhinoCommand::result ran =
        object == nullptr || part >= list->rows.parts.size()
            ? getter.CommandResult()
            : result_of(raise(*list, {.point = getter.Point(), .object = identity_of(*object), .edit = list->rows.parts[part].input.edit, .kind = rasm_rhino_display_event_kind_ran}));
    display::enter(*list, interaction_with(*list, std::nullopt), finished);
    return ran;
}

auto window_pick_of(CRhinoView& view, const ON_4iRect& rectangle) -> std::optional<CRhinoPickContext> {
    const CRhinoViewport& viewport = view.ActiveViewport();
    ON_2iPoint low{rectangle.left, rectangle.top};
    ON_2iPoint high{rectangle.right, rectangle.bottom};
    viewport.ClientToScreenPort(low);
    viewport.ClientToScreenPort(high);
    CRhinoPickContext context;
    if (!viewport.SetClippingRegionTransformation(ON_4iRect{low.x, low.y, high.x, high.y}, context.m_pick_region)) {
        return std::nullopt;
    }
    context.m_view = &view;
    context.m_pick_style = CRhinoPickContext::window_pick;
    context.UpdateClippingPlanes();
    return context;
}

auto enclose(const std::shared_ptr<display::List>& list, std::uint32_t part, const CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, display::Clock::time_point now) -> CRhinoCommand::result {
    const std::uint32_t keys = modifiers();
    const auto chooses = (keys & NSEventModifierFlagCommand) != 0U ? +[](bool selected, bool inside) { return selected && !inside; }
                         : (keys & NSEventModifierFlagShift) != 0U ? +[](bool selected, bool inside) { return selected || inside; }
                                                                   : +[](bool, bool inside) { return inside; };
    const ON_2fPoint client = mouse.MousePositionDP();
    const POINT corner{.x = static_cast<decltype(POINT::x)>(std::lround(client.x)), .y = static_cast<decltype(POINT::y)>(std::lround(client.y))};
    CRhinoGetPoint getter;
    getter.SetDocument(document.RuntimeSerialNumber());
    const CRhinoGet::result result = getter.Get2dRectangle(mouse.View(), &corner);
    if (part >= list->rows.parts.size() || list->rows.parts[part].input.kind != rasm_rhino_input_kind_enclose) {
        return CRhinoCommand::nothing;
    }
    const rasm_rhino_input input = list->rows.parts[part].input;
    CRhinoView* const view = getter.View();
    const std::optional<CRhinoPickContext> context = result == CRhinoGet::rect2d && view != nullptr ? window_pick_of(*view, getter.Rectangle2d()) : std::nullopt;
    const CRhinoDisplayPipeline* const pipeline = view == nullptr ? nullptr : view->ActiveViewport().DisplayPipeline();
    const std::span<const rasm_rhino_join> members = display::slice(list->rows.joins, input.joins);
    const std::vector<std::uint32_t> flags = members | std::views::transform(&rasm_rhino_join::component) | std::ranges::to<std::vector>();
    std::expected<Hold, Refusal> pressed = context && pipeline != nullptr ? press(list, flags, document.RuntimeSerialNumber()) : std::unexpected{Refusal::declined};
    if (!pressed) {
        return getter.CommandResult();
    }
    const display::Reader reader{*list, display::evaluation_of(*list, *pipeline, now), part};
    const ON_3dPointArray places = places_of(reader, input.places);
    for (const auto [place, join] : std::views::zip(places, members)) {
        double depth = 0.0;
        double distance = 0.0;
        const bool inside = context->PickPoint(reader.placement().sized * place, &depth, &distance);
        move(*list, *pressed, join.component, chooses(display::equal(list->values[join.component].current, 1.0), inside) ? 1.0 : 0.0, now);
    }
    return result_of(drop(*list, *std::move(pressed), now));
}

auto enter_number(const std::shared_ptr<display::List>& list, double number, std::uint32_t document, display::Clock::time_point now) -> std::expected<void, Refusal> {
    const std::optional<std::uint32_t> component = fallback_of(*list).and_then([&list](std::uint32_t part) { return step_of(*list, part); });
    std::expected<Hold, Refusal> pressed = component ? press(list, std::span{&*component, 1U}, document) : std::unexpected{Refusal::declined};
    if (pressed && apply_move(*list, *pressed, *component, display::typed_value(format_of(*list, *component), number), now)) {
        return drop(*list, *std::move(pressed), now);
    }
    if (pressed) {
        cancel(*list, *std::move(pressed), now);
    }
    return {};
}

auto revert(display::List& list, std::span<const double> start, std::uint32_t document) -> void {
    if (start.size() == list.values.size()) {
        for (const auto [component, value] : std::views::zip(std::views::iota(0U), start)) {
            display::track(list, component, value, value);
        }
    }
    display::hold(list);
    notify(list, {.object = {.document = document, .id = {}}, .kind = rasm_rhino_display_event_kind_canceled});
    display::redraw(list);
}

auto gizmo(display::State& state, std::shared_ptr<display::List> list, const CRhinoDoc& document, display::Clock::time_point now) -> std::expected<void, Refusal> {
    const std::uint32_t serial = document.RuntimeSerialNumber();
    const std::vector<double> start = display::values_of(*list, &display::Value::current);
    if (std::ranges::none_of(list->rows.parts, [](const rasm_rhino_part& part) { return part.input.kind == rasm_rhino_input_kind_hold; })) {
        return std::unexpected{Refusal::declined};
    }
    display::Clock::time_point cursor = now;
    for (;;) {
        Drag_subject subject{list, state, serial, cursor};
        CRhinoGet::result result = CRhinoGet::cancel;
        double number = 0.0;
        {
            Defined_drag getter{subject};
            getter.SetDocument(serial);
            getter.AcceptNothing(TRUE);
            result = getter.GetPoint(nullptr, true);
            if (result == CRhinoGet::number) {
                number = getter.Number();
            }
        }
        cursor = subject.last_at();
        std::optional<Hold> held = subject.release();
        if (!accepts(result)) {
            if (held) {
                release(*list, *held, cursor);
            }
            revert(*list, start, serial);
            return std::unexpected{Refusal::declined};
        }
        const std::expected<void, Refusal> placed = held                          ? drop(*list, *std::move(held), cursor)
                                                    : result == CRhinoGet::number ? enter_number(list, number, serial, cursor)
                                                                                  : std::expected<void, Refusal>{};
        if (result == CRhinoGet::nothing || placed.error_or(Refusal::declined) != Refusal::declined) {
            return placed;
        }
    }
}

}

auto drag(display::State& state, const std::shared_ptr<display::List>& list, std::uint32_t part, CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, display::Clock::time_point now)
    -> CRhinoCommand::result {
    switch (list->rows.parts[part].input.kind) {
    case rasm_rhino_input_kind_hold:
        return hold(list, part, document, mouse, now);
    case rasm_rhino_input_kind_carry:
        return carry(state, list, part, document, now);
    case rasm_rhino_input_kind_enclose:
        return enclose(list, part, document, mouse, now);
    case rasm_rhino_input_kind_passive:
    case rasm_rhino_input_kind_press:
    case rasm_rhino_input_kind_choose:
        return CRhinoCommand::nothing;
    }
    unreachable_enumerator();
}

namespace {

auto start_list_drag(const rasm_rhino_session& session, rasm_rhino_handle handle, std::uint32_t document, display::Clock::time_point now) -> std::expected<void, Refusal> {
    display::State& state = *session.display;
    return state.lists.find(handle).transform([](std::shared_ptr<display::List>& found) { return found; }).and_then([&state, document, now](std::shared_ptr<display::List> list) {
        return document_of(document).and_then([&state, &list, now](CRhinoDoc& target) { return gizmo(state, std::move(list), target, now); });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_input_list_drag(rasm_rhino_session* session, rasm_rhino_handle handle, uint32_t document) noexcept {
    const display::Clock::time_point now = display::Clock::now();
    return boundary([session, handle, document, now] {
        return present(session, Refusal::invalid).and_then([handle, document, now](rasm_rhino_session& held) { return start_list_drag(held, handle, document, now); });
    });
}

}
