#include "rhino/input/drags.hpp"

#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSView.h>
#import <Foundation/NSGeometry.h>
#include <boost/scope/scope_exit.hpp>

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
#include <vector>

#include "rhino/display/lists.h"
#include "rhino/display/lists.hpp"
#include "rhino/display/state.hpp"
#include "rhino/input/input.h"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/main_thread.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::input {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr NSEventMask gestured = NSEventMaskRotate | NSEventMaskMagnify | NSEventMaskPressure;

}

// --- [SERVICES] ------------------------------------------------------------------------

// --- [LOWERING]

namespace {

auto follows(const display::List& list) noexcept -> bool { return has_flag(list.rows.presence, RasmRhinoPresenceFlagBitsFollows); }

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

auto encode(const Event& event, std::span<const double> values) -> RasmRhinoDisplayEvent {
    return {
        .values = values.empty() ? nullptr : values.data(),
        .text = event.text.empty() ? nullptr : event.text.data(),
        .replacement = event.replacement ? &*event.replacement : nullptr,
        .value_count = values.size(),
        .text_count = event.text.size(),
        .xform = std::bit_cast<RasmRhinoXform>(event.xform),
        .point = std::bit_cast<RasmRhinoPoint>(event.point),
        .object = event.object,
        .edit = event.edit,
        .kind = event.kind,
    };
}

}

struct Lowering::Loop final : std::enable_shared_from_this<Lowering::Loop> {
    explicit Loop(std::weak_ptr<display::List> lowered) noexcept
        : list{std::move(lowered)} {}

    auto run(Now& clock) -> void {
        const std::shared_ptr<display::List> lowered = list.lock();
        const display::Clock::time_point now = clock();
        if (lowered == nullptr) {
            waiting = false;
        } else if (const display::Clock::time_point due = std::max(started + std::chrono::duration_cast<display::Clock::duration>(std::chrono::duration<double>{lowered->rows.refresh}), ended + cost);
                   now < due) {
            schedule(due - now);
        } else {
            lower(*lowered, now, clock);
        }
    }

    auto schedule(display::Clock::duration delay) -> void {
        timer.arm(delay, [weak = weak_from_this()] {
            if (const std::shared_ptr<Loop> loop = weak.lock()) {
                loop->run(display::Clock::now);
            }
        });
    }

    auto lower(display::List& lowered, display::Clock::time_point now, Now& clock) -> void {
        timer.disarm();
        waiting = false;
        started = now;
        if (follows(lowered) && !lowered.pending) {
            currents.assign_range(lowered.values | std::views::transform(&display::Value::current));
            const std::expected<void, Refusal> outcome = lowered.registration.ask(encode({.kind = RasmRhinoDisplayEventKindMoved}, currents));
            if (outcome || outcome.error() == Refusal::Declined) {
                mark_fault(lowered, !outcome, clock());
            }
            display::redraw(lowered);
        }
        ended = clock();
        cost = ended - started;
    }

    std::weak_ptr<display::List> list;
    std::vector<double> currents;
    Timer timer;
    display::Clock::time_point started{};
    display::Clock::time_point ended{};
    display::Clock::duration cost{};
    bool waiting{};
};

Lowering::Lowering(std::weak_ptr<display::List> list)
    : loop_{std::make_shared<Loop>(std::move(list))} {}

auto Lowering::mark() -> void {
    const std::shared_ptr<display::List> list = loop_->list.lock();
    if (list != nullptr && follows(*list) && !std::exchange(loop_->waiting, true)) {
        loop_->schedule(display::Clock::duration::zero());
    }
}

auto Lowering::stop() -> void { loop_.reset(); }

// --- [POINTERS]

