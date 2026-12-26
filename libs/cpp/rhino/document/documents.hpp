#pragma once

#include <cstdint>
#include <expected>
#include <functional>

#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"

class CRhinoDoc;
class CRhinoObject;

namespace rhino::document {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto document_at(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, values::Rhino_error>;
auto object_at(const rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoObject>, values::Rhino_error>;

}
