#pragma once

#include "rhino/widgets/lists.h"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Primitive_cache;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PRIMITIVES]

auto snaps_of(const rhino_shape& shape) noexcept -> eRhSnapGeom;

// --- [CURVES]

auto build_shape(const rhino_shape& shape) -> Primitive_cache;

}
