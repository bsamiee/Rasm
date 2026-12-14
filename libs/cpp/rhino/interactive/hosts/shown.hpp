#pragma once

#include <algorithm>
#include <span>

namespace rasm::rhino::hosts {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto covers(unsigned int document, std::span<const unsigned int> viewports, const CRhinoViewport& viewport) -> bool {
    return (document == CRhinoDoc::NullRuntimeSerialNumber || document == viewport.DocumentRuntimeSerialNumber())
           && (viewports.empty() || std::ranges::contains(viewports, viewport.RuntimeSerialNumber()));
}

inline auto covers(const CRhinoObject& object, const CRhinoViewport& viewport) -> bool {
    return object.DocumentRuntimeSerialNumber() == viewport.DocumentRuntimeSerialNumber() && object.IsVisible() && object.IsActiveInViewport(viewport);
}

}
