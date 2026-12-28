#include "monitors.hpp"

#import <AppKit/NSEvent.h>
#import <Foundation/NSProcessInfo.h>
#include <boost/scope/scope_exit.hpp>
#include <boost/scope/unique_resource.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/widgets/drawing/evaluations.hpp"
#include "rhino/widgets/drawing/model.hpp"
#include "rhino/widgets/lists.h"
#include "solvers.hpp"
#include "transforms.hpp"

namespace rhino::widgets::interaction {

// --- [TYPES] ---------------------------------------------------------------------------

struct Gesture {
    struct Tracking {
        Hold held;
        NSEventMask phases{};
        bool sampling{};
    };

    std::weak_ptr<drawing::List> list;
    std::function<bool(const CRhinoViewport&)> shows;
    std::function<bool(std::uint32_t part, const CRhinoMouseEventArgs& mouse, drawing::Clock::time_point now)> entered;
    std::function<void(Hold held, drawing::Clock::time_point now)> ended;
    std::shared_ptr<Tracking> tracking{};
    bool attached{true};

    auto take(std::uint64_t hold) -> std::shared_ptr<Tracking> { return tracking && tracking->held->authority->contact.hold == hold ? std::exchange(tracking, nullptr) : nullptr; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto motion_for(const drawing::Rows& rows [[clang::lifetimebound]], std::uint32_t part, NSEvent* event) -> std::optional<const rhino_motion&> {
    const bool turns = event.type == NSEventTypeRotate;
    const auto kind = turns ? rhino_motion_kind_rotate : rhino_motion_kind_scale;
    const auto held = drawing::drag_motions(rows, part);
    const auto steers = [turns](const rhino_motion& motion) { return !turns || motion.components.count == 1U || (drawing::moves_plane(motion) && std::has_single_bit(motion.axes)); };
    const auto found = std::ranges::find_if(held, [kind, steers](const rhino_motion& motion) { return motion.kind == kind && motion.axes != 0U && motion.components.count != 0U && steers(motion); });
    return found == held.end() ? std::nullopt : std::optional<const rhino_motion&>{*found};
}

auto steer(Holding& held, const rhino_motion& motion, const CRhinoViewport& viewport, NSEvent* event, drawing::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    const auto current = [&](std::size_t index) { return held.list->values[motion.components.first + index].current; };
    const bool framed = drawing::moves_plane(motion);
    const ON_Plane frame = framed ? drawing::plane_at(current) : drawing::frame_of(motion.plane);
    const ON_3dVector axis = drawing::axes_of(frame)[static_cast<std::size_t>(std::countr_zero(motion.axes))];
    const bool rotate = event.type == NSEventTypeRotate;
    const bool away = axis * viewport.VP().CameraZ() < 0.0;
    const double radians = rotate ? ON_RadiansFromDegrees(static_cast<double>(away ? -event.rotation : event.rotation)) : 0.0;
    const double factor = rotate ? 1.0 : 1.0 + event.magnification;
    const auto apply = [&](std::span<const double> requested) {
        const bool moved = std::ranges::any_of(std::views::indices(requested.size()), [&](std::size_t index) { return std::islessgreater(current(index), requested[index]); });
        return moved ? apply_move(held, motion.components, requested, now) : std::expected<void, values::Rhino_error>{};
    };
    const auto steer_plane = [&] {
        const drawing::Reader pressed{held.drag->base.snapshot, held.drag->base.evaluation, held.drag->part};
        const auto scale = [&](std::uint32_t slot) { return (motion.axes & (1U << slot)) != 0U ? factor : 1.0; };
        ON_Plane plane = frame;
        const bool placed = rotate ? plane.Rotate(radians, axis, drawing::turns_about_origin(motion) ? drawing::place_of(pressed, motion.origin) : frame.origin)
                                   : plane.Transform(ON_Xform::ScaleTransformation(drawing::frame_at(pressed, motion.plane, motion.origin), scale(0U), scale(1U), scale(2U)));
        return values::require(placed, values::Rhino_error::declined).and_then([&] {
            return apply(std::array{plane.origin.x, plane.origin.y, plane.origin.z, plane.xaxis.x, plane.xaxis.y, plane.xaxis.z, plane.yaxis.x, plane.yaxis.y, plane.yaxis.z});
        });
    };
    const auto steer_values = [&] {
        std::array<double, drawing::coordinates> requested{};
        const auto active = std::span{requested}.first(motion.components.count);
        std::ranges::transform(std::views::indices(active.size()), active.begin(), [&](std::size_t index) { return std::fma(current(index), factor, radians); });
        return apply(active);
    };
    return framed ? steer_plane() : steer_values();
}

auto advance_gesture(Gesture& gesture, const std::shared_ptr<Gesture::Tracking>& tracking, NSEvent* event, drawing::Clock::time_point now) -> bool {
    const auto restore = boost::scope::make_scope_exit([&tracking] noexcept { tracking->sampling = false; });
    Holding& held = *tracking->held;
    const Drag& captured = *held.drag;
    const auto viewport = values::borrowed(CRhinoViewport::FromRuntimeSerialNumber(captured.settings.viewport));
    const bool scoped = held.authority->active() && viewport && std::invoke(gesture.shows, *viewport)
                        && held.part().transform([&](std::uint32_t part) { return drawing::belongs_to(held.list->rows->parts[part], viewport->ViewportId()); }).value_or(false);
    const NSEventPhase phase = event.phase;
    const NSEventMask kind = NSEventMaskFromType(event.type);
    const bool ended = (phase & NSEventPhaseEnded) != 0U;
    const std::uint64_t hold = held.authority->contact.hold;
    const auto abandon = [&] {
        gesture.take(hold).reset();
        return true;
    };
    const auto follow = [&](const rhino_motion& motion) -> std::optional<Hold> {
        const auto outcome = pointer_over(*viewport, event, now).and_then([&](const Pointer& pointer) {
            record(held, *viewport, pointer);
            return steer(held, motion, *viewport, event, now);
        });
        const bool live = gesture.tracking == tracking && held.authority->active();
        const NSEventMask open = ended ? tracking->phases & ~kind : tracking->phases | (phase == NSEventPhaseNone ? NSEventMask{} : kind);
        tracking->phases = live ? open : NSEventMask{};
        const auto released = tracking->phases == 0U ? gesture.take(hold) : nullptr;
        const auto changed = [&] {
            return std::ranges::any_of(held.increments.keys(), [&](std::uint32_t column) { return !drawing::identical(captured.initials[column], held.list->values[column].current); });
        };
        return live && released && outcome && changed() ? std::optional{std::move(released->held)} : std::nullopt;
    };
    const auto advance = [&] {
        const auto motion = !ended || (tracking->phases & kind) != 0U ? motion_for(*captured.base.snapshot.rows, captured.part, event) : std::nullopt;
        auto completed = motion.and_then(follow);
        std::ranges::for_each(completed, [&](Hold& edit) { std::invoke(gesture.ended, std::move(edit), now); });
        return motion.has_value();
    };
    return !scoped || (phase & NSEventPhaseCancelled) != 0U ? abandon() : advance();
}

auto continue_gesture(Gesture& gesture, NSEvent* event, drawing::Clock::time_point now) -> bool {
    const auto tracking = gesture.tracking;
    return std::exchange(tracking->sampling, true) || advance_gesture(gesture, tracking, event, now);
}

auto handle_event(Gesture& gesture, NSEvent* event, drawing::Clock::time_point now) -> bool {
    const values::Protected_region region;
    const std::shared_ptr<drawing::List> list = gesture.list.lock();
    const bool presses = event.type == NSEventTypePressure;
    const auto begin = [&](std::uint32_t part, CRhinoViewport& viewport, const Pointer& pointer) {
        const auto enter = [&] {
            const CRhinoMouseEventArgs mouse{ON_Round(pointer.screen.x), ON_Round(pointer.screen.y), CRhinoMouseCallback::mouse_button::no_mouse_button, &viewport};
            return std::invoke(gesture.entered, part, mouse, now);
        };
        const auto track = [&](Hold accepted) {
            const auto tracking = std::make_shared<Gesture::Tracking>(Gesture::Tracking{.held = std::move(accepted)});
            gesture.tracking = tracking;
            tracking->held->authority->announce();
            return gesture.tracking != tracking || continue_gesture(gesture, event, now);
        };
        const auto take = [&] {
            return press(list, part, pointer, viewport.DocumentRuntimeSerialNumber(), viewport)
                .transform([&](Hold accepted) { return gesture.attached && !gesture.tracking && accepted->authority->active() && track(std::move(accepted)); })
                .value_or(false);
        };
        return presses ? enter() : take();
    };
    const auto admit = [&] {
        const auto part = list && !list->interaction.pressed ? list->interaction.hovered : std::nullopt;
        const auto selected = [&](std::uint32_t index) {
            const auto viewport = values::borrowed(CRhinoViewport::FromRuntimeSerialNumber(list->interaction.hover_viewport));
            const bool scoped = viewport && std::invoke(gesture.shows, *viewport) && drawing::belongs_to(list->rows->parts[index], viewport->ViewportId());
            const auto numeric = [&](std::uint32_t component) { return format_of(*list, component).kind != rhino_format_kind_item; };
            const bool offered = presses ? event.stage == 2 && std::isgreater(event.stageTransition, 0.0) && step_of(*list, index).transform(numeric).value_or(false)
                                         : (event.phase & (NSEventPhaseEnded | NSEventPhaseCancelled)) == 0U && motion_for(*list->rows, index, event).has_value();
            return scoped && offered && pointer_over(*viewport, event, now).transform([&](const Pointer& pointer) { return begin(index, *viewport, pointer); }).value_or(false);
        };
        return part.transform(selected).value_or(false);
    };
    return gesture.attached && (gesture.tracking ? !presses && continue_gesture(gesture, event, now) : admit());
}

}

Gestures::Gestures(std::weak_ptr<drawing::List> list,
    std::function<bool(const CRhinoViewport&)> shows,
    std::function<bool(std::uint32_t part, const CRhinoMouseEventArgs& mouse, drawing::Clock::time_point now)> entered,
    std::function<void(Hold held, drawing::Clock::time_point now)> ended)
    : gesture_(std::make_shared<Gesture>(Gesture{.list = std::move(list), .shows = std::move(shows), .entered = std::move(entered), .ended = std::move(ended)})) {
    const std::shared_ptr<Gesture> gesture = gesture_;
    monitor_ = monitor_of(NSEventMaskRotate | NSEventMaskMagnify | NSEventMaskPressure, [gesture](NSEvent* event, drawing::Clock::time_point now) { return handle_event(*gesture, event, now); });
}

Gestures::~Gestures() {
    gesture_->attached = false;
    monitor_.reset();
    gesture_->tracking.reset();
}

auto Gestures::interrupt(std::uint64_t hold) -> void { gesture_->take(hold).reset(); }

auto monitor_of(NSEventMask mask, std::function<bool(NSEvent* _Nonnull, drawing::Clock::time_point)> consumes) -> boost::scope::unique_resource<id, Remove_monitor> {
    const id monitor = [NSEvent addLocalMonitorForEventsMatchingMask:mask
                                                             handler:^NSEvent* _Nullable(NSEvent* _Nonnull event) {
                                                                 const auto now = drawing::Clock::after(drawing::Clock::now(), event.timestamp - NSProcessInfo.processInfo.systemUptime);
                                                                 return values::contain(false, [&] { return consumes(event, now); }) ? nil : event;
                                                             }];
    return boost::scope::make_unique_resource_checked(monitor, static_cast<id>(nil), Remove_monitor{});
}

}
