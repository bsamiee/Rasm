#pragma once

#include <cstdint>
#include <expected>
#include <span>

#include "rhino/modeling/deformation/cages.h"
#include "rhino/values/errors.hpp"

namespace rhino::modeling {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Control_kind : std::uint8_t { curves = 1, surfaces = 2, cage = 3 };

// --- [OPERATIONS] ----------------------------------------------------------------------

auto rest_transform(const ON_NurbsCage& cage, const rasm_rhino_cage& definition) -> std::expected<ON_Xform, values::Rhino_error>;

auto build_cage(ON_NurbsCage& cage, const rasm_rhino_cage_definition& definition) -> std::expected<void, values::Rhino_error>;

auto inherited_localizers(ON_MorphControl& control, std::span<const std::uint8_t> bytes) -> std::expected<void, values::Rhino_error>;

}
