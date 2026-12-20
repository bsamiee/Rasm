#pragma once

#include <span>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"

namespace rhino::interactive::scene {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto passes_of(bool always_in_front, const rhino_style& row) noexcept -> std::span<const Occlusion>;

}
