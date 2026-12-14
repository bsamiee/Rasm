#pragma once

#include "rhino/interactive/hosts/overlay/interactions.hpp"
#include "rhino/interactive/scene/cache.hpp"

namespace rasm::rhino::ui {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto layout(Overlay& overlay) -> void;

auto claims(const Overlay& overlay, const CRhinoMouseEventArgs& mouse) -> bool;

auto dismiss(Overlay& overlay, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now) -> bool;

auto enter_panels(const Overlay& overlay, CRhinoDoc& document, Direction direction, scene::Clock::time_point now) -> bool;

}