namespace {

auto dpi_of(const CRhinoViewport& viewport) -> std::expected<double, Refusal> {
    return present(viewport.DisplayPipeline(), Refusal::Missing).transform([](const CRhinoDisplayPipeline& pipeline) { return static_cast<double>(pipeline.DpiScale()); });
}

auto port_of(const CRhinoViewport& viewport, ON_2iPoint window) -> ON_2iPoint {
    static_cast<void>(viewport.ClientToScreenPort(window));
    return window;
}

auto modifiers_of(NSEvent* event) -> std::uint32_t { return static_cast<std::uint32_t>(event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask); }

auto pressure_of(NSEvent* event) -> std::optional<double> { return event.type == NSEventTypeLeftMouseDragged ? std::optional{static_cast<double>(event.pressure)} : std::nullopt; }

auto pointer_through(const CRhinoViewport& viewport, ON_2dPoint screen, std::optional<ON_3dPoint> point, std::optional<const CRhinoGetPoint&> getter, NSEvent* event, display::Clock::time_point now)
    -> std::expected<Pointer, Refusal> {
    ON_Line ray;
    return require(viewport.VP().GetFrustumLine(screen.x, screen.y, ray), Refusal::Missing).transform([&] {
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
    const ON_2iPoint port = port_of(viewport, window);
    return pointer_through(viewport, ON_2dPoint{static_cast<double>(port.x), static_cast<double>(port.y)}, point, getter, event, now);
}

}

// --- [GETTERS]

Subject::~Subject() = default;

DefinedDrag::DefinedDrag(Subject& subject)
    : subject_{subject} {
    AcceptNumber(true);
    ConstrainDistanceFromBasePoint(0.0);
    apply(Settings{}, *this);
    SetCommandPrompt(subject.prompt());
}

auto DefinedDrag::CalculateTransform(CRhinoViewport& viewport, const ON_3dPoint&, ON_Xform& xform) -> BOOL32 {
    const std::optional<ON_Xform> moved = pointer_ ? subject_.on_move(viewport, *pointer_) : std::nullopt;
    if (moved) {
        xform = *moved;
    }
    return moved ? TRUE : FALSE;
}

auto DefinedDrag::OnMouseDown(CRhinoViewport& viewport, UINT, const ON_3dPoint& point, const ON_2iPoint* window) -> void {
    pointer_ = window == nullptr ? std::unexpected{Refusal::Missing} : pointer_in(viewport, *window, point, *this, NSApp.currentEvent, display::Clock::now());
    if (pointer_) {
        subject_.on_press(*this, viewport, *pointer_);
    }
}

auto DefinedDrag::OnMouseMove(CRhinoViewport& viewport, UINT flags, const ON_3dPoint& point, const ON_2iPoint* window) -> void {
    pointer_ = window == nullptr ? std::unexpected{Refusal::Missing} : pointer_in(viewport, *window, point, *this, NSApp.currentEvent, display::Clock::now());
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
}

auto DefinedDrag::DynamicDraw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& point) -> void {
    subject_.on_draw(pipeline, point, display::Clock::now());
    CRhinoGetXform::DynamicDraw(pipeline, point);
}

// --- [SUBJECTS]

namespace {

auto format_of(const display::List& list [[clang::lifetimebound]], std::uint32_t component) -> const RasmRhinoFormat& { return list.rows.formats[list.rows.components[component].format]; }

auto step_of(const display::List& list, std::uint32_t part) -> std::optional<std::uint32_t> {
    const RasmRhinoRange step = list.rows.parts[part].step;
    return step.count == 0U ? std::nullopt : std::optional{step.first};
}

auto fallback_of(const display::List& list) -> std::optional<std::uint32_t> {
    auto holds = std::views::indices(static_cast<std::uint32_t>(list.rows.parts.size()))
                 | std::views::filter([&list](std::uint32_t part) { return list.rows.parts[part].input.kind == RasmRhinoInputKindHold; });
    return list.interaction.focused.or_else([&holds] -> std::optional<std::uint32_t> {
        const auto first = std::ranges::begin(holds);
        return first != std::ranges::end(holds) && std::ranges::next(first) == std::ranges::end(holds) ? std::optional{*first} : std::nullopt;
    });
}

auto guide(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& from, const ON_3dPoint& to) -> void {
    const ON_Color prior = pipeline.SetObjectColor(RhinoApp().AppSettings().TrackingColor());
    pipeline.DrawDottedLine(from, to);
    static_cast<void>(pipeline.SetObjectColor(prior));
}

auto tag(CRhinoDisplayPipeline& pipeline, const Capture& capture, const display::Reader& reader, display::Clock::time_point now) -> void {
    ON_Xform screen;
    if (capture.name.IsEmpty() || !pipeline.VP().GetXform(ON::world_cs, ON::screen_cs, screen)) {
        return;
    }
    const display::Look look = display::look_of(reader, now);
    const RasmRhinoStyle& row = look.row;
    const auto dpi = static_cast<double>(pipeline.DpiScale());
    const ON_3dPoint at = screen * capture.at;
    const display::Run run = display::measure(capture.name, reader.rows().fonts[row.font], look.font_size * dpi, static_cast<double>(row.tracking) * dpi, row.flags);
    display::label(pipeline, run, display::anchor_of(run, ON_2dPoint{at.x + (look.extent * dpi), at.y}, 0.0, row, dpi), look, false);
}

class DragSubject final : public Subject {
public:
    DragSubject(std::shared_ptr<display::List> list, std::optional<display::State&> drawing, std::uint32_t document)
        : list_{std::move(list)}, drawing_{drawing}, document_{document} {}

