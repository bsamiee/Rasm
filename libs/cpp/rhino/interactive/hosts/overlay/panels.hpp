#pragma once

#include "rhino/interactive/scene/cache.hpp"

namespace rasm::rhino::ui {

// --- [TYPES] ---------------------------------------------------------------------------

class Overlay;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto layout(Overlay& overlay) -> void;

auto claims(const Overlay& overlay, const CRhinoMouseEventArgs& mouse) -> bool;

auto dismiss(Overlay& overlay, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now) -> bool;

auto enter_panels(const Overlay& overlay, CRhinoDoc& document, bool forward, scene::Clock::time_point now) -> bool;

}
