#pragma once

#include <cstdint>
#include <expected>
#include <functional>

#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"

class CRhinoDoc;
class CRhinoViewport;

namespace rhino::viewport {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto resolve_viewport(std::uint32_t document, const rhino_uuid& id) -> std::expected<std::reference_wrapper<const CRhinoViewport>, values::Rhino_error>;

auto viewport_in(const CRhinoDoc& document [[clang::lifetimebound]], const rhino_uuid& id) -> std::expected<std::reference_wrapper<const CRhinoViewport>, values::Rhino_error>;

auto viewport_at(std::uint32_t document, const rhino_uuid& id) -> std::expected<std::reference_wrapper<const CRhinoViewport>, values::Rhino_error>;

auto writable_viewport_at(std::uint32_t document, const rhino_uuid& id) -> std::expected<std::reference_wrapper<CRhinoViewport>, values::Rhino_error>;

}
