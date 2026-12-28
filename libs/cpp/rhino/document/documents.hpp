#pragma once

#include <cstdint>
#include <expected>
#include <functional>
#include <optional>

#include "rhino/errors.hpp"
#include "rhino/identities.h"

class CRhinoDoc;
class CRhinoObject;
class ON_MorphControl;

namespace rhino::document {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto document_at(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, values::Rhino_error>;
auto object_at(const rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoObject>, values::Rhino_error>;
auto is_editable(const CRhinoObject& object) -> bool;
auto is_grip_replaceable(const CRhinoObject& object) -> bool;
auto replacement_control(const ON_MorphControl& shape, std::optional<const ON_MorphControl&> previous) -> ON_MorphControl;

}