    // --- [PRESSING]

    auto on_press(CRhinoGetPoint& getter, CRhinoViewport& viewport, const Pointer& pointer) -> void override {
        const std::optional<std::uint32_t> part =
            held_ ? std::nullopt
                  : display::pick(*list_, viewport, pointer.screen, display::Selection{.inputs = hold_inputs}).transform([](const display::Hit& hit) { return hit.part; }).or_else([this] {
                        return fallback_of(*list_);
                    });
        if (std::expected<Hold, Refusal> pressed = part ? press(list_, *part, viewport, pointer, document_) : std::unexpected{Refusal::Missing}) {
            take(*std::move(pressed), pointer.screen);
            constrain(getter);
        }
    }

    auto take(Hold held, ON_2dPoint origin) -> void {
        held_.emplace(std::move(held));
        origin_ = origin;
    }

    auto constrain(CRhinoGetPoint& getter) const -> void {
        if (const std::optional<const Drag&> held = drag()) {
            apply(held->settings, getter);
        }
    }

    auto release() -> std::optional<Hold> { return std::exchange(held_, std::nullopt); }

    // --- [MOVING]

    auto on_move(CRhinoViewport& viewport, const Pointer& pointer) -> std::optional<ON_Xform> override {
        if (!held_) {
            return std::nullopt;
        }
        const auto tolerance = static_cast<double>(RhinoApp().AppSettings().MouseSettings().m_mouse_move_grip_tol);
        dragging_ = dragging_ || pointer.typed.has_value() || !origin_ || dpi_of(viewport).transform([&](double dpi) { return origin_->DistanceTo(pointer.screen) > tolerance * dpi; }).value_or(false);
        if (!dragging_) {
            return ON_Xform::IdentityTransformation;
        }
        const std::expected<ON_Xform, Refusal> placed = input::apply_move(*list_, *held_, viewport, [&] {
            Pointer typed = pointer;
            typed.typed = component().and_then(
                [this, &pointer](std::uint32_t component) { return pointer.typed.transform([&](double number) { return display::typed_value(format_of(*list_, component), number); }); });
            return typed;
        }());
        return placed ? std::optional{*placed} : std::nullopt;
    }

    // --- [SHOWING]

    auto on_draw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint&, display::Clock::time_point now) -> void override {
        if (drawing_) {
            display::draw(*list_, *drawing_, pipeline, display::Selection{}, now);
        }
        const std::optional<const Drag&> held = drag();
        if (held && held->capture) {
            guide(pipeline, held->sampled, held->capture->at);
            pipeline.DrawActivePoint(held->capture->at);
            tag(pipeline, *held->capture, display::Reader{*list_, display::evaluation_of(*list_, pipeline, now), held->part}, now);
        }
        if (held && held->clamped) {
            guide(pipeline, display::evaluation_of(*list_, pipeline, now).placements[held->part].origin, held->sampled);
        }
    }

    auto pane() const -> std::optional<Pane> override {
        return component().transform([this](std::uint32_t component) {
            const RasmRhinoFormat& format = format_of(*list_, component);
            return Pane{
                .value = list_->values[component].current / display::typed_value(format, 1.0),
                .distance = format.kind == RasmRhinoFormatKindLength,
                .drawn = drag().transform([this](const Drag& held) { return list_->rows.parts[held.part].readout.count != 0U; }).value_or(false),
            };
        });
    }

    auto prompt() const -> ON_wString override {
        return held_.and_then(&Hold::part)
            .or_else([this] { return fallback_of(*list_); })
            .and_then([this](std::uint32_t part) {
                const RasmRhinoRange tooltip = list_->rows.parts[part].tooltip;
                return tooltip.count == 0U ? std::nullopt : std::optional{display::text_of(list_->rows, tooltip)};
            })
            .value_or(ON_wString::EmptyString);
    }

private:
    auto drag() const [[clang::lifetimebound]] -> std::optional<const Drag&> { return held_ && held_->drag ? std::optional<const Drag&>{*held_->drag} : std::nullopt; }

