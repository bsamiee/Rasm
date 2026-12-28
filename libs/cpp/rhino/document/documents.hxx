#pragma once

#include <cstdint>
#include <expected>
#include <memory>
#include <optional>

#include "rhino/errors.hxx"
#include "rhino/registrations.hxx"

class CRhinoObject;
class ON_3dmObjectAttributes;
class ON_Geometry;

namespace rhino::document {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto save_snapshot(std::uint32_t document) -> std::expected<values::Lease, values::Rhino_error>;

auto pause_history(std::uint32_t document) -> std::expected<values::Lease, values::Rhino_error>;

auto object_from(const ON_Geometry& geometry, std::optional<const CRhinoObject&> original, std::optional<const ON_3dmObjectAttributes&> attributes)
    -> std::expected<std::unique_ptr<CRhinoObject>, values::Rhino_error>;

}
