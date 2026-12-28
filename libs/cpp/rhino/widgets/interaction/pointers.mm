#include "pointers.hxx"

#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSView.h>
#import <Foundation/NSGeometry.h>

#include <algorithm>
#include <bit>
#include <cstdint>
#include <expected>
#include <limits>
#include <optional>
#include <utility>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/requirements.hxx"
#include "rhino/errors.hxx"
#include "rhino/geometry.h"
#include "rhino/viewport/displays.hxx"
#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/drawing/views.hxx"
#include "rhino/widgets/lists/display_lists.h"

using data::outcomes::borrowed;
using data::outcomes::present;
using data::outcomes::require;

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

auto Snap_mark::of(const CRhinoSnapEvent& event) -> std::optional<Snap_mark> {
    const auto source = event.m_bConstructionPointSnap  ? rhino_display_snap_source_construction_point
                        : event.m_snap_point_index >= 0 ? rhino_display_snap_source_added_point
                        : event.m_bInferred             ? rhino_display_snap_source_inference
                                                        : rhino_display_snap_source_geometry;
    return observed(event) && event.m_snap___point.IsValid() ? std::optional{Snap_mark{.point = event.m_snap___point, .mode = event.m_snap_mode, .source = source}} : std::nullopt;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [INPUT]

namespace {

auto port_of(const CRhinoViewport& viewport, ON_2iPoint window) -> std::optional<ON_2dPoint> {
    return window != ON_2iPoint::Unset && viewport.ClientToScreenPort(window) ? std::optional{ON_2dPoint{static_cast<double>(window.x), static_cast<double>(window.y)}} : std::nullopt;
}

auto modifiers_of(NSEventModifierFlags flags) -> std::uint32_t { return static_cast<std::uint32_t>(flags & NSEventModifierFlagDeviceIndependentFlagsMask); }

}

auto modifiers() -> std::uint32_t { return modifiers_of(NSEvent.modifierFlags); }

auto dpi_at(const CRhinoViewport& viewport) -> std::optional<double> { return borrowed(viewport.DisplayPipeline()).transform(dpi_of); }

auto ray_at(const CRhinoViewport& viewport, ON_2dPoint screen) -> std::optional<ON_Line> {
    ON_Line ray;
    return screen.IsValid() && viewport.VP().GetFrustumLine(screen.x, screen.y, ray) && ray.IsValid() ? std::optional{ray} : std::nullopt;
}

auto pointer_from(ON_2dPoint screen,
    const ON_3dPoint& point,
    const ON_Line& ray,
    std::optional<const CRhinoGetPoint&> getter,
    NSEvent* event,
    Clock::time_point now,
    std::optional<ON_2dPoint> device,
    std::optional<double> dpi) -> Pointer {
    double number = ON_UNSET_VALUE;
    const bool typed = getter && getter->NumberPreview(&number) && ON_IsValid(number);
    const NSEventType type = event.type;
    return {
        .point = point,
        .ray = ray,
        .screen = screen,
        .snap = getter.and_then([](const CRhinoGetPoint& held) static { return Snap_mark::of(held.SnapEvent()); }),
        .typed = typed ? std::optional{number} : std::nullopt,
        .pressure = type == NSEventTypeLeftMouseDragged || type == NSEventTypePressure ? std::optional{static_cast<double>(event.pressure)} : std::nullopt,
        .device = typed ? std::nullopt : device,
        .dpi = dpi,
        .at = now,
        .modifiers = event == nil ? modifiers() : modifiers_of(event.modifierFlags)
    };
}

auto pointer_of(const CRhinoMouseEventArgs& mouse, const ON_3dPoint& point, Clock::time_point now, std::optional<const CRhinoGetPoint&> getter) -> Pointer {
    const ON_2dPoint device{mouse.MousePositionDP()};
    return pointer_from(device, point, mouse.MouseFrustumLine(), getter, NSApp.currentEvent, now, device, mouse.DpiScale());
}

auto pointer_at(const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const CRhinoGetPoint&> getter, Clock::time_point now, std::optional<const ON_2iPoint&> window)
    -> std::expected<Pointer, values::Rhino_error> {
    const bool has_window = window && *window != ON_2iPoint::Unset;
    const auto device = has_window ? port_of(viewport, *window) : std::nullopt;
    const auto projected = [&] {
        ON_Xform screen;
        return point.IsValid() && viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen) ? std::optional{ON_2dPoint{screen * point}} : std::nullopt;
    };
    const ON_2dPoint screen = device.or_else(projected).value_or(ON_2dPoint::UnsetPoint);
    const ON_Line ray = device.and_then([&](ON_2dPoint at) { return ray_at(viewport, at); }).value_or(ON_Line{});
    Pointer pointer = pointer_from(screen, point, ray, getter, NSApp.currentEvent, now, device, dpi_at(viewport));
    return require((!has_window || device.has_value()) && (point.IsValid() || pointer.typed.has_value()), values::Rhino_error::declined).transform([&] { return pointer; });
}

