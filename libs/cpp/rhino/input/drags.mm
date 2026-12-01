#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSView.h>
#import <CoreFoundation/CFRunLoop.h>
#import <Foundation/NSGeometry.h>
#import <Foundation/NSRunLoop.h>
#import <Foundation/NSTimer.h>

#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <cmath>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/display/drawing.h"
#include "rhino/display/drawing.hpp"
#include "rhino/display/state.hpp"
#include "rhino/input/parameters.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::input {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class SelectionMode : std::uint8_t {
    Replace,
    Add,
    Remove,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr NSEventMask gestured = NSEventMaskRotate | NSEventMaskMagnify | NSEventMaskPressure;

}

// --- [SERVICES] ------------------------------------------------------------------------

// --- [LOWERING]

namespace {

auto event_of(RasmRhinoDisplayEventKind kind, RasmRhinoObject object, const ON_3dPoint& point, std::uint32_t edit) -> RasmRhinoDisplayEvent {
    return {
        .values = nullptr,
        .text = nullptr,
        .replacement = nullptr,
        .value_count = 0U,
        .text_count = 0U,
        .xform = std::bit_cast<RasmRhinoXform>(ON_Xform::IdentityTransformation),
        .point = std::bit_cast<RasmRhinoPoint>(point),
        .object = object,
        .edit = edit,
        .kind = kind,
    };
}

auto nameless(std::uint32_t document) -> RasmRhinoObject { return {.document = document, .id = std::bit_cast<RasmRhinoUuid>(ON_nil_uuid)}; }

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

}

struct Lowering::Loop final : std::enable_shared_from_this<Lowering::Loop> {
    explicit Loop(std::weak_ptr<display::List> lowered) noexcept
        : list{std::move(lowered)} {}

    auto post() -> void {
        const std::weak_ptr<Loop> weak = weak_from_this();
        CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
            if (const std::shared_ptr<Loop> loop = weak.lock()) {
                loop->run(display::Clock::now);
            }
        });
        CFRunLoopWakeUp(CFRunLoopGetMain());
    }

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
        const std::weak_ptr<Loop> weak = weak_from_this();
        timer = [NSTimer timerWithTimeInterval:std::chrono::duration<double>{delay}.count()
                                       repeats:NO
                                         block:^(NSTimer* _Nonnull) {
                                             if (const std::shared_ptr<Loop> loop = weak.lock()) {
                                                 loop->run(display::Clock::now);
                                             }
                                         }];
        [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
    }

    auto lower(display::List& lowered, display::Clock::time_point now, Now& clock) -> void {
        cancel();
        started = now;
        if (follows(lowered)) {
            const RasmRhinoStatus status = raise(lowered, event_of(RasmRhinoDisplayEventKindMoved, nameless(CRhinoDoc::NullRuntimeSerialNumber), ON_3dPoint::Origin, 0U));
            if (status == RasmRhinoStatusDeclined || status == RasmRhinoStatusDone) {
                mark_fault(lowered, status == RasmRhinoStatusDeclined, clock());
            }
            display::redraw(lowered);
        }
        ended = clock();
        cost = ended - started;
    }

    auto cancel() -> void {
        [timer invalidate];
        timer = nil;
        waiting = false;
    }

    std::weak_ptr<display::List> list;
    NSTimer* timer = nil;
    display::Clock::time_point started{};
    display::Clock::time_point ended{};
    display::Clock::duration cost{};
    bool waiting = false;
};

Lowering::Lowering(std::weak_ptr<display::List> list)
    : loop_{std::make_shared<Loop>(std::move(list))} {}

auto Lowering::operator=(Lowering&& other) noexcept -> Lowering& {
    if (loop_ != nullptr && loop_ != other.loop_) {
        loop_->cancel();
    }
    loop_ = std::exchange(other.loop_, nullptr);
    return *this;
}

Lowering::~Lowering() {
    if (loop_ != nullptr) {
        loop_->cancel();
    }
}

auto Lowering::mark() -> void {
    const std::shared_ptr<display::List> list = loop_->list.lock();
    if (list != nullptr && follows(*list) && !std::exchange(loop_->waiting, true)) {
        loop_->post();
    }
}

// --- [POINTERS]

namespace {

auto dpi_of(const CRhinoViewport& viewport) -> std::optional<double> {
    const CRhinoDisplayPipeline* const pipeline = viewport.DisplayPipeline();
    return pipeline == nullptr ? std::nullopt : std::optional{static_cast<double>(pipeline->DpiScale())};
}

auto port_of(const CRhinoViewport& viewport, ON_2iPoint window) -> ON_2iPoint {
    static_cast<void>(viewport.ClientToScreenPort(window));
    return window;
}

auto modifiers_of(NSEvent* event) -> std::uint32_t { return static_cast<std::uint32_t>(event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask); }

auto pressure_of(NSEvent* event) -> std::optional<double> { return event.type == NSEventTypeLeftMouseDragged ? std::optional{static_cast<double>(event.pressure)} : std::nullopt; }

auto pointer_at(const CRhinoViewport& viewport,
                ON_2iPoint window,
                std::optional<ON_3dPoint> point,
                std::optional<CRhinoSnapEvent> snap,
                std::optional<double> typed,
                NSEvent* event,
                display::Clock::time_point now) -> std::optional<Pointer> {
    const ON_2iPoint port = port_of(viewport, window);
    const ON_2dPoint device{static_cast<double>(port.x), static_cast<double>(port.y)};
    return dpi_of(viewport).and_then([&](double dpi) -> std::optional<Pointer> {
        ON_Line ray;
        if (!viewport.VP().GetFrustumLine(device.x, device.y, ray)) {
            return std::nullopt;
        }
        return Pointer{
            .point = point.value_or(ray.ClosestPointTo(viewport.VP().TargetPoint())),
            .ray = ray,
            .pixel = ON_2dPoint{device.x / dpi, device.y / dpi},
            .snap = std::move(snap),
            .typed = typed,
            .pressure = pressure_of(event),
            .at = now,
            .modifiers = modifiers_of(event),
        };
    });
}

auto pointer_from(const CRhinoGetPoint& getter, const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<ON_2iPoint> window, display::Clock::time_point now) -> std::optional<Pointer> {
    const CRhinoSnapEvent& snap = getter.SnapEvent();
    double number = ON_UNSET_VALUE;
    const bool typing = getter.NumberPreview(&number);
    return window.and_then([&](ON_2iPoint shown) {
        return pointer_at(
            viewport, shown, point, snap.m_snap_mode == CRhinoAppSettings::os_none ? std::nullopt : std::optional{snap}, typing ? std::optional{number} : std::nullopt, NSApp.currentEvent, now);
    });
}

auto show(const Pane& pane) -> void {
    CRhinoApp& app = RhinoApp();
    if (pane.distance) {
        app.SetStatusBarDistancePane(pane.value);
    } else {
        app.SetStatusBarNumberPane(pane.value);
    }
    if (!pane.drawn && app.AppSettings().CursorToolTipSettings().m_bEnableCursorToolTips) {
        app.SetCursorToolTipNumberPane(pane.value, pane.distance);
    }
}

}

