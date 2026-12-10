#pragma once

#include "data/handles/pool.hpp"
#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"

namespace rasm::rhino {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Value>
using Pool = rasm::data::Pool<Value, rasm_rhino_handle, Refusal>;

}

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto operator==(rasm_rhino_handle left, rasm_rhino_handle right) noexcept -> bool { return left.index == right.index && left.generation == right.generation && left.pool == right.pool; }