    auto component() const -> std::optional<std::uint32_t> {
        return drag().and_then([this](const Drag& held) { return step_of(*list_, held.part); }).or_else([this] {
            return held_.and_then([](const Hold& held) { return held.increments.empty() ? std::nullopt : std::optional{held.increments.keys().front()}; });
        });
    }

    std::shared_ptr<display::List> list_;
    std::optional<display::State&> drawing_;
    std::optional<Hold> held_{};
    std::optional<ON_2dPoint> origin_{};
    std::uint32_t document_;
    bool dragging_{};
};

}

// --- [CARRYING]

namespace {

auto picks_of(const CRhinoDoc& document, const CRhinoViewport& viewport, ON_2iPoint window) -> CRhinoObjRefArray {
    const ON_2iPoint port = port_of(viewport, window);
    CRhinoObjRefArray picked;
    if (std::optional<CRhinoPickContext> context = context_at(viewport, ON_2dPoint{static_cast<double>(port.x), static_cast<double>(port.y)})) {
        context->m_pick_mode = viewport.DisplayModeIsShaded() ? CRhinoPickContext::shaded_pick : CRhinoPickContext::wireframe_pick;
        context->m_bSkipSelected = false;
        context->UpdateClippingPlanes();
        static_cast<void>(document.PickObjects(*context, picked, true));
    }
    return picked;
}

auto receiver_of(const CRhinoObjRefArray& picked, RasmRhinoObjectType onto) -> std::optional<CRhinoObjRef> {
    const auto taken = std::ranges::find_if(picked, [onto](const CRhinoObjRef& reference) {
        const CRhinoObject* const object = reference.Object();
        return object != nullptr && (static_cast<std::uint32_t>(object->ObjectType()) & onto) != 0U;
    });
    return taken == picked.end() ? std::nullopt : std::optional{*taken};
}

class CarryGetter final : public CRhinoGetPoint {
public:
    CarryGetter(display::State& state, display::List& list, CRhinoDoc& document, std::uint32_t part)
        : state_{state}, list_{list}, document_{document}, part_{part} {}

    auto OnMouseMove(CRhinoViewport& viewport, UINT flags, const ON_3dPoint& point, const ON_2iPoint* window) -> void override {
        const CRhinoObjRefArray picked = window == nullptr ? CRhinoObjRefArray{} : picks_of(document_, viewport, *window);
        receiver_ = receiver_of(picked, input().onto);
        mark_fault(list_, picked.Count() > 0 && !receiver_, display::Clock::now());
        CRhinoGetPoint::OnMouseMove(viewport, flags, point, window);
    }

    auto DynamicDraw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& point) -> void override {
        const display::Clock::time_point now = display::Clock::now();
        display::Evaluation& evaluation = display::evaluation_of(list_, pipeline, now);
        if (const CRhinoObject* const object = receiver_ ? receiver_->Object() : nullptr) {
            pipeline.DrawObject(object, nullptr, display::style_look_of(list_, evaluation, input().candidate_style, RasmRhinoStyleStateHover).stroke);
        }
        {
            pipeline.PushModelTransform(pipeline.ModelTransform() * ON_Xform::TranslationTransformation(point - evaluation.placements[part_].origin));
            const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopModelTransform(); }};
            display::draw(list_, state_, pipeline, display::Selection{.parts = RasmRhinoRange{.first = part_, .count = 1U}}, now);
        }
        CRhinoGetPoint::DynamicDraw(pipeline, point);
    }

    auto receiver(const CRhinoViewport& viewport, ON_2iPoint window) const -> std::optional<CRhinoObjRef> { return receiver_of(picks_of(document_, viewport, window), input().onto); }

private:
    auto input() const -> const RasmRhinoInput& { return list_.rows.parts[part_].input; }

    display::State& state_;
    display::List& list_;
    CRhinoDoc& document_;
    std::optional<CRhinoObjRef> receiver_;
    std::uint32_t part_;
};

}

// --- [GESTURES]