// --- [GETTERS]

DefinedDrag::DefinedDrag(Subject& subject, const Settings& settings)
    : subject_{subject}, pointer_{std::nullopt} {
    AcceptNumber(true);
    ConstrainDistanceFromBasePoint(0.0);
    apply(settings, *this);
    SetCommandPrompt(subject.prompt());
}

auto DefinedDrag::CalculateTransform(CRhinoViewport& viewport, const ON_3dPoint&, ON_Xform& xform) -> BOOL32 {
    const std::optional<ON_Xform> moved = pointer_.and_then([&](const Pointer& pointer) { return subject_.on_move(viewport, pointer); });
    if (moved) {
        xform = *moved;
    }
    return moved ? TRUE : FALSE;
}

auto DefinedDrag::OnMouseDown(CRhinoViewport& viewport, UINT, const ON_3dPoint& point, const ON_2iPoint* pixel) -> void {
    pointer_ = pointer_from(*this, viewport, point, pixel == nullptr ? std::nullopt : std::optional{*pixel}, display::Clock::now());
    if (const std::optional<std::reference_wrapper<const Settings>> settings = pointer_.and_then([&](const Pointer& pointer) { return subject_.on_press(viewport, pointer); })) {
        apply(settings->get(), *this);
    }
}

auto DefinedDrag::OnMouseMove(CRhinoViewport& viewport, UINT flags, const ON_3dPoint& point, const ON_2iPoint* pixel) -> void {
    pointer_ = pointer_from(*this, viewport, point, pixel == nullptr ? std::nullopt : std::optional{*pixel}, display::Clock::now());
    CRhinoGetXform::OnMouseMove(viewport, flags, point, pixel);
    if (const std::optional<Pane> pane = subject_.pane()) {
        show(*pane);
    }
}

auto DefinedDrag::DynamicDraw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& point) -> void {
    subject_.on_draw(pipeline, point, display::Clock::now());
    CRhinoGetXform::DynamicDraw(pipeline, point);
}

// --- [SUBJECTS]

