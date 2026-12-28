#pragma once

#include <algorithm>
#include <cstdint>
#include <initializer_list>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "view.h"

namespace graphics::viewport {

// --- [TYPES] ---------------------------------------------------------------------------

struct Surfaces {
    scheduling::Resource positions;
    scheduling::Resource normals;
    scheduling::Resource identities;
    scheduling::Resource depths;
};

struct Slot {
    scheduling::Resource resource;
    scheduling_access access{scheduling_access_read};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto surfaces(scheduling::Plan& plan, const scheduling_request& request) -> Surfaces {
    const auto depths = plan.supplied(viewport_surface_role_depths);
    return {
        .positions = depths == scheduling::Resource::none ? plan.required(viewport_surface_role_positions, plan.picture(scheduling_format_any)) : plan.supplied(viewport_surface_role_positions),
        .normals = plan.supplied(viewport_surface_role_normals),
        .identities = plan.supplied(viewport_surface_role_identities, plan.picture(scheduling_format_rg32_uint)),
        .depths = depths
    };
}

inline auto in_slots(const scheduling::Plan& plan, std::initializer_list<Slot> slots) -> std::vector<scheduling_argument> {
    std::vector<scheduling_argument> arguments{};
    std::ranges::for_each(slots, [&](const Slot& slot) { arguments.push_back(plan.bound(arguments, slot.resource, slot.access)); });
    return arguments;
}

}
