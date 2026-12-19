#include "rhino/interactive/gestures/monitors.hpp"

#import <AppKit/NSEvent.h>
#import <AppKit/NSView.h>
#import <Foundation/NSGeometry.h>
#import <Foundation/NSProcessInfo.h>
#include <boost/scope/unique_resource.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>

#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/gestures/transforms.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/errors.hpp"

namespace rhino::interactive::gestures {

// --- [SERVICES] ------------------------------------------------------------------------

struct Gesture {
    std::weak_ptr<scene::List> list;
    std::function<bool(std::uint32_t part, CRhinoDoc& document, scene::Clock::time_point now)> entered;
    std::function<void(Hold held, scene::Clock::time_point now)> ended;
    Hold held{};
    std::uint32_t document;
};

namespace {

auto view_under(std::uint32_t document, NSEvent* event) -> std::optional<CRhinoView&> {
    ON_SimpleArray<unsigned int> serials;
    const auto count = CRhinoView::GetViewList(document, serials);
    auto views = serials | std::views::take(count) | std::views::transform([](unsigned int serial) { return values::borrowed(CRhinoView::FromRuntimeSerialNumber(serial)); }) | std::views::join;
    const auto under = std::ranges::find_if(views, [event](const CRhinoView& view) {
        NSView* const shown = view.OSXView();
        return shown.window == event.window && [shown mouse:[shown convertPoint:event.locationInWindow fromView:nil] inRect:shown.bounds];
    });
    return under == std::ranges::end(views) ? std::nullopt : std::optional<CRhinoView&>{*under};
}

auto motion_for(const scene::List& list, std::uint32_t part, NSEvent* event) -> std::optional<const rhino_motion&> {
    const bool turns = event.type == NSEventTypeRotate;
    const auto kind = turns ? rhino_motion_kind_rotate : rhino_motion_kind_scale;
    const auto held = scene::drag_motions(*list.rows, part);
    const auto steers = [turns](const rhino_motion& motion) { return !turns || motion.components.count == 1U || (scene::moves_plane(motion) && std::has_single_bit(motion.axes)); };
    const auto found = std::ranges::find_if(held, [kind, steers](const rhino_motion& motion) { return motion.kind == kind && motion.axes != 0U && motion.components.count != 0U && steers(motion); });
    return found == held.end() ? std::nullopt : std::optional<const rhino_motion&>{*found};
}

auto steer(Holding& held, const rhino_motion& motion, std::optional<const CRhinoView&> view, NSEvent* event, scene::Clock::time_point now) -> bool {
    const auto current = [&](std::size_t index) { return held.list->values[motion.components.first + index].current; };
    const bool framed = scene::moves_plane(motion);
    const ON_Plane frame = framed ? scene::plane_at(current) : scene::frame_of(motion.plane);
    const ON_3dVector axis = scene::axes_of(frame)[static_cast<std::size_t>(std::countr_zero(motion.axes))];
    const bool rotate = event.type == NSEventTypeRotate;
    const bool away = view && axis * view->ActiveViewport().VP().CameraZ() < 0.0;
    const double radians = rotate ? ON_RadiansFromDegrees(static_cast<double>(away ? -event.rotation : event.rotation)) : 0.0;
    const double factor = rotate ? 1.0 : 1.0 + event.magnification;
    const auto apply = [&](std::invocable<std::uint32_t> auto requested) {
        return std::ranges::fold_left(std::views::indices(framed ? scene::plane_components : motion.components.count), false, [&](bool moved, std::uint32_t index) {
            return apply_move(held, motion.components.first + index, std::invoke(requested, index), now).has_value() || moved;
        });
    };
    const auto steer_plane = [&] {
        const scene::Reader pressed{held.drag->base.snapshot, held.drag->base.evaluation, held.drag->part};
        const auto scale = [&](std::uint32_t slot) { return (motion.axes & (1U << slot)) != 0U ? factor : 1.0; };
        ON_Plane plane = frame;
        const bool placed =
            rotate ? plane.Rotate(radians, axis, frame.origin) : plane.Transform(ON_Xform::ScaleTransformation(scene::frame_at(pressed, motion.plane, motion.origin), scale(0U), scale(1U), scale(2U)));
        const std::array edges{plane.origin - ON_3dPoint::Origin, plane.xaxis, plane.yaxis};
        return placed && apply([&edges](std::uint32_t index) { return edges[index / edges.size()][static_cast<int>(index % edges.size())]; });
    };
    return framed ? steer_plane() : apply([&](std::uint32_t index) { return std::fma(current(index), factor, radians); });
}

auto track_gesture(Gesture& gesture, const std::shared_ptr<scene::List>& list, std::uint32_t part, NSEvent* event, scene::Clock::time_point now) -> bool {
    const bool canceled = (event.phase & NSEventPhaseCancelled) != 0U;
    const bool ended = (event.phase & NSEventPhaseEnded) != 0U;
    const auto motion = motion_for(*list, part, event);
    const auto view = motion && !canceled ? view_under(gesture.document, event) : std::nullopt;
    const auto begin = [&](CRhinoView& shown) -> std::optional<Holding&> {
        gesture.held =
            pointer_over(shown, event, now).and_then([&](const Pointer& pointer) { return press(list, part, pointer, shown.DocumentRuntimeSerialNumber(), shown.ActiveViewport()); }).value_or(Hold{});
        return values::borrowed(gesture.held.get());
    };
    const auto move = [&](Holding& held) { return motion && steer(held, *motion, view, event, now); };
    const auto finish = [&](Hold held) -> bool {
        const auto land = [&] {
            const bool moved = move(*held);
            std::invoke(gesture.ended, std::move(held), now);
            return moved || ended;
        };
        return canceled ? true : land();
    };
    return ended || canceled ? gesture.held && finish(std::exchange(gesture.held, Hold{}))
                             : motion && values::borrowed(gesture.held.get()).or_else([&] { return view.and_then(begin); }).transform(move).value_or(false);
}

auto enter_pressed(const Gesture& gesture, std::uint32_t part, NSEvent* event, scene::Clock::time_point now) -> bool {
    return view_under(gesture.document, event)
        .and_then([](CRhinoView& view) { return values::borrowed(view.GetDocument()); })
        .transform([&](CRhinoDoc& document) { return std::invoke(gesture.entered, part, document, now); })
        .value_or(false);
}

auto handle_event(Gesture& gesture, NSEvent* event, scene::Clock::time_point now) -> bool {
    const std::shared_ptr<scene::List> list = gesture.list.lock();
    const bool presses = event.type == NSEventTypePressure;
    const auto deep = [&](std::uint32_t part) {
        const auto numeric = [&](std::uint32_t component) { return format_of(*list, component).kind != rhino_format_kind_item; };
        return !gesture.held && event.stage == 2 && std::isgreater(event.stageTransition, 0.0) && step_of(*list, part).transform(numeric).value_or(false);
    };
    const auto handle = [&](std::uint32_t part) {
        const values::Protected_region region;
        return presses ? deep(part) && enter_pressed(gesture, part, event, now) : track_gesture(gesture, list, part, event, now);
    };
    return values::borrowed(list.get())
        .and_then([&](const scene::List& shown) { return gesture.held                 ? gesture.held->part()
                                                         : !shown.interaction.pressed ? shown.interaction.hovered
                                                                                      : std::nullopt; })
        .transform(handle)
        .value_or(false);
}

}

Gestures::Gestures(std::weak_ptr<scene::List> list,
    std::uint32_t document,
    std::function<bool(std::uint32_t part, CRhinoDoc& document, scene::Clock::time_point now)> entered,
    std::function<void(Hold held, scene::Clock::time_point now)> ended)
    : gesture_(std::make_shared<Gesture>(Gesture{.list = std::move(list), .entered = std::move(entered), .ended = std::move(ended), .document = document})) {
    const std::shared_ptr<Gesture> gesture = gesture_;
    monitor_ = monitor_of(NSEventMaskRotate | NSEventMaskMagnify | NSEventMaskPressure, [gesture](NSEvent* event, scene::Clock::time_point now) { return handle_event(*gesture, event, now); });
}

Gestures::~Gestures() {
    monitor_.reset();
    gesture_->held.reset();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto monitor_of(NSEventMask mask, std::function<bool(NSEvent* _Nonnull, scene::Clock::time_point)> consumes) -> boost::scope::unique_resource<id, Remove_monitor> {
    const id monitor = [NSEvent addLocalMonitorForEventsMatchingMask:mask
                                                             handler:^NSEvent* _Nullable(NSEvent* _Nonnull event) {
                                                                 const auto now = scene::Clock::after(scene::Clock::now(), event.timestamp - NSProcessInfo.processInfo.systemUptime);
                                                                 return values::contain(false, [&] { return consumes(event, now); }) ? nil : event;
                                                             }];
    return boost::scope::make_unique_resource_checked(monitor, static_cast<id>(nil), Remove_monitor{});
}

}