namespace {

auto parts_of(const display::List& list) -> RasmRhinoRange { return {.first = 0U, .count = static_cast<std::uint32_t>(list.rows.parts.size())}; }

auto format_of(const display::List& list [[clang::lifetimebound]], std::uint32_t component) -> const RasmRhinoFormat& { return list.rows.formats[list.rows.components[component].format]; }

auto step_of(const display::List& list, std::uint32_t part) -> std::optional<std::uint32_t> {
    const RasmRhinoRange step = list.rows.parts[part].step;
    return step.count == 0U ? std::nullopt : std::optional{step.first};
}

auto fallback_of(const display::List& list) -> std::optional<std::uint32_t> {
    auto holds = std::views::iota(0U, parts_of(list).count) | std::views::filter([&list](std::uint32_t part) { return list.rows.parts[part].input.kind == RasmRhinoInputKindHold; });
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

class DragSubject final : public Subject {
public:
    DragSubject(std::shared_ptr<display::List> list, std::optional<std::reference_wrapper<display::State>> drawing, std::uint32_t document, std::optional<Hold> held, std::optional<ON_2dPoint> origin)
        : list_{std::move(list)}, drawing_{drawing}, held_{std::move(held)}, origin_{origin}, document_{document} {}

    // --- [PRESSING]

    auto on_press(CRhinoViewport& viewport, const Pointer& pointer) -> std::optional<std::reference_wrapper<const Settings>> override {
        if (held_) {
            return std::nullopt;
        }
        if (std::optional<std::expected<Hold, Refusal>> made =
                pick_part(viewport, pointer).or_else([this] { return fallback_of(*list_); }).transform([&](std::uint32_t part) { return press(list_, part, viewport, pointer, document_); });
            made && *made) {
            held_.emplace(**std::move(made));
            origin_ = pointer.pixel;
        }
        return held_.transform([](const Hold& held) { return std::cref(held.settings); });
    }

    auto settings() const -> const Settings& { return held_->settings; }

    auto release() -> std::optional<Hold> { return std::exchange(held_, std::nullopt); }

    // --- [MOVING]

    auto on_move(CRhinoViewport& viewport, const Pointer& pointer) -> std::optional<ON_Xform> override {
        if (!held_) {
            return std::nullopt;
        }
        const auto tolerance = static_cast<double>(RhinoApp().AppSettings().MouseSettings().m_mouse_move_grip_tol);
        dragging_ = dragging_ || pointer.typed.has_value() || origin_.transform([&pointer, tolerance](const ON_2dPoint& from) { return from.DistanceTo(pointer.pixel) > tolerance; }).value_or(true);
        if (!dragging_) {
            return ON_Xform::IdentityTransformation;
        }
        const std::expected<ON_Xform, Refusal> placed = input::apply_move(*list_, *held_, viewport, with_typed(pointer));
        return placed ? std::optional{*placed} : std::nullopt;
    }

    // --- [SHOWING]

    auto on_draw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint&, display::Clock::time_point now) -> void override {
        if (drawing_) {
            display::draw(*list_, drawing_->get(), pipeline, display::Selection{.port = std::nullopt, .inputs = std::nullopt, .parts = parts_of(*list_), .depth = display::Depth::Every}, now);
        }
        if (held_ && held_->capture) {
            draw_capture(pipeline, *held_, *held_->capture, now);
        }
        if (held_ && held_->clamped && held_->part) {
            guide(pipeline, display::evaluation_of(*list_, pipeline, now).placements[*held_->part].origin, held_->sampled);
        }
    }

    auto pane() const -> std::optional<Pane> override {
        return held_.and_then([this](const Hold& held) { return held.part.and_then([&](std::uint32_t part) { return component_of(held, part); }); }).transform([this](std::uint32_t component) {
            const RasmRhinoFormat& format = format_of(*list_, component);
            return Pane{
                .value = list_->values[component].current / input::typed_value(format, 1.0),
                .distance = format.kind == RasmRhinoFormatKindLength,
                .drawn = list_->rows.parts[*held_->part].readout.count != 0U,
            };
        });
    }

    auto prompt() const -> ON_wString override {
        const std::optional<std::uint32_t> part = held_ ? held_->part : fallback_of(*list_);
        return part.transform([this](std::uint32_t index) { return list_->rows.parts[index].tooltip; })
            .and_then([this](RasmRhinoRange tooltip) { return tooltip.count == 0U ? std::nullopt : std::optional{display::text_of(list_->rows, tooltip)}; })
            .value_or(ON_wString::EmptyString);
    }

private:
    auto pick_part(const CRhinoViewport& viewport, const Pointer& pointer) const -> std::optional<std::uint32_t> {
        return dpi_of(viewport)
            .and_then([&](double dpi) {
                return display::pick(*list_,
                                     viewport,
                                     ON_2dPoint{pointer.pixel.x * dpi, pointer.pixel.y * dpi},
                                     display::Selection{.port = std::nullopt, .inputs = hold_inputs, .parts = parts_of(*list_), .depth = display::Depth::Every});
            })
            .transform([](const display::Hit& hit) { return hit.part; });
    }

    auto component_of(const Hold& held, std::uint32_t part) const -> std::optional<std::uint32_t> {
        return step_of(*list_, part).or_else([&held] { return held.components.empty() ? std::nullopt : std::optional{held.components.front()}; });
    }

    auto with_typed(Pointer pointer) const -> Pointer {
        const std::optional<std::uint32_t> component = held_->part.and_then([this](std::uint32_t part) { return component_of(*held_, part); });
        pointer.typed = component.and_then([this, &pointer](std::uint32_t at) { return pointer.typed.transform([&](double number) { return input::typed_value(format_of(*list_, at), number); }); });
        return pointer;
    }

    auto draw_capture(CRhinoDisplayPipeline& pipeline, const Hold& held, const Capture& capture, display::Clock::time_point now) const -> void {
        guide(pipeline, held.sampled, capture.at);
        pipeline.DrawActivePoint(capture.at);
        ON_Xform screen;
        if (!held.part || capture.name.IsEmpty() || !pipeline.VP().GetXform(ON::world_cs, ON::screen_cs, screen)) {
            return;
        }
        const display::Look look = display::look_of(*list_, display::evaluation_of(*list_, pipeline, now), *held.part, now);
        const RasmRhinoStyle& row = look.row.get();
        const auto dpi = static_cast<double>(pipeline.DpiScale());
        const ON_3dPoint at = screen * capture.at;
        const display::Run run = display::measure(capture.name, list_->rows.fonts[row.font], look.font_size * dpi, static_cast<double>(row.tracking) * dpi, row.flags);
        const ON_2dPoint anchor{at.x + (look.extent * dpi), at.y};
        const double inset_x = static_cast<double>(row.inset_x) * dpi;
        const double inset_y = static_cast<double>(row.inset_y) * dpi;
        display::fill(pipeline,
                      ON_4fRect{static_cast<float>(anchor.x + run.min.x - inset_x),
                                static_cast<float>(anchor.y - run.max.y - inset_y),
                                static_cast<float>(anchor.x + run.max.x + inset_x),
                                static_cast<float>(anchor.y - run.min.y + inset_y)},
                      look);
        display::write(pipeline, run, anchor, 0.0, look);
    }

    std::shared_ptr<display::List> list_;
    std::optional<std::reference_wrapper<display::State>> drawing_;
    std::optional<Hold> held_;
    std::optional<ON_2dPoint> origin_;
    std::uint32_t document_;
    bool dragging_ = false;
};

}

// --- [CARRYING]

