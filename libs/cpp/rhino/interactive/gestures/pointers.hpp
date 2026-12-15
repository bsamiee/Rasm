#pragma once

#import <AppKit/NSEvent.h>

#include <cstdint>
#include <expected>
#include <memory>
#include <optional>

#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/errors.hpp"

namespace rhino::interactive::gestures {

// --- [MODELS] --------------------------------------------------------------------------

struct Snap_mark {
    ON_3dPoint point;
    CRhinoAppSettings::osnap_mode mode;

    auto operator==(const Snap_mark&) const -> bool = default;
};

struct Pointer {
    ON_3dPoint point;
    ON_Line ray{};
    ON_2dPoint screen{};
    std::optional<Snap_mark> snap{};
    std::optional<double> typed{};
    std::optional<double> pressure{};
    scene::Clock::time_point at;
    std::uint32_t modifiers{};

    auto operator==(const Pointer&) const -> bool = default;
};

struct Magnet {
    std::shared_ptr<const scene::Rows> rows;
    std::optional<std::uint32_t> ruler;
    std::uint32_t component;
    double value;

    auto operator==(const Magnet& other) const -> bool { return rows == other.rows && ruler == other.ruler && component == other.component && scene::identical(value, other.value); }
};

struct Capture {
    ON_3dPoint at;
    ON_wString name;
    std::optional<Magnet> magnet{};
};

struct Pane {
    double value;
    bool distance;
    bool drawn;
};

struct Drag_result {
    CRhinoGet::result result;
    CRhinoCommand::result command;
    std::optional<ON_Xform> transform{};
    std::optional<double> number{};
    std::optional<CRhinoView&> view{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto dpi_of(const CRhinoViewport& viewport) -> std::expected<double, values::Rhino_error>;

auto port_of(const CRhinoViewport& viewport, ON_2iPoint window) -> ON_2dPoint;

auto modifiers_of(NSEvent* event) -> std::uint32_t;

auto modifiers() -> std::uint32_t;

auto pointer_from(ON_2dPoint screen, const ON_3dPoint& point, const ON_Line& ray, std::optional<const CRhinoGetPoint&> getter, NSEvent* event, scene::Clock::time_point now) -> Pointer;

auto pointer_through(const CRhinoViewport& viewport, ON_2dPoint screen, std::optional<ON_3dPoint> point, std::optional<const CRhinoGetPoint&> getter, NSEvent* event, scene::Clock::time_point now)
    -> std::expected<Pointer, values::Rhino_error>;

auto pointer_of(const CRhinoMouseEventArgs& mouse, const ON_3dPoint& point, scene::Clock::time_point now) -> Pointer;

auto pointer_at(const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const CRhinoGetPoint&> getter, scene::Clock::time_point now) -> std::expected<Pointer, values::Rhino_error>;

auto context_at(const CRhinoViewport& viewport, ON_2dPoint screen) -> std::optional<CRhinoPickContext>;

}
