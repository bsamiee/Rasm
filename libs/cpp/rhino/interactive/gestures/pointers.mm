#include "rhino/interactive/gestures/pointers.hpp"

#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSView.h>
#import <Foundation/NSGeometry.h>

#include <cmath>
#include <cstdint>
#include <expected>
#include <optional>

#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"

namespace rhino::interactive::gestures {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto port_of(const CRhinoViewport& viewport, ON_2iPoint window) -> ON_2dPoint {
    viewport.ClientToScreenPort(window);
    return ON_2dPoint{static_cast<double>(window.x), static_cast<double>(window.y)};
}

auto modifiers_of(NSEvent* event) -> std::uint32_t { return static_cast<std::uint32_t>(event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask); }

auto pointer_from(ON_2dPoint screen, const ON_3dPoint& point, const ON_Line& ray, std::optional<const CRhinoGetPoint&> getter, NSEvent* event, scene::Clock::time_point now) -> Pointer {
    double number = ON_UNSET_VALUE;
    return {
        .point = point,
        .ray = ray,
        .screen = screen,
        .snap = getter.and_then([](const CRhinoGetPoint& held) {
            const CRhinoSnapEvent& snap = held.SnapEvent();
            return snap.m_snap_mode == CRhinoAppSettings::os_none || !snap.m_snap___point.IsValid() ? std::nullopt : std::optional{Snap_mark{.point = snap.m_snap___point, .mode = snap.m_snap_mode}};
        }),
        .typed = getter && getter->NumberPreview(&number) ? std::optional{number} : std::nullopt,
        .pressure = event.type == NSEventTypeLeftMouseDragged ? std::optional{static_cast<double>(event.pressure)} : std::nullopt,
        .at = now,
        .modifiers = modifiers_of(event)
    };
}

auto pointer_through(const CRhinoViewport& viewport, ON_2dPoint screen, std::optional<ON_3dPoint> point, std::optional<const CRhinoGetPoint&> getter, NSEvent* event, scene::Clock::time_point now)
    -> std::expected<Pointer, values::Rhino_error> {
    ON_Line ray;
    return values::require(viewport.VP().GetFrustumLine(screen.x, screen.y, ray) && ray.IsValid(), values::Rhino_error::missing).and_then([&] {
        const ON_3dPoint world = point ? *point : ray.ClosestPointTo(viewport.VP().TargetPoint());
        return values::require(world.IsValid(), values::Rhino_error::invalid).transform([&] { return pointer_from(screen, world, ray, getter, event, now); });
    });
}

}

auto modifiers() -> std::uint32_t { return modifiers_of(NSApp.currentEvent); }

auto pointer_of(const CRhinoMouseEventArgs& mouse, const ON_3dPoint& point, scene::Clock::time_point now, std::optional<const CRhinoGetPoint&> getter) -> Pointer {
    return pointer_from(ON_2dPoint{mouse.MousePositionDP()}, point, mouse.MouseFrustumLine(), getter, NSApp.currentEvent, now);
}

auto pointer_at(const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const CRhinoGetPoint&> getter, scene::Clock::time_point now, std::optional<const ON_2iPoint&> window)
    -> std::expected<Pointer, values::Rhino_error> {
    ON_Xform screen;
    const auto projected = [&] {
        return values::require(viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen), values::Rhino_error::missing).transform([&] { return ON_2dPoint{screen * point}; });
    };
    return (window ? std::expected<ON_2dPoint, values::Rhino_error>{port_of(viewport, *window)} : projected()).and_then([&](ON_2dPoint at) {
        return pointer_through(viewport, at, point, getter, NSApp.currentEvent, now);
    });
}

auto pointer_over(const CRhinoView& view, NSEvent* event, scene::Clock::time_point now) -> std::expected<Pointer, values::Rhino_error> {
    NSView* const shown = view.OSXView();
    const NSPoint local = [shown convertPoint:event.locationInWindow fromView:nil];
    const CRhinoViewport& viewport = view.ActiveViewport();
    return values::present(viewport.DisplayPipeline(), values::Rhino_error::missing).transform(scene::dpi_of).and_then([&](double dpi) {
        const ON_2iPoint window{static_cast<int>(std::lround(local.x * dpi)), static_cast<int>(std::lround((shown.flipped ? local.y : NSHeight(shown.bounds) - local.y) * dpi))};
        return pointer_through(viewport, port_of(viewport, window), std::nullopt, std::nullopt, event, now);
    });
}

auto context_at(const CRhinoViewport& viewport, ON_2dPoint screen) -> std::optional<CRhinoPickContext> {
    CRhinoPickContext context;
    context.m_view = viewport.ParentView();
    return viewport.VP().GetFrustumLine(screen.x, screen.y, context.m_pick_line) && viewport.SetClippingRegionTransformation(ON_Round(screen.x), ON_Round(screen.y), context.m_pick_region)
               ? std::optional{context}
               : std::nullopt;
}

}
