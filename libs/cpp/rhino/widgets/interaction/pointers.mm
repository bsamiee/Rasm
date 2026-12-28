#include "pointers.hpp"

#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSView.h>
#import <Foundation/NSGeometry.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <expected>
#include <optional>
#include <utility>

#include "data/outcomes/borrowed.hpp"
#include "rhino/arguments.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.hpp"
#include "rhino/geometry.h"
#include "rhino/viewport/captures.hpp"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/styles/transitions.hpp"

using data::outcomes::borrowed;

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

auto Snap_mark::of(const CRhinoSnapEvent& event) -> std::optional<Snap_mark> {
    const auto source = event.m_bConstructionPointSnap  ? Snap_source::construction_point
                        : event.m_snap_point_index >= 0 ? Snap_source::added_point
                        : event.m_bInferred             ? Snap_source::inference
                                                        : Snap_source::geometry;
    return observed(event) && event.m_snap___point.IsValid() ? std::optional{Snap_mark{.point = event.m_snap___point, .mode = event.m_snap_mode, .source = source}} : std::nullopt;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [INPUT]

namespace {

auto port_of(const CRhinoViewport& viewport, ON_2iPoint window) -> std::optional<ON_2dPoint> {
    return window != ON_2iPoint::Unset && viewport.ClientToScreenPort(window) ? std::optional{ON_2dPoint{static_cast<double>(window.x), static_cast<double>(window.y)}} : std::nullopt;
}

auto modifiers_of(NSEventModifierFlags flags) -> std::uint32_t { return static_cast<std::uint32_t>(flags & NSEventModifierFlagDeviceIndependentFlagsMask); }

auto dpi_at(const CRhinoViewport& viewport) -> std::optional<double> { return borrowed(viewport.DisplayPipeline()).transform(dpi_of); }

}

auto modifiers() -> std::uint32_t { return modifiers_of(NSEvent.modifierFlags); }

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
    return values::require((!has_window || device.has_value()) && (point.IsValid() || pointer.typed.has_value()), values::Rhino_error::declined).transform([&] { return pointer; });
}

auto pointer_over(const CRhinoViewport& viewport, NSEvent* event, Clock::time_point now) -> std::expected<Pointer, values::Rhino_error> {
    const CRhinoView* const view = viewport.ParentView();
    NSView* const shown = view != nullptr ? view->OSXView() : nil;
    const NSPoint local = [shown convertPoint:event.locationInWindow fromView:nil];
    return values::require(shown != nil && shown.window == event.window && [shown mouse:local inRect:shown.bounds], values::Rhino_error::declined)
        .and_then([&] { return values::present(dpi_at(viewport), values::Rhino_error::missing); })
        .and_then([&](double dpi) {
            const ON_2iPoint window{ON_Round(local.x * dpi), ON_Round((shown.flipped ? local.y : NSHeight(shown.bounds) - local.y) * dpi)};
            return values::present(port_of(viewport, window), values::Rhino_error::declined).and_then([&](ON_2dPoint at) {
                return values::present(ray_at(viewport, at), values::Rhino_error::declined).transform([&](const ON_Line& ray) {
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
    const double dpi = borrowed(viewport.DisplayPipeline()).transform(dpi_of).value_or(1.0);
    return pointer.typed.has_value() || origin.DistanceTo(pointer.screen) > tolerance * dpi;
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
    const auto scale = dpi.or_else([&] { return pipeline.transform(dpi_of); });
    const auto world = pointer.transform(&Pointer::point);
    const auto ray = pointer.transform(&Pointer::ray);
    const auto snap = pointer.and_then(&Pointer::snap);
    const auto pressure = pointer.and_then(&Pointer::pressure);
    const bool known_scale = scale && ON_IsValidPositiveNumber(*scale);
    const bool known_world = world && world->IsValid();
    const bool known_ray = ray && ray->IsValid();
    const bool known_source = source && source->IsValid();
    const bool known_pressure = pressure && ON_IsValid(*pressure);
    const auto snap_source = [](Snap_source provenance) {
        switch (provenance) {
        case Snap_source::geometry:
            return rhino_display_snap_source_geometry;
        case Snap_source::added_point:
            return rhino_display_snap_source_added_point;
        case Snap_source::construction_point:
            return rhino_display_snap_source_construction_point;
        case Snap_source::inference:
            return rhino_display_snap_source_inference;
        }
        __builtin_verbose_trap("interaction", "unknown snap provenance");
    };
    return {
        .viewport = std::bit_cast<rhino_uuid>(viewport.transform(&CRhinoViewport::ViewportId).value_or(ON_nil_uuid)),
        .device = local.transform([](ON_2dPoint point) { return rhino_vector2d{.x = point.x, .y = point.y}; }).value_or(rhino_vector2d{}),
        .dpi = known_scale ? *scale : 0.0,
        .world = known_world ? std::bit_cast<rhino_point>(*world) : rhino_point{},
        .ray = known_ray ? rhino_line{.from = std::bit_cast<rhino_point>(ray->from), .to = std::bit_cast<rhino_point>(ray->to)} : rhino_line{},
        .source = known_source ? rhino_vector2d{.x = source->x, .y = source->y} : rhino_vector2d{},
        .snap = snap ? std::bit_cast<rhino_point>(snap->point) : rhino_point{},
        .pressure = known_pressure ? *pressure : 0.0,
        .viewport_serial = viewport ? viewport->RuntimeSerialNumber() : 0U,
        .snap_mode = snap ? static_cast<std::uint32_t>(snap->mode) : 0U,
        .snap_source = snap ? snap_source(snap->source) : rhino_display_snap_source_geometry,
        .flags = values::held_flags(std::array{
            values::Row{.encoded = rhino_display_pointer_flags_device, .decoded = local.has_value()},
            values::Row{.encoded = rhino_display_pointer_flags_dpi, .decoded = known_scale},
            values::Row{.encoded = rhino_display_pointer_flags_world, .decoded = known_world},
            values::Row{.encoded = rhino_display_pointer_flags_ray, .decoded = known_ray},
            values::Row{.encoded = rhino_display_pointer_flags_source, .decoded = known_source},
            values::Row{.encoded = rhino_display_pointer_flags_snap, .decoded = snap.has_value()},
            values::Row{.encoded = rhino_display_pointer_flags_pressure, .decoded = known_pressure}
        })
    };
}

auto pointer_contact(std::optional<const CRhinoViewport&> viewport, const Pointer& pointer, std::optional<ON_2dPoint> source) -> rhino_display_pointer {
    return pointer_contact(viewport, pointer, pointer.device, pointer.dpi, source);
}

}
