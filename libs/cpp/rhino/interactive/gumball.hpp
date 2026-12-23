#pragma once

#include <cstdint>
#include <expected>
#include <optional>
#include <span>

#include "rhino/values/errors.hpp"

namespace rhino::interactive::gumball {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto realigned(CRhinoGumballFrame frame, std::span<const CRhinoObjRef> subjects, const CRhinoViewport& viewport, std::optional<ON_Plane> basis, std::uint32_t scale_axes)
    -> std::expected<CRhinoGumballFrame, values::Rhino_error>;

}
