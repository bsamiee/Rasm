#pragma once

#import <AppKit/NSEvent.h>

#include <cstdint>
#include <expected>
#include <optional>

#include "rhino/interactive/scene/cache.hpp"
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

// --- [OPERATIONS] ----------------------------------------------------------------------

auto modifiers() -> std::uint32_t;

auto pointer_of(const CRhinoMouseEventArgs& mouse, const ON_3dPoint& point, scene::Clock::time_point now, std::optional<const CRhinoGetPoint&> getter = std::nullopt) -> Pointer;

auto pointer_at(
    const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const CRhinoGetPoint&> getter, scene::Clock::time_point now, std::optional<const ON_2iPoint&> window = std::nullopt)
    -> std::expected<Pointer, values::Rhino_error>;

auto pointer_over(const CRhinoView& view, NSEvent* event, scene::Clock::time_point now) -> std::expected<Pointer, values::Rhino_error>;

auto context_at(const CRhinoViewport& viewport, ON_2dPoint screen) -> std::optional<CRhinoPickContext>;

}
