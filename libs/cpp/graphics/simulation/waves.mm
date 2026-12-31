#include "waves.h"

#include <array>
#include <cstdint>

#import <Metal/Metal.h>

#include "data/parameters/parameter.h"

#include "bodies.hxx"
#include "domain.h"
#include "domain.hxx"
#include "fields.hxx"

// --- [TYPES] ---------------------------------------------------------------------------

namespace graphics::simulation {

namespace {

struct Waves : Grid_problem<> {
    static constexpr std::array walls{simulation_wave_role_openness};
    static constexpr bool keeps_raised = true;

    static auto given(const simulation_wave_scene& scene) -> std::array<Given, 3> {
        return {{
            {.texture = scene.forcing, .member = "forcing", .role = simulation_wave_role_forcing},
            {.texture = scene.speeds, .member = "speeds", .role = simulation_wave_role_speeds},
            {.texture = scene.raised, .member = "raised", .role = simulation_wave_role_raised, .starts = true},
        }};
    }

    static auto record(const simulation_wave_scene& scene, const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells, Field_moment moment) -> simulation_wave_step {
        return {
            .domain = domain, .cells = {cells[0], cells[1], cells[2]}, .speed = scene.speed, .damping = scene.damping, .absorption = scene.absorption, .interval = static_cast<float>(moment.interval)
        };
    }

    static auto quantities(double) -> std::array<Quantity, simulation_wave_quantity_count> {
        return {{
            {.role = simulation_wave_role_state, .unit = parameter_unit_meter},
            {.role = simulation_wave_role_state, .unit = parameter_unit_meter_per_second, .first = 1U},
            {.role = simulation_wave_role_surface, .first = 1U, .lanes = 3U},
            {.role = simulation_wave_role_openness, .first = 3U},
        }};
    }
};

}

}

SIMULATION_GRID(waves, waves, Waves, simulation_wave_scene, simulation_wave_quantity)