namespace {

auto picks_of(const CRhinoDoc& document, const CRhinoViewport& viewport, ON_2iPoint port) -> CRhinoObjRefArray {
    CRhinoPickContext context;
    ON_Xform pick;
    CRhinoObjRefArray picked;
    if (viewport.GetPickXform(port.x, port.y, pick) && context.m_pick_region.SetObjectToClipTransformation(pick)
        && viewport.VP().GetFrustumLine(static_cast<double>(port.x), static_cast<double>(port.y), context.m_pick_line)) {
        context.m_view = viewport.ParentView();
        context.m_pick_style = CRhinoPickContext::point_pick;
        context.m_pick_mode = viewport.DisplayModeIsShaded() ? CRhinoPickContext::shaded_pick : CRhinoPickContext::wireframe_pick;
        context.m_bSkipSelected = false;
        context.UpdateClippingPlanes();
        static_cast<void>(document.PickObjects(context, picked, true));
    }
    return picked;
}

auto receiver_of(const CRhinoObjRefArray& picked, RasmRhinoObjectType onto) -> std::optional<CRhinoObjRef> {
    const auto indices = std::views::iota(0, picked.Count());
    const auto taken = std::ranges::find_if(indices, [&picked, onto](int index) {
        const CRhinoObject* const object = picked[index].Object();
        return object != nullptr && (static_cast<std::uint32_t>(object->ObjectType()) & onto) != 0U;
    });
    return taken == indices.end() ? std::nullopt : std::optional{picked[*taken]};
}

class CarryGetter final : public CRhinoGetPoint {
public:
    CarryGetter(display::State& state, display::List& list, CRhinoDoc& document, std::uint32_t part)
        : state_{state}, list_{list}, document_{document}, part_{part} {}

    auto OnMouseMove(CRhinoViewport& viewport, UINT flags, const ON_3dPoint& point, const ON_2iPoint* pixel) -> void override {
        const std::optional<CRhinoObjRefArray> picked = pixel == nullptr ? std::nullopt : std::optional{picks_of(document_, viewport, port_of(viewport, *pixel))};
        receiver_ = picked.and_then([this](const CRhinoObjRefArray& refs) { return receiver_of(refs, input().onto); });
        mark_fault(list_, picked.transform([this](const CRhinoObjRefArray& refs) { return refs.Count() > 0 && !receiver_; }).value_or(false), display::Clock::now());
        CRhinoGetPoint::OnMouseMove(viewport, flags, point, pixel);
    }

    auto DynamicDraw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& point) -> void override {
        const display::Clock::time_point now = display::Clock::now();
        display::Evaluation& evaluation = display::evaluation_of(list_, pipeline, now);
        if (const CRhinoObject* const object = receiver_ ? receiver_->Object() : nullptr) {
            pipeline.DrawObject(object, nullptr, display::style_look_of(list_, evaluation, input().candidate_style, RasmRhinoStyleStateHover).stroke);
        }
        pipeline.PushModelTransform(pipeline.ModelTransform() * ON_Xform::TranslationTransformation(point - evaluation.placements[part_].origin));
        display::draw(list_, state_, pipeline, display::Selection{.port = std::nullopt, .inputs = std::nullopt, .parts = {.first = part_, .count = 1U}, .depth = display::Depth::Every}, now);
        pipeline.PopModelTransform();
        CRhinoGetPoint::DynamicDraw(pipeline, point);
    }

