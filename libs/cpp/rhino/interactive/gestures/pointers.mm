#include "rhino/interactive/gestures/pointers.hpp"

#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>

#include <cstdint>
#include <expected>
#include <optional>

#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"

namespace rhino::interactive::gestures {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto pressure_of(NSEvent* event) -> std::optional<double> { return event.type == NSEventTypeLeftMouseDragged ? std::optional{static_cast<double>(event.pressure)} : std::nullopt; }

}

auto dpi_of(const CRhinoViewport& viewport) -> std::expected<double, values::Rhino_error> { return values::present(viewport.DisplayPipeline(), values::Rhino_error::missing).transform(scene::dpi_of); }

auto port_of(const CRhinoViewport& viewport, ON_2iPoint window) -> ON_2dPoint {
    viewport.ClientToScreenPort(window);
    return ON_2dPoint{static_cast<double>(window.x), static_cast<double>(window.y)};
}

auto modifiers_of(NSEvent* event) -> std::uint32_t { return static_cast<std::uint32_t>(event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask); }

auto modifiers() -> std::uint32_t { return modifiers_of(NSApp.currentEvent); }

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
        .pressure = pressure_of(event),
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

auto pointer_of(const CRhinoMouseEventArgs& mouse, const ON_3dPoint& point, scene::Clock::time_point now) -> Pointer {
    return pointer_from(ON_2dPoint{mouse.MousePositionDP()}, point, mouse.MouseFrustumLine(), std::nullopt, NSApp.currentEvent, now);
}

auto pointer_at(const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const CRhinoGetPoint&> getter, scene::Clock::time_point now) -> std::expected<Pointer, values::Rhino_error> {
    ON_Xform screen;
    return values::require(viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen), values::Rhino_error::missing).and_then([&] {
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

}
