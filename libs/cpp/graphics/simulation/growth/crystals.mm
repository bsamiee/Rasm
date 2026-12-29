#include "crystals.h"

#import <Metal/Metal.h>

#include <array>
#include <cstdint>

#include "graphics/simulation/bodies.hxx"
#include "graphics/simulation/domain.hxx"
#include "graphics/simulation/fields.hxx"

// --- [TYPES] ---------------------------------------------------------------------------

namespace graphics::simulation {

namespace {

struct Crystal : Grid_problem<> {
    static constexpr std::array walls{simulation_crystal_role_openness};

    static auto given(const simulation_crystal_scene& scene) -> std::array<Given, 2> {
        return {{
            {.texture = scene.raised, .member = "raised", .role = simulation_crystal_role_raised, .starts = true},
            {.texture = scene.vapor, .member = "vapor", .role = simulation_crystal_role_vapor},
        }};
    }

    static auto record(const simulation_crystal_scene& scene, const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells, Field_moment moment) -> simulation_crystal_step {
        return {.domain = domain, .cells = {cells[0], cells[1], cells[2]}, .parameters = scene.parameters, .time = static_cast<float>(moment.time), .interval = static_cast<float>(moment.interval)};
    }

    static auto quantities(double time) -> std::array<Quantity, simulation_reaction_quantity_count> {
        return growth_quantities(simulation_crystal_role_state, {.role = simulation_crystal_role_height, .unit = parameter_unit_meter}, time);
    }
};

}

}

SIMULATION_GRID(crystal, crystal, Crystal, simulation_crystal_scene, simulation_reaction_quantity)
