#pragma once

#include <span>

#include "evaluations.hpp"
#include "rhino/interactive/lists.h"

namespace rhino::interactive::scene {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto passes_of(bool always_in_front, const rhino_style& row) noexcept -> std::span<const Occlusion>;

}
