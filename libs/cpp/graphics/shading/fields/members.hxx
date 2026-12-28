#pragma once

#include <span>

#include "lowering.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Record>
auto field_members() -> std::span<const field_member>;
