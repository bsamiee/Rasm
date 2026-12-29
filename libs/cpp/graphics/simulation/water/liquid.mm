#include "liquid.hxx"

#import <Metal/Metal.h>
#include <objc/objc.h>

#include <array>
#include <cstdint>
#include <vector>

#include "foam.hxx"
#include "graphics/simulation/bodies.hxx"
#include "graphics/simulation/domain.hxx"
#include "graphics/simulation/fields.hxx"

// --- [TYPES] ---------------------------------------------------------------------------

namespace graphics::simulation {

namespace {

struct Liquid : Grid_problem<&simulation_liquid_scene::sources> {
    static constexpr std::array walls{simulation_liquid_role_openness, simulation_liquid_role_velocity};

    static auto given(const simulation_liquid_scene& scene) -> std::array<Given, 1> { return {{{.texture = scene.sea, .member = "sea", .role = simulation_liquid_role_sea}}}; }

    static auto pictures(const simulation_liquid_step& step) -> std::vector<field_picture_slot> { return pictures_in(liquid_sources(step).value_or(Rows{})); }

    static auto record(const simulation_liquid_scene& scene, const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells, Field_moment moment) -> simulation_liquid_step {
        return {
            .frame =
                {.domain = domain,
                    .cells = {cells[0], cells[1], cells[2]},
                    .matter = scene.matter,
                    .start = scene.start,
                    .span = scene.span,
                    .interval = static_cast<float>(moment.interval),
                    .time = static_cast<float>(moment.time),
                    .seed = scene.seed,
                    .count = scene.count,
                    .substeps = scene.substeps,
                    .cycles = scene.cycles},
            .sources = scene.sources,
            .follows = scene.follows
        };
    }

    static auto quantities(double) -> std::array<Quantity, simulation_liquid_quantity_temperature + 1U> {
        return {{
            {.role = simulation_liquid_role_grid, .unit = parameter_unit_meter_per_second, .lanes = 3U},
            {.role = simulation_liquid_role_grid, .first = 3U},
            {.role = simulation_liquid_role_distance, .unit = parameter_unit_meter},
            {.role = simulation_liquid_role_dye, .lanes = 3U},
            {.role = simulation_liquid_role_dye, .unit = parameter_unit_kelvin, .first = 3U},
        }};
    }
};

}

}

SIMULATION_GRID(liquid, liquid, Liquid, simulation_liquid_scene, simulation_liquid_quantity)

namespace graphics::simulation {

auto surface_of(const simulation_liquid& water) -> Foam_input {
    return Foam_input::from(water.held, [](const auto& solver, const auto& state) static { return Water{.domain = solver.domain(), .liquid = state.grid.at(simulation_liquid_role_grid)}; });
}

}