    auto receiver(const CRhinoViewport& viewport, ON_2iPoint window) const -> std::optional<CRhinoObjRef> {
        return receiver_of(picks_of(document_, viewport, port_of(viewport, window)), input().onto);
    }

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

namespace {

struct Gesture {
    std::weak_ptr<display::List> list;
    std::function<void(std::uint32_t part)> entered;
    std::optional<Hold> held;
    std::uint32_t document;
};

auto view_under(const CRhinoDoc& document, NSEvent* event) -> std::optional<CRhinoView&> {
    ON_SimpleArray<CRhinoView*> views;
    static_cast<void>(document.GetViewList(views, CRhinoView::ViewTypeFilter::All));
    const auto indices = std::views::iota(0, views.Count());
    const auto found = std::ranges::find_if(indices, [&views, event](int index) {
        NSView* const shown = views[index]->OSXView();
        return shown.window == event.window && [shown mouse:[shown convertPoint:event.locationInWindow fromView:nil] inRect:shown.bounds];
    });
    return found == indices.end() ? std::nullopt : std::optional<CRhinoView&>{*views[*found]};
}

auto window_of(const CRhinoView& view, NSEvent* event) -> ON_2iPoint {
    NSView* const shown = view.OSXView();
    const NSPoint local = [shown convertPoint:event.locationInWindow fromView:nil];
    return ON_2iPoint{static_cast<int>(std::lround(local.x)), static_cast<int>(std::lround(shown.flipped ? local.y : NSHeight(shown.bounds) - local.y))};
}

auto motion_of(const display::List& list, std::uint32_t part, RasmRhinoMotionKind kind) -> std::optional<RasmRhinoMotion> {
    const RasmRhinoInput& input = list.rows.parts[part].input;
    if (input.kind != RasmRhinoInputKindHold) {
        return std::nullopt;
    }
    const RasmRhinoRange motions = list.rows.drags[input.drag].motions;
    const std::span<const RasmRhinoMotion> held = std::span{list.rows.motions}.subspan(motions.first, motions.count);
    const auto found = std::ranges::find_if(held, [kind](const RasmRhinoMotion& motion) { return motion.kind == kind && (kind != RasmRhinoMotionKindTurn || motion.components.count == 1U); });
    return found == held.end() ? std::nullopt : std::optional{*found};
}

auto numeric(const display::List& list, std::uint32_t part) -> bool {
    return step_of(list, part).transform([&list](std::uint32_t component) { return format_of(list, component).kind != RasmRhinoFormatKindItem; }).value_or(false);
}

auto in_phase(NSEvent* event, NSEventPhase phase) -> bool { return (event.phase & phase) != 0U; }

template <std::invocable<double> Next>
auto change_by(Gesture& gesture,
               const std::shared_ptr<display::List>& list,
               std::optional<CRhinoView&> view,
               std::uint32_t part,
               RasmRhinoRange components,
               NSEvent* event,
               display::Clock::time_point now,
               Next next) -> bool {
    if (!gesture.held) {
        const std::optional<Pointer> pointer =
            view.and_then([event, now](CRhinoView& shown) { return pointer_at(shown.ActiveViewport(), window_of(shown, event), std::nullopt, std::nullopt, std::nullopt, event, now); });
        if (std::expected<Hold, Refusal> made = pointer ? press(list, part, view->ActiveViewport(), *pointer, gesture.document) : std::unexpected{Refusal::Missing}; made) {
            gesture.held.emplace(*std::move(made));
        }
    }
    if (!gesture.held) {
        return false;
    }
    for (const std::uint32_t component : std::views::iota(components.first, components.first + components.count)) {
        move(*list, *gesture.held, component, std::invoke(next, list->values[component].current), now);
    }
    if (in_phase(event, NSEventPhaseEnded)) {
        std::array dropped{*std::exchange(gesture.held, std::nullopt)};
        drop(*list, dropped, now);
    } else if (in_phase(event, NSEventPhaseCancelled)) {
        cancel(*list, *std::exchange(gesture.held, std::nullopt), now);
    }
    return true;
}

auto handle_event(Gesture& gesture, NSEvent* event, display::Clock::time_point now) -> bool {
    const std::shared_ptr<display::List> list = gesture.list.lock();
    const CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(gesture.document);
    const std::optional<CRhinoView&> view = document == nullptr ? std::nullopt : view_under(*document, event);
    const std::optional<std::uint32_t> part = gesture.held ? gesture.held->part : list == nullptr || list->interaction.pressed || !view ? std::nullopt : list->interaction.hovered;
    if (list == nullptr || !part) {
        return false;
    }
    if (event.type == NSEventTypePressure) {
        const bool forced = event.stage == 2 && event.stageTransition > 0.0 && numeric(*list, *part);
        if (forced) {
            std::invoke(gesture.entered, *part);
        }
        return forced;
    }
    if (event.type == NSEventTypeRotate) {
        return motion_of(*list, *part, RasmRhinoMotionKindTurn)
            .transform([&](const RasmRhinoMotion& motion) {
                const bool away = view && plane_of(motion.plane).transform([&view](const ON_Plane& plane) { return plane.zaxis * view->ActiveViewport().VP().CameraZ() < 0.0; }).value_or(false);
                const double turned = (away ? -1.0 : 1.0) * ON_RadiansFromDegrees(static_cast<double>(event.rotation));
                return change_by(gesture, list, view, *part, motion.components, event, now, [turned](double current) { return current + turned; });
            })
            .value_or(false);
    }
    if (event.type == NSEventTypeMagnify) {
        return motion_of(*list, *part, RasmRhinoMotionKindScale)
            .transform([&](const RasmRhinoMotion& motion) {
                const double factor = 1.0 + static_cast<double>(event.magnification);
                return change_by(gesture, list, view, *part, motion.components, event, now, [factor](double current) { return current * factor; });
            })
            .value_or(false);
    }
    return false;
}

auto monitor_of(std::shared_ptr<Gesture> gesture, Now& clock) -> id {
    const auto handle = [&clock, held = std::move(gesture)](NSEvent* event) { return handle_event(*held, event, clock()) ? nil : event; };
    return [NSEvent addLocalMonitorForEventsMatchingMask:gestured
                                                 handler:^NSEvent* _Nullable(NSEvent* _Nonnull event) {
                                                     return handle(event);
                                                 }];
}

}

struct Gestures::Monitor {
    Monitor(std::shared_ptr<Gesture> held, Now& timing)
        : gesture{held}, clock{timing}, token{monitor_of(std::move(held), timing)} {}

    Monitor(const Monitor&) = delete("its AppKit monitor calls back through the gesture it captured");
    Monitor(Monitor&&) = delete("its AppKit monitor calls back through the gesture it captured");
    auto operator=(const Monitor&) -> Monitor& = delete("its AppKit monitor calls back through the gesture it captured");
    auto operator=(Monitor&&) -> Monitor& = delete("its AppKit monitor calls back through the gesture it captured");

    ~Monitor() {
        if (token != nil) {
            [NSEvent removeMonitor:token];
        }
        if (const std::shared_ptr<display::List> list = gesture->list.lock(); list != nullptr && gesture->held) {
            cancel(*list, *std::exchange(gesture->held, std::nullopt), clock());
        }
    }

    std::shared_ptr<Gesture> gesture;
    Now& clock;
    id token;
};

Gestures::Gestures(std::weak_ptr<display::List> list, std::uint32_t document, std::function<void(std::uint32_t part)> entered, Now& clock)
    : monitor_{std::make_unique<Monitor>(std::make_shared<Gesture>(Gesture{.list = std::move(list), .entered = std::move(entered), .held = std::nullopt, .document = document}), clock)} {}

Gestures::~Gestures() = default;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GETTERS]

namespace {

auto constrain(CRhinoGetPoint& getter, const ON_Curve& curve, const Geometric&, bool off) -> bool { return getter.Constrain(curve, off) != 0; }

auto constrain(CRhinoGetPoint& getter, const ON_Surface& surface, const Geometric&, bool off) -> bool { return getter.Constrain(surface, off) != 0; }

auto constrain(CRhinoGetPoint& getter, const ON_Brep& brep, const Geometric& geometric, bool off) -> bool { return getter.Constrain(brep, geometric.wire_density, geometric.face, off) != 0; }

auto constrain(CRhinoGetPoint& getter, const ON_Mesh& mesh, const Geometric& geometric, bool off) -> bool { return getter.ConstrainEx(mesh, off, geometric.offset) != 0; }

auto constrain(CRhinoGetPoint& getter, const ON_SubD& subd, const Geometric& geometric, bool off) -> bool { return getter.ConstrainEx(subd, off, geometric.offset) != 0; }

template <std::derived_from<ON_Geometry>... Classes>
auto constrain(CRhinoGetPoint& getter, const Geometric& geometric, bool off) -> bool {
    return (... || cast<Classes>(*geometric.geometry).transform([&](const Classes& shape) { return constrain(getter, shape, geometric, off); }).value_or(false));
}

}