struct Gesture {
    std::weak_ptr<display::List> list;
    std::function<void(std::uint32_t part, CRhinoDoc& document)> entered;
    std::function<void(Hold held)> ended;
    std::optional<Hold> held{};
    std::uint32_t document;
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

auto motion_of(const display::List& list, std::uint32_t part, RasmRhinoMotionKind kind) -> std::optional<RasmRhinoMotion> {
    const RasmRhinoInput& input = list.rows.parts[part].input;
    if (input.kind != RasmRhinoInputKindHold) {
        return std::nullopt;
    }
    const std::span<const RasmRhinoMotion> held = display::slice(list.rows.motions, list.rows.drags[input.drag].motions);
    const auto found = std::ranges::find_if(held, [kind](const RasmRhinoMotion& motion) { return motion.kind == kind && (kind != RasmRhinoMotionKindRotate || motion.components.count == 1U); });
    return found == held.end() ? std::nullopt : std::optional{*found};
}

auto in_phase(NSEvent* event, NSEventPhase phase) -> bool { return (event.phase & phase) != 0U; }

struct Change {
    RasmRhinoRange components;
    double factor;
    double offset;
};

auto change_of(const display::List& list, std::uint32_t part, std::optional<CRhinoView&> view, NSEvent* event) -> std::optional<Change> {
    const bool turns = event.type == NSEventTypeRotate;
    return motion_of(list, part, turns ? RasmRhinoMotionKindRotate : RasmRhinoMotionKindScale).transform([&](const RasmRhinoMotion& motion) {
        if (!turns) {
            return Change{.components = motion.components, .factor = 1.0 + static_cast<double>(event.magnification), .offset = 0.0};
        }
        const bool away = view && plane_of(motion.plane).transform([&view](const ON_Plane& plane) { return plane.zaxis * view->ActiveViewport().VP().CameraZ() < 0.0; }).value_or(false);
        return Change{.components = motion.components, .factor = 1.0, .offset = (away ? -1.0 : 1.0) * ON_RadiansFromDegrees(static_cast<double>(event.rotation))};
    });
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
                            && step_of(*list, *part).transform([&list](std::uint32_t component) { return format_of(*list, component).kind != RasmRhinoFormatKindItem; }).value_or(false);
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
    if (in_phase(event, NSEventPhaseEnded)) {
        std::invoke(gesture.ended, *std::exchange(gesture.held, std::nullopt));
    } else if (in_phase(event, NSEventPhaseCancelled)) {
        cancel(*list, *std::exchange(gesture.held, std::nullopt), now);
    }
    return true;
}

}

Gestures::Gestures(std::weak_ptr<display::List> list, std::uint32_t document, std::function<void(std::uint32_t part, CRhinoDoc& document)> entered, std::function<void(Hold held)> ended, Now& clock)
    : gesture_{std::make_shared<Gesture>(Gesture{.list = std::move(list), .entered = std::move(entered), .ended = std::move(ended), .document = document})}, clock_{clock} {
    const auto handle = [&clock, gesture = gesture_](NSEvent* event) {
        const ProtectedRegion region;
        return handle_event(*gesture, event, clock()) ? nil : event;
    };
    gesture_->monitor = [NSEvent addLocalMonitorForEventsMatchingMask:gestured
                                                              handler:^NSEvent* _Nullable(NSEvent* _Nonnull event) {
                                                                  return handle(event);
                                                              }];
}

