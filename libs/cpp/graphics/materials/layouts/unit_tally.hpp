#pragma once

#include <span>
#include <vector>

#include "graphics/materials/unit_lists.h"
#include "graphics/shading/primitives.h"
#include "unit_list.h"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Unit_count {
    std::vector<material_unit_tally> tallies;
    std::vector<material_unit_order> orders;
    packed_float2 narrowest;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto counted(std::span<const material_set_unit> units, std::span<const material_set_corner> corners, float saw) -> Unit_count;

}

#pragma clang assume_nonnull end