auto apply(const Settings& settings, CRhinoGetPoint& getter) -> void {
    const auto flag = [mask = settings.flags](RasmRhinoDragFlagBits bit) { return has_flag(mask, bit); };
    const auto permits = [&flag](RasmRhinoDragFlagBits bit) -> BOOL32 { return flag(bit) ? TRUE : FALSE; };
    auto* const xform = dynamic_cast<CRhinoGetXform*>(&getter);
    static_cast<void>(settings.constraint.visit(Overloaded{
        [](std::monostate) { return true; },
        [&getter](const ON_Line& line) { return getter.Constrain(line) != 0; },
        [&getter](const ON_Arc& arc) { return getter.Constrain(arc) != 0; },
        [&getter](const ON_Circle& circle) { return getter.Constrain(circle) != 0; },
        [&getter, &settings](const ON_Plane& plane) { return getter.Constrain(plane, settings.elevator != 0) != 0; },
        [&getter](const ON_Sphere& sphere) { return getter.Constrain(sphere) != 0; },
        [&getter](const ON_Cylinder& cylinder) { return getter.Constrain(cylinder) != 0; },
        [&getter, &flag](const Geometric& geometric) { return constrain<ON_Curve, ON_Surface, ON_Brep, ON_Mesh, ON_SubD>(getter, geometric, flag(RasmRhinoDragFlagBitsOffObject)); },
        [&getter, &flag](ConstructionPlane) { return getter.ConstrainToConstructionPlane(flag(RasmRhinoDragFlagBitsThroughBase), flag(RasmRhinoDragFlagBitsProjectsSnaps)) != 0; },
        [&getter](TargetPlane) { return getter.ConstrainToTargetPlane() != 0; },
        [&getter](const VirtualPlane& virtual_plane) { return getter.ConstrainToVirtualCPlaneIntersection(virtual_plane.plane) != 0; },
    }));
    if (settings.base && xform != nullptr) {
        xform->SetBasePoint(*settings.base, true);
    } else if (settings.base) {
        getter.SetBasePoint(*settings.base, true);
    }
    if (settings.base_object) {
        getter.SetBaseObjRef(*settings.base_object);
    }
    if (settings.distance) {
        getter.ConstrainDistanceFromBasePoint(*settings.distance);
    }
    static_cast<void>(getter.AddSnapPoints(static_cast<int>(settings.snap_points.size()), settings.snap_points.data()));
    for (const ON_3dPoint& point : settings.construction_points) {
        static_cast<void>(getter.AddConstructionPoint(point));
    }
    getter.PermitObjectSnap(permits(RasmRhinoDragFlagBitsObjectSnap));
    getter.PermitOrthoSnap(permits(RasmRhinoDragFlagBitsOrtho));
    if (settings.base && flag(RasmRhinoDragFlagBitsTrackingLine)) {
        getter.DrawLineFromPoint(*settings.base, TRUE);
    }
    getter.PermitFromOption(permits(RasmRhinoDragFlagBitsFrom));
    getter.PermitTabMode(flag(RasmRhinoDragFlagBitsTab));
    getter.EnableCurveSnapTangentBar(permits(RasmRhinoDragFlagBitsCurveMarks));
    getter.EnableCurveSnapPerpBar(permits(RasmRhinoDragFlagBitsCurveMarks));
    getter.EnableCurveSnapArrow(permits(RasmRhinoDragFlagBitsCurveMarks));
    getter.PermitElevatorMode(settings.elevator);
    if (xform != nullptr) {
        for (const CRhinoObjRef& preview : settings.previews) {
            if (const CRhinoObject* const object = preview.Object()) {
                xform->AppendObject(object);
            }
        }
    }
}

auto apply(const Settings& settings, CRhinoGripUserInterfaceObject& grip) -> void {
    grip.ClearConstraints();
    grip.ClearSnapPoints();
    static_cast<void>(settings.constraint.visit(Overloaded{
        [&grip](const ON_Line& line) { return grip.Constrain(line); },
        [&grip](const ON_Arc& arc) { return grip.Constrain(arc); },
        [&grip](const ON_Circle& circle) { return grip.Constrain(circle); },
        [&grip](const Geometric& geometric) { return cast<ON_Curve>(*geometric.geometry).transform([&grip](const ON_Curve& curve) { return grip.Constrain(curve); }).value_or(false); },
        [](const auto&) { return false; },
    }));
    grip.PermitObjectSnap(has_flag(settings.flags, RasmRhinoDragFlagBitsObjectSnap));
    static_cast<void>(grip.AddSnapPoints(static_cast<int>(settings.snap_points.size()), settings.snap_points.data()));
}

// --- [EVENTS]

namespace {

auto stop(Lowering) -> void {}

auto finish(display::List& list, std::optional<std::uint32_t> part, display::Clock::time_point now) -> void {
    if (part) {
        display::enter(list, interaction_with(list, std::nullopt), now);
    }
    if (list.pending) {
        display::define(list, *std::move(list.pending));
    }
}

auto drop_event(std::span<Hold> held) -> RasmRhinoDisplayEvent {
    if (held.empty()) {
        verbose_abort("drop without a held gesture");
    }
    for (Hold& gesture : held) {
        stop(std::move(gesture.lowering));
    }
    return event_of(RasmRhinoDisplayEventKindDropped, nameless(held.front().document), ON_3dPoint::Origin, 0U);
}

auto end_drop(display::List& list, std::span<const Hold> held, display::Clock::time_point now) -> void {
    display::hold(list);
    finish(list, held.front().part, now);
}

auto currents_of(const display::List& list) -> std::vector<double> { return list.values | std::views::transform(&display::Value::current) | std::ranges::to<std::vector>(); }

auto with_values(RasmRhinoDisplayEvent event, std::span<const double> values) -> RasmRhinoDisplayEvent {
    event.values = values.empty() ? nullptr : values.data();
    event.value_count = values.size();
    return event;
}

}

