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
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>

#include "rhino/interactive/gestures/pointers.hpp"
#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/gestures/transforms.hpp"
#include "rhino/interactive/lists/formats.h"
#include "rhino/interactive/lists/motions.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/retirement.hpp"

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
    CRhinoView::GetViewList(document, serials);
    auto views = serials | std::views::transform([](unsigned int serial) { return values::borrowed(CRhinoView::FromRuntimeSerialNumber(serial)); }) | std::views::join;
    const auto under = std::ranges::find_if(views, [event](const CRhinoView& view) {
        NSView* const shown = view.OSXView();
        return shown.window == event.window && [shown mouse:[shown convertPoint:event.locationInWindow fromView:nil] inRect:shown.bounds];
    });
    return under == std::ranges::end(views) ? std::nullopt : std::optional<CRhinoView&>{*under};
}

struct Change {
    double factor;
    double offset;
};

auto motion_for(const scene::List& list, std::uint32_t part, NSEvent* event) -> std::optional<const rasm_rhino_motion&> {
    const bool turns = event.type == NSEventTypeRotate;
    const auto kind = turns ? rasm_rhino_motion_kind_rotate : rasm_rhino_motion_kind_scale;
    const auto held = scene::drag_slice(*list.rows, part, list.rows->motions, &rasm_rhino_drag::motions);
    const auto found = std::ranges::find_if(
        held, [turns, kind](const rasm_rhino_motion& motion) { return motion.kind == kind && motion.axes != 0U && motion.components.count != 0U && (!turns || motion.components.count == 1U); });
    return found == held.end() ? std::nullopt : std::optional<const rasm_rhino_motion&>{*found};
}

auto change_of(const rasm_rhino_motion& motion, std::optional<const CRhinoView&> view, NSEvent* event) -> Change {
    const auto away = [&] {
        return view
               && values::plane_of(motion.plane)
                      .transform([&](const ON_Plane& plane) {
                          const std::array directions{plane.xaxis, plane.yaxis, plane.zaxis};
                          return directions[static_cast<std::size_t>(std::countr_zero(motion.axes))] * view->ActiveViewport().VP().CameraZ() < 0.0;
                      })
                      .value_or(false);
    };
    return event.type == NSEventTypeRotate ? Change{.factor = 1.0, .offset = ON_RadiansFromDegrees(static_cast<double>(away() ? -event.rotation : event.rotation))}
                                           : Change{.factor = 1.0 + event.magnification, .offset = 0.0};
}

auto pointer_over(const CRhinoView& view, NSEvent* event, scene::Clock::time_point now) -> std::expected<Pointer, values::Rhino_error> {
    NSView* const shown = view.OSXView();
    const NSPoint local = [shown convertPoint:event.locationInWindow fromView:nil];
    const CRhinoViewport& viewport = view.ActiveViewport();
    return dpi_of(viewport).and_then([&](double dpi) {
        const ON_2iPoint window{static_cast<int>(std::lround(local.x * dpi)), static_cast<int>(std::lround((shown.flipped ? local.y : NSHeight(shown.bounds) - local.y) * dpi))};
        return pointer_through(viewport, port_of(viewport, window), std::nullopt, std::nullopt, event, now);
    });
}

auto track_gesture(Gesture& gesture, const std::shared_ptr<scene::List>& list, std::uint32_t part, NSEvent* event, scene::Clock::time_point now) -> bool {
    const bool ended = (event.phase & NSEventPhaseEnded) != 0U;
    const bool over = ended || (event.phase & NSEventPhaseCancelled) != 0U;
    const auto view = view_under(gesture.document, event);
    const auto begin = [&](CRhinoView& shown) -> std::optional<Holding&> {
        gesture.held =
            pointer_over(shown, event, now).and_then([&](const Pointer& pointer) { return press(list, part, shown.ActiveViewport(), pointer, shown.DocumentRuntimeSerialNumber()); }).value_or(Hold{});
        return values::borrowed(gesture.held.get());
    };
    const auto steer = [&](Holding& held) {
        return motion_for(*list, part, event)
            .transform([&](const rasm_rhino_motion& motion) {
                const Change change = change_of(motion, view, event);
                return std::ranges::fold_left(scene::indices_of(motion.components), false, [&](bool moved, std::uint32_t component) {
                    return apply_move(held, component, std::fma(list->values[component].current, change.factor, change.offset), now).has_value() || moved;
                });
            })
            .value_or(false);
    };
    const auto finish = [&](Hold held) {
        const auto landing = [&] { return values::borrowed(ended ? &held : nullptr); };
        std::ranges::for_each(landing(), [&steer](Hold& landed) { return steer(*landed); });
        std::ranges::for_each(landing(), [&](Hold& landed) { std::invoke(gesture.ended, std::move(landed), now); });
        return true;
    };
    return over ? gesture.held && finish(std::exchange(gesture.held, Hold{})) : values::borrowed(gesture.held.get()).or_else([&] { return view.and_then(begin); }).transform(steer).value_or(false);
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
        const auto numeric = [&](std::uint32_t component) { return format_of(*list, component).kind != rasm_rhino_format_kind_item; };
        return !gesture.held && event.stage == 2 && std::isgreater(event.stageTransition, 0.0) && step_of(*list, part).transform(numeric).value_or(false);
    };
    const auto handle = [&](std::uint32_t part) {
        const values::Protected_region region;
        return presses ? enter_pressed(gesture, part, event, now) : track_gesture(gesture, list, part, event, now);
    };
    return values::borrowed(list.get())
        .and_then([&](const scene::List& shown) { return gesture.held                 ? gesture.held->part()
                                                         : !shown.interaction.pressed ? shown.interaction.hovered
                                                                                      : std::nullopt; })
        .and_then([&](std::uint32_t part) { return (presses ? deep(part) : gesture.held || motion_for(*list, part, event)) ? std::optional{part} : std::nullopt; })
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
    const auto held = std::make_shared<const std::function<bool(NSEvent* _Nonnull, scene::Clock::time_point)>>(std::move(consumes));
    const id monitor = [NSEvent addLocalMonitorForEventsMatchingMask:mask
                                                             handler:^NSEvent* _Nullable(NSEvent* _Nonnull event) {
                                                                 const auto now = scene::Clock::after(scene::Clock::now(), event.timestamp - NSProcessInfo.processInfo.systemUptime);
                                                                 return values::contain(false, [held, event, now] { return std::invoke(*held, event, now); }) ? nil : event;
                                                             }];
    return boost::scope::make_unique_resource_checked(monitor, static_cast<id>(nil), Remove_monitor{});
}

}
