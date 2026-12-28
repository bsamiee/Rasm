#pragma once

#import <AppKit/NSEvent.h>

#include <cstdint>
#include <expected>
#include <optional>

#include "rhino/errors.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/styles/transitions.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Snap_source : std::uint8_t { geometry, added_point, construction_point, inference };

struct Snap_mark {
    ON_3dPoint point;
    CRhinoAppSettings::osnap_mode mode;
    Snap_source source{Snap_source::geometry};

    static auto observed(const CRhinoSnapEvent& event) -> bool {
        return event.m_snap_mode != CRhinoAppSettings::os_none || event.m_bInferred || event.m_bConstructionPointSnap || event.m_snap_point_index >= 0;
    }

    static auto of(const CRhinoSnapEvent& event) -> std::optional<Snap_mark>;

    auto operator==(const Snap_mark&) const -> bool = default;
};

struct Pointer {
    ON_3dPoint point;
    ON_Line ray{};
    ON_2dPoint screen{};
    std::optional<Snap_mark> snap{};
    std::optional<double> typed{};
    std::optional<double> pressure{};
    std::optional<ON_2dPoint> device{};
    std::optional<double> dpi{};
    Clock::time_point at;
    std::uint32_t modifiers{};

    auto same_input(const Pointer& other) const -> bool {
        return point == other.point && screen == other.screen && ray == other.ray && snap == other.snap && typed == other.typed && pressure == other.pressure && device == other.device
               && dpi == other.dpi && modifiers == other.modifiers;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [INPUT]

auto modifiers() -> std::uint32_t;

auto pointer_of(const CRhinoMouseEventArgs& mouse, const ON_3dPoint& point, Clock::time_point now, std::optional<const CRhinoGetPoint&> getter = std::nullopt) -> Pointer;

auto pointer_at(const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const CRhinoGetPoint&> getter, Clock::time_point now, std::optional<const ON_2iPoint&> window = std::nullopt)
    -> std::expected<Pointer, values::Rhino_error>;

auto pointer_over(const CRhinoViewport& viewport, NSEvent* event, Clock::time_point now) -> std::expected<Pointer, values::Rhino_error>;

auto pointer_from(ON_2dPoint screen,
    const ON_3dPoint& point,
    const ON_Line& ray,
    std::optional<const CRhinoGetPoint&> getter,
    NSEvent* event,
    Clock::time_point now,
    std::optional<ON_2dPoint> device,
    std::optional<double> dpi) -> Pointer;

// --- [PICKING]

auto ray_at(const CRhinoViewport& viewport, ON_2dPoint screen) -> std::optional<ON_Line>;

auto context_at(const CRhinoViewport& viewport, ON_2dPoint screen, std::optional<ON_Line> ray = std::nullopt) -> std::optional<CRhinoPickContext>;

auto past_grip_threshold(const ON_2dPoint& origin, const CRhinoViewport& viewport, const Pointer& pointer) -> bool;

// --- [CONTACTS]

auto pointer_contact(std::optional<const CRhinoViewport&> viewport,
    std::optional<const Pointer&> pointer = {},
    std::optional<ON_2dPoint> device = {},
    std::optional<double> dpi = {},
    std::optional<ON_2dPoint> source = {}) -> rhino_display_pointer;

auto pointer_contact(std::optional<const CRhinoViewport&> viewport, const Pointer& pointer, std::optional<ON_2dPoint> source = {}) -> rhino_display_pointer;

}
