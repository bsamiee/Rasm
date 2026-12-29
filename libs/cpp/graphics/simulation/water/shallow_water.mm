#include "shallow_water.h"

#import <Metal/Metal.h>

#include <array>
#include <cstdint>

#include "foam.hxx"
#include "graphics/simulation/bodies.hxx"
#include "graphics/simulation/domain.hxx"
#include "graphics/simulation/fields.hxx"

// --- [TYPES] ---------------------------------------------------------------------------

namespace graphics::simulation {

namespace {

struct Shallows : Grid_problem<> {
    static constexpr std::array walls{simulation_shallow_role_openness, simulation_shallow_role_velocity};
    static constexpr bool keeps_raised = true;

    static auto given(const simulation_shallow_scene& scene) -> std::array<Given, 5> {
        return {{
            {.texture = scene.bed, .member = "bed", .role = simulation_shallow_role_bed},
            {.texture = scene.raised, .member = "raised", .role = simulation_shallow_role_raised, .starts = true},
            {.texture = scene.inflow, .member = "inflow", .role = simulation_shallow_role_inflow},
            {.texture = scene.pressure, .member = "pressure", .role = simulation_shallow_role_pressure},
            {.texture = scene.sea, .member = "sea", .role = simulation_shallow_role_sea},
        }};
    }

    static auto record(const simulation_shallow_scene& scene, const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells, Field_moment moment) -> simulation_shallow_step {
        return {.domain = domain, .cells = {cells[0], cells[1], cells[2]}, .water = scene.water, .interval = static_cast<float>(moment.interval)};
    }

    static auto quantities(double) -> std::array<Quantity, simulation_shallow_quantity_openness + 1U> {
        return {{
            {.role = simulation_shallow_role_state, .unit = parameter_unit_meter},
            {.role = simulation_shallow_role_state, .unit = parameter_unit_meter_per_second, .first = 1U, .lanes = 2U},
            {.role = simulation_shallow_role_state, .unit = parameter_unit_meter, .first = 3U},
            {.role = simulation_shallow_role_openness, .first = 3U},
        }};
    }
};

}

}

SIMULATION_GRID(shallow, water, Shallows, simulation_shallow_scene, simulation_shallow_quantity)

namespace graphics::simulation {

auto surface_of(const simulation_shallow& water) -> Foam_input {
    return Foam_input::from(water.held, [](const auto& solver, const auto& state) static { return Water{.domain = solver.domain(), .shallow = state.grid.at(simulation_shallow_role_state)}; });
}

}