Gestures::~Gestures() {
    if (const id monitor = std::exchange(gesture_->monitor, nil); monitor != nil) {
        [NSEvent removeMonitor:monitor];
    }
    if (const std::shared_ptr<display::List> list = gesture_->list.lock(); list != nullptr && gesture_->held) {
        cancel(*list, *std::exchange(gesture_->held, std::nullopt), clock_());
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
    return require(viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen), Refusal::Missing).and_then([&] {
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

auto currents_of(const display::List& list) -> std::vector<double> { return list.values | std::views::transform(&display::Value::current) | std::ranges::to<std::vector>(); }

auto release(display::List& list, Hold& held, display::Clock::time_point now) -> void {
    held.lowering.stop();
    if (held.drag) {
        display::enter(list, interaction_with(list, std::nullopt), now);
    }
}

auto abandon(display::List& list, std::uint32_t document) -> void {
    display::restore(list);
    notify(list, {.object = {.document = document, .id = {}}, .kind = RasmRhinoDisplayEventKindCanceled});
}

}

auto raise(const display::List& list, const Event& event) -> std::expected<void, Refusal> { return list.registration.ask(encode(event, currents_of(list))); }

auto notify(const display::List& list, const Event& event) -> void { list.registration.notify(encode(event, currents_of(list))); }

auto result_of(const std::expected<void, Refusal>& outcome) noexcept -> CRhinoCommand::result {
    return outcome ? CRhinoCommand::success : outcome.error() == Refusal::Declined ? CRhinoCommand::cancel : CRhinoCommand::failure;
}

auto drop(display::List& list, Hold held, display::Clock::time_point now, std::optional<void*&> replacement) -> std::expected<void, Refusal> {
    release(list, held, now);
    const std::expected<void, Refusal> outcome = raise(list, {.replacement = replacement, .object = {.document = held.document, .id = {}}, .kind = RasmRhinoDisplayEventKindDropped});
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

auto hold(const std::shared_ptr<display::List>& list, std::uint32_t part, const CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, Now& clock) -> CRhinoCommand::result {
    const Pointer pointer = pointer_of(mouse, mouse.MousePosition3d(), clock());
    const CRhinoViewport* const viewport = mouse.Viewport();
    std::expected<Hold, Refusal> pressed = viewport == nullptr ? std::unexpected{Refusal::Missing} : press(list, part, *viewport, pointer, document.RuntimeSerialNumber());
    if (!pressed) {
        return CRhinoCommand::nothing;
    }
    DragSubject subject{list, std::nullopt, document.RuntimeSerialNumber()};
    subject.take(*std::move(pressed), pointer.screen);
    DefinedDrag getter{subject};
    subject.constrain(getter);
    getter.SetDocument(document.RuntimeSerialNumber());
    const CRhinoGet::result result = getter.GetPoint(nullptr, true);
    std::optional<Hold> held = subject.release();
    if (held && accepts(result)) {
        return result_of(drop(*list, *std::move(held), clock()));
    }
    if (held) {
        cancel(*list, *std::move(held), clock());
    }
    return getter.CommandResult();
}

auto carry(display::State& state, display::List& list, std::uint32_t part, CRhinoDoc& document, Now& clock) -> CRhinoCommand::result {
    const RasmRhinoPart& carried = list.rows.parts[part];
    CarryGetter getter{state, list, document, part};
    getter.SetDocument(document.RuntimeSerialNumber());
    if (carried.tooltip.count != 0U) {
        getter.SetCommandPrompt(display::text_of(list.rows, carried.tooltip));
    }
    getter.PermitObjectSnap(FALSE);
    display::enter(list, interaction_with(list, display::Press{.part = part, .faulted = false}), clock());
    const CRhinoGet::result result = getter.GetPoint(nullptr, true);
    const CRhinoView* const view = getter.View();
    const std::optional<CRhinoObjRef> receiver = result == CRhinoGet::point && view != nullptr ? getter.receiver(view->ActiveViewport(), getter.Point2d()) : std::nullopt;
    const CRhinoObject* const object = receiver ? receiver->Object() : nullptr;
    const CRhinoCommand::result ran = object == nullptr
                                          ? getter.CommandResult()
                                          : result_of(raise(list, {.point = getter.Point(), .object = identity_of(*object), .edit = carried.input.edit, .kind = RasmRhinoDisplayEventKindRan}));
    display::enter(list, interaction_with(list, std::nullopt), clock());
    return ran;
}

auto window_pick_of(CRhinoView& view, const ON_4iRect& rectangle) -> std::optional<CRhinoPickContext> {
    const CRhinoViewport& viewport = view.ActiveViewport();
    const ON_2iPoint low = port_of(viewport, ON_2iPoint{rectangle.left, rectangle.top});
    const ON_2iPoint high = port_of(viewport, ON_2iPoint{rectangle.right, rectangle.bottom});
    CRhinoPickContext context;
    if (!viewport.SetClippingRegionTransformation(ON_4iRect{low.x, low.y, high.x, high.y}, context.m_pick_region)) {
        return std::nullopt;
    }
    context.m_view = &view;
    context.m_pick_style = CRhinoPickContext::window_pick;
    context.UpdateClippingPlanes();
    return context;
}

auto enclose(const std::shared_ptr<display::List>& list, std::uint32_t part, const CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, Now& clock) -> CRhinoCommand::result {
    const RasmRhinoInput& input = list->rows.parts[part].input;
    const std::uint32_t keys = modifiers();
    const auto chooses = (keys & NSEventModifierFlagCommand) != 0U ? +[](bool selected, bool inside) { return selected && !inside; }
                         : (keys & NSEventModifierFlagShift) != 0U ? +[](bool selected, bool inside) { return selected || inside; }
                                                                   : +[](bool, bool inside) { return inside; };
    const ON_2fPoint client = mouse.MousePositionDP();
    const POINT corner{.x = static_cast<decltype(POINT::x)>(std::lround(client.x)), .y = static_cast<decltype(POINT::y)>(std::lround(client.y))};
    CRhinoGetPoint getter;
    getter.SetDocument(document.RuntimeSerialNumber());
    const CRhinoGet::result result = getter.Get2dRectangle(mouse.View(), &corner);
    const display::Clock::time_point now = clock();
    CRhinoView* const view = getter.View();
    const std::optional<CRhinoPickContext> context = result == CRhinoGet::rect2d && view != nullptr ? window_pick_of(*view, getter.Rectangle2d()) : std::nullopt;
    const CRhinoDisplayPipeline* const pipeline = view == nullptr ? nullptr : view->ActiveViewport().DisplayPipeline();
    const std::span<const RasmRhinoJoin> members = display::slice(list->rows.joins, input.joins);
    const std::vector<std::uint32_t> flags = members | std::views::transform(&RasmRhinoJoin::component) | std::ranges::to<std::vector>();
    std::expected<Hold, Refusal> pressed = context && pipeline != nullptr ? press(list, flags, document.RuntimeSerialNumber()) : std::unexpected{Refusal::Declined};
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
    std::expected<Hold, Refusal> pressed = component ? press(list, std::span{&*component, 1U}, document) : std::unexpected{Refusal::Declined};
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
    notify(list, {.object = {.document = document, .id = {}}, .kind = RasmRhinoDisplayEventKindCanceled});
    display::redraw(list);
}

auto gizmo(display::State& state, const std::shared_ptr<display::List>& list, const CRhinoDoc& document, Now& clock) -> std::expected<void, Refusal> {
    const std::uint32_t serial = document.RuntimeSerialNumber();
    const std::vector<double> start = currents_of(*list);
    if (std::ranges::none_of(list->rows.parts, [](const RasmRhinoPart& part) { return part.input.kind == RasmRhinoInputKindHold; })) {
        return std::unexpected{Refusal::Declined};
    }
    for (;;) {
        DragSubject subject{list, state, serial};
        DefinedDrag getter{subject};
        getter.SetDocument(serial);
        getter.AcceptNothing(TRUE);
        const CRhinoGet::result result = getter.GetPoint(nullptr, true);
        const display::Clock::time_point now = clock();
        std::optional<Hold> held = subject.release();
        if (!accepts(result)) {
            if (held) {
                release(*list, *held, now);
            }
            revert(*list, start, serial);
            return std::unexpected{Refusal::Declined};
        }
        const std::expected<void, Refusal> placed = held                          ? drop(*list, *std::move(held), now)
                                                    : result == CRhinoGet::number ? enter_number(list, getter.Number(), serial, now)
                                                                                  : std::expected<void, Refusal>{};
        if (result == CRhinoGet::nothing || placed.error_or(Refusal::Declined) != Refusal::Declined) {
            return placed;
        }
    }
}

}

auto drag(display::State& state, const std::shared_ptr<display::List>& list, std::uint32_t part, CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, Now& clock) -> CRhinoCommand::result {
    switch (list->rows.parts[part].input.kind) {
    case RasmRhinoInputKindHold:
        return hold(list, part, document, mouse, clock);
    case RasmRhinoInputKindCarry:
        return carry(state, *list, part, document, clock);
    case RasmRhinoInputKindEnclose:
        return enclose(list, part, document, mouse, clock);
    case RasmRhinoInputKindPassive:
    case RasmRhinoInputKindPress:
    case RasmRhinoInputKindChoose:
        return CRhinoCommand::nothing;
    }
    unreachable_enumerator();
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_input_list_drag(RasmRhinoSession* session, RasmRhinoHandle handle, uint32_t document) noexcept {
    display::State& state = *session->display;
    return status_of(state.lists.find(handle).and_then(
        [&](std::shared_ptr<display::List>& found) { return document_of(document).and_then([&](CRhinoDoc& target) { return gizmo(state, found, target, display::Clock::now); }); }));
}

}