auto raise(const display::List& list, RasmRhinoDisplayEvent event) -> RasmRhinoStatus {
    const std::vector<double> values = currents_of(list);
    return list.registration.ask(with_values(event, values));
}

auto notify(const display::List& list, RasmRhinoDisplayEvent event) -> void {
    const std::vector<double> values = currents_of(list);
    list.registration.tell(with_values(event, values));
}

auto drop(display::List& list, std::span<Hold> held, std::optional<void*&> replacement, display::Clock::time_point now) -> RasmRhinoStatus {
    RasmRhinoDisplayEvent event = drop_event(held);
    event.replacement = replacement ? &*replacement : nullptr;
    const RasmRhinoStatus status = raise(list, event);
    end_drop(list, held, now);
    return status;
}

auto drop(display::List& list, std::span<Hold> held, display::Clock::time_point now) -> void {
    notify(list, drop_event(held));
    end_drop(list, held, now);
}

auto cancel(display::List& list, Hold held, display::Clock::time_point now) -> void {
    stop(std::move(held.lowering));
    display::restore(list);
    notify(list, event_of(RasmRhinoDisplayEventKindCanceled, nameless(held.document), ON_3dPoint::Origin, 0U));
    finish(list, held.part, now);
}

// --- [ROUTES]

namespace {

auto pointer_of(const CRhinoMouseEventArgs& mouse, display::Clock::time_point now) -> Pointer {
    NSEvent* const event = NSApp.currentEvent;
    const ON_2fPoint pixel = mouse.MousePositionLP();
    return {
        .point = mouse.MousePosition3d(),
        .ray = mouse.MouseFrustumLine(),
        .pixel = ON_2dPoint{static_cast<double>(pixel.x), static_cast<double>(pixel.y)},
        .snap = std::nullopt,
        .typed = std::nullopt,
        .pressure = pressure_of(event),
        .at = now,
        .modifiers = modifiers_of(event),
    };
}

auto end_drag(display::List& list, DragSubject& subject, CRhinoGet::result result, display::Clock::time_point now) -> void {
    if (std::optional<Hold> held = subject.release(); held && (result == CRhinoGet::point || result == CRhinoGet::number || result == CRhinoGet::nothing)) {
        std::array dropped{*std::move(held)};
        drop(list, dropped, now);
    } else if (held) {
        cancel(list, *std::move(held), now);
    }
}

auto hold(const std::shared_ptr<display::List>& list, std::uint32_t part, const CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, Now& clock) -> CRhinoCommand::result {
    const Pointer pointer = pointer_of(mouse, clock());
    const CRhinoViewport* const viewport = mouse.Viewport();
    std::expected<Hold, Refusal> pressed = viewport == nullptr ? std::unexpected{Refusal::Missing} : press(list, part, *viewport, pointer, document.RuntimeSerialNumber());
    if (!pressed) {
        return CRhinoCommand::nothing;
    }
    DragSubject subject{list, std::nullopt, document.RuntimeSerialNumber(), *std::move(pressed), pointer.pixel};
    DefinedDrag getter{subject, subject.settings()};
    getter.SetDocument(document.RuntimeSerialNumber());
    const CRhinoGet::result result = getter.GetPoint(nullptr, true);
    end_drag(*list, subject, result, clock());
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
    if (const CRhinoObject* const object = receiver ? receiver->Object() : nullptr) {
        notify(list, event_of(RasmRhinoDisplayEventKindRan, identity_of(*object), getter.Point(), carried.input.edit));
    }
    finish(list, part, clock());
    return getter.CommandResult();
}

auto selection_mode_of(std::uint32_t modifiers) -> SelectionMode {
    return (modifiers & NSEventModifierFlagCommand) != 0U ? SelectionMode::Remove : (modifiers & NSEventModifierFlagShift) != 0U ? SelectionMode::Add : SelectionMode::Replace;
}

auto choose(SelectionMode selecting, bool held, bool inside) -> bool {
    switch (selecting) {
    case SelectionMode::Replace:
        return inside;
    case SelectionMode::Add:
        return held || inside;
    case SelectionMode::Remove:
        return held && !inside;
    }
    unreachable_enumerator();
}

auto window_pick_of(CRhinoView& view, const ON_4iRect& rectangle) -> std::optional<CRhinoPickContext> {
    const CRhinoViewport& viewport = view.ActiveViewport();
    const ON_2iPoint low = port_of(viewport, ON_2iPoint{rectangle.left, rectangle.top});
    const ON_2iPoint high = port_of(viewport, ON_2iPoint{rectangle.right, rectangle.bottom});
    CRhinoPickContext context;
    ON_Xform pick;
    if (!viewport.GetPickXform(ON_4iRect{low.x, low.y, high.x, high.y}, pick) || !context.m_pick_region.SetObjectToClipTransformation(pick)) {
        return std::nullopt;
    }
    context.m_view = &view;
    context.m_pick_style = CRhinoPickContext::window_pick;
    context.UpdateClippingPlanes();
    return context;
}

auto enclose(const std::shared_ptr<display::List>& list, std::uint32_t part, const CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, Now& clock) -> CRhinoCommand::result {
    const RasmRhinoInput& input = list->rows.parts[part].input;
    const SelectionMode selecting = selection_mode_of(modifiers_of(NSApp.currentEvent));
    const ON_2fPoint pixel = mouse.MousePositionLP();
    const POINT corner{.x = static_cast<decltype(POINT::x)>(std::lround(pixel.x)), .y = static_cast<decltype(POINT::y)>(std::lround(pixel.y))};
    CRhinoGetPoint getter;
    getter.SetDocument(document.RuntimeSerialNumber());
    const CRhinoGet::result result = getter.Get2dRectangle(mouse.View(), &corner);
    const display::Clock::time_point now = clock();
    CRhinoView* const view = getter.View();
    const std::optional<CRhinoPickContext> context = result == CRhinoGet::rect2d && view != nullptr ? window_pick_of(*view, getter.Rectangle2d()) : std::nullopt;
    const CRhinoDisplayPipeline* const pipeline = view == nullptr ? nullptr : view->ActiveViewport().DisplayPipeline();
    const std::span<const RasmRhinoJoin> members = std::span{list->rows.joins}.subspan(input.joins.first, input.joins.count);
    const std::vector<std::uint32_t> flags = members | std::views::transform(&RasmRhinoJoin::component) | std::ranges::to<std::vector>();
    std::expected<Hold, Refusal> pressed = context && pipeline != nullptr ? press(list, flags, document.RuntimeSerialNumber()) : std::unexpected{Refusal::Declined};
    if (!pressed) {
        return getter.CommandResult();
    }
    display::Evaluation& evaluation = display::evaluation_of(*list, *pipeline, now);
    const ON_Xform placed = evaluation.placements[part].sized;
    const std::span<const RasmRhinoScalar> places = std::span{list->rows.scalars}.subspan(input.places.first, input.places.count);
    for (const auto [member, join] : std::views::zip(std::views::iota(0UZ), members)) {
        const ON_3dPoint at = placed
                              * ON_3dPoint{display::evaluate(*list, evaluation, part, places[3U * member]),
                                           display::evaluate(*list, evaluation, part, places[(3U * member) + 1U]),
                                           display::evaluate(*list, evaluation, part, places[(3U * member) + 2U])};
        double depth = 0.0;
        double distance = 0.0;
        const bool inside = context->PickPoint(at, &depth, &distance);
        move(*list, *pressed, join.component, choose(selecting, display::equal(list->values[join.component].current, 1.0), inside) ? 1.0 : 0.0, now);
    }
    std::array dropped{*std::move(pressed)};
    drop(*list, dropped, now);
    return getter.CommandResult();
}

auto enter_number(const std::shared_ptr<display::List>& list, double number, std::uint32_t document, display::Clock::time_point now) -> void {
    const std::optional<std::uint32_t> component = fallback_of(*list).and_then([&list](std::uint32_t part) { return step_of(*list, part); });
    const std::array<std::uint32_t, 1> components{component.value_or(0U)};
    std::expected<Hold, Refusal> pressed = component ? press(list, components, document) : std::unexpected{Refusal::Declined};
    if (pressed && apply_move(*list, *pressed, *component, input::typed_value(format_of(*list, *component), number), now)) {
        std::array dropped{*std::move(pressed)};
        drop(*list, dropped, now);
    } else if (pressed) {
        cancel(*list, *std::move(pressed), now);
    }
}

auto revert(display::List& list, std::span<const double> start, std::uint32_t document) -> void {
    if (start.size() == list.values.size()) {
        for (const auto [component, value] : std::views::zip(std::views::iota(0U), start)) {
            display::track(list, component, value, value);
        }
    }
    display::hold(list);
    notify(list, event_of(RasmRhinoDisplayEventKindCanceled, nameless(document), ON_3dPoint::Origin, 0U));
    display::redraw(list);
}

auto gizmo(display::State& state, const std::shared_ptr<display::List>& list, const CRhinoDoc& document, Now& clock) -> std::expected<void, Refusal> {
    const std::uint32_t serial = document.RuntimeSerialNumber();
    const std::vector<double> start = currents_of(*list);
    if (std::ranges::none_of(list->rows.parts, [](const RasmRhinoPart& part) { return part.input.kind == RasmRhinoInputKindHold; })) {
        return std::unexpected{Refusal::Declined};
    }
    for (;;) {
        DragSubject subject{list, state, serial, std::nullopt, std::nullopt};
        DefinedDrag getter{subject, Settings{}};
        getter.SetDocument(serial);
        getter.AcceptNothing(TRUE);
        const CRhinoGet::result result = getter.GetPoint(nullptr, true);
        const display::Clock::time_point now = clock();
        const bool accepted = result == CRhinoGet::point || result == CRhinoGet::number || result == CRhinoGet::nothing;
        std::optional<Hold> held = subject.release();
        if (held && accepted) {
            std::array dropped{*std::move(held)};
            drop(*list, dropped, now);
        } else if (held) {
            stop(std::move(held->lowering));
            finish(*list, held->part, now);
        } else if (result == CRhinoGet::number) {
            enter_number(list, getter.Number(), serial, now);
        }
        if (result == CRhinoGet::nothing) {
            return {};
        }
        if (result != CRhinoGet::point && result != CRhinoGet::number) {
            revert(*list, start, serial);
            return std::unexpected{Refusal::Declined};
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

extern "C" RasmRhinoStatus rasm_rhino_display_list_drag(RasmRhinoSession* _Nonnull session, RasmRhinoHandle handle, uint32_t document) noexcept {
    if (!::RhinoIsMainThread()) {
        return RasmRhinoStatusDeclined;
    }
    display::State& state = *session->display;
    return status_of(state.lists.find(handle).and_then(
        [&](std::shared_ptr<display::List>& found) { return document_of(document).and_then([&](CRhinoDoc& target) { return gizmo(state, found, target, display::Clock::now); }); }));
}

}