auto pointer_over(const CRhinoViewport& viewport, NSEvent* event, Clock::time_point now) -> std::expected<Pointer, values::Rhino_error> {
    const CRhinoView* const view = viewport.ParentView();
    NSView* const shown = view != nullptr ? view->OSXView() : nil;
    const NSPoint local = [shown convertPoint:event.locationInWindow fromView:nil];
    return require(shown != nil && shown.window == event.window && [shown mouse:local inRect:shown.bounds], values::Rhino_error::declined)
        .and_then([&] { return present(dpi_at(viewport), values::Rhino_error::missing); })
        .and_then([&](double dpi) {
            const ON_2iPoint window{ON_Round(local.x * dpi), ON_Round((shown.flipped ? local.y : NSHeight(shown.bounds) - local.y) * dpi)};
            return present(port_of(viewport, window), values::Rhino_error::declined).and_then([&](ON_2dPoint at) {
                return present(ray_at(viewport, at), values::Rhino_error::declined).transform([&](const ON_Line& ray) {
                    return pointer_from(at, ray.ClosestPointTo(viewport.VP().TargetPoint()), ray, std::nullopt, event, now, at, dpi);
                });
            });
        });
}

// --- [PICKING]

auto context_at(const CRhinoViewport& viewport, ON_2dPoint screen, std::optional<ON_Line> ray) -> std::optional<CRhinoPickContext> {
    return std::move(ray).or_else([&] { return ray_at(viewport, screen); }).and_then([&](const ON_Line& line) {
        CRhinoPickContext context;
        context.m_view = viewport.ParentView();
        context.m_pick_line = line;
        return viewport.SetClippingRegionTransformation(ON_Round(screen.x), ON_Round(screen.y), context.m_pick_region) ? std::optional{context} : std::nullopt;
    });
}

auto past_grip_threshold(const ON_2dPoint& origin, const CRhinoViewport& viewport, const Pointer& pointer) -> bool {
    const double tolerance = RhinoApp().AppSettings().MouseSettings().m_mouse_move_grip_tol;
    return pointer.typed.has_value() || origin.DistanceTo(pointer.screen) > tolerance * dpi_at(viewport).value_or(1.0);
}

// --- [CONTACTS]

auto pointer_contact(
    std::optional<const CRhinoViewport&> viewport, std::optional<const Pointer&> pointer, std::optional<ON_2dPoint> device, std::optional<double> dpi, std::optional<ON_2dPoint> source)
    -> rhino_display_pointer {
    const auto pipeline = viewport.and_then([](const CRhinoViewport& view) {
        return borrowed<const CRhinoDisplayPipeline>(view.DisplayPipeline()).and_then([&](const CRhinoDisplayPipeline& current) {
            const auto active = viewport::active_viewport_of(current);
            return borrowed(active && &*active == &view ? &current : nullptr);
        });
    });
    const auto projection = pipeline.transform([](const CRhinoDisplayPipeline& current) -> const ON_Viewport& { return current.VP(); }).or_else([&] {
        return viewport.transform([](const CRhinoViewport& view) -> const ON_Viewport& { return view.VP(); });
    });
    const auto local = projection.and_then(viewport::screen_port_of).and_then([&](const rhino_frame_screen_port& port) -> std::optional<ON_2dPoint> {
        return device && device->IsValid() && port.left != port.right && port.top != port.bottom
                   ? std::optional{ON_2dPoint{device->x - static_cast<double>(std::min(port.left, port.right)), device->y - static_cast<double>(std::min(port.top, port.bottom))}}
                   : std::nullopt;
    });
    const auto scale = dpi.or_else([&] { return pipeline.transform(dpi_of); }).value_or(0.0);
    const auto snap = pointer.and_then(&Pointer::snap);
    const ON_3dPoint world = pointer.transform(&Pointer::point).and_then(valid<ON_3dPoint>).value_or(ON_3dPoint::NanPoint);
    const ON_Line ray = pointer.transform(&Pointer::ray).and_then(valid<ON_Line>).value_or(ON_Line::NanLine);
    return {
        .viewport = std::bit_cast<rhino_uuid>(viewport.transform(&CRhinoViewport::ViewportId).value_or(ON_nil_uuid)),
        .device = std::bit_cast<rhino_vector2d>(local.value_or(ON_2dPoint::NanPoint)),
        .dpi = ON_IsValidPositiveNumber(scale) ? scale : 0.0,
        .world = std::bit_cast<rhino_point>(world),
        .ray = {.from = std::bit_cast<rhino_point>(ray.from), .to = std::bit_cast<rhino_point>(ray.to)},
        .source = std::bit_cast<rhino_vector2d>(source.and_then(valid<ON_2dPoint>).value_or(ON_2dPoint::NanPoint)),
        .snap = std::bit_cast<rhino_point>(snap.transform(&Snap_mark::point).value_or(ON_3dPoint::NanPoint)),
        .pressure = pointer.and_then(&Pointer::pressure).value_or(std::numeric_limits<double>::quiet_NaN()),
        .viewport_serial = viewport ? viewport->RuntimeSerialNumber() : 0U,
        .snap_mode = snap ? static_cast<std::uint32_t>(snap->mode) : 0U,
        .snap_source = snap ? snap->source : rhino_display_snap_source_geometry,
        .reserved = 0U
    };
}

auto pointer_contact(std::optional<const CRhinoViewport&> viewport, const Pointer& pointer, std::optional<ON_2dPoint> source) -> rhino_display_pointer {
    return pointer_contact(viewport, pointer, pointer.device, pointer.dpi, source);
}

}
