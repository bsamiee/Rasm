#include <array>
#include <cstdint>
#include <memory>

#import <Metal/Metal.h>

#include "data/parameters/parameter.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/simulation/bodies.hxx"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/domain.hxx"
#include "graphics/simulation/fields.hxx"
#include "graphics/simulation/world.h"
#include "graphics/simulation/world.hxx"

#include "crystals.h"
#include "reaction.h"

namespace graphics::simulation {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto growth_quantities(std::uint32_t role, Quantity height, double time) {
    return std::array{
        Quantity{.role = role},
        Quantity{.role = role, .first = 1U},
        height,
        Quantity{.role = role, .unit = parameter_unit_second, .first = 2U},
        Quantity{.role = role, .unit = parameter_unit_second, .scale = -1.0F, .offset = static_cast<float>(time), .first = 2U},
        Quantity{.role = role, .unit = parameter_unit_meter, .first = 3U},
    };
}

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

struct Reaction : Grid_problem<> {
    id<MTLTexture> _Nullable raised{};
    float height{};

    static constexpr std::array walls{simulation_reaction_role_openness};

    static auto kept(const simulation_reaction_scene& scene) -> Reaction { return {.raised = scene.raised, .height = scene.parameters.height}; }

    static auto given(const simulation_reaction_scene& scene) -> std::array<Given, 4> {
        return {{
            {.texture = scene.raised, .member = "raised", .role = simulation_reaction_role_raised},
            {.texture = scene.rates, .member = "rates", .role = simulation_reaction_role_rates},
            {.texture = scene.pace, .member = "pace", .role = simulation_reaction_role_pace},
            {.texture = scene.grain, .member = "grain", .role = simulation_reaction_role_grain},
        }};
    }

    auto record(const simulation_reaction_scene& scene, const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells, Field_moment moment) const -> simulation_reaction_step {
        return {
            .domain = domain,
            .cells = {cells[0], cells[1], cells[2]},
            .parameters = scene.parameters,
            .time = static_cast<float>(moment.time),
            .interval = static_cast<float>(moment.interval),
            .begins = scene.raised != raised ? 1U : 0U
        };
    }

    auto quantities(double time) const -> std::array<Quantity, simulation_reaction_quantity_count> {
        return growth_quantities(simulation_reaction_role_state, {.role = simulation_reaction_role_state, .unit = parameter_unit_meter, .scale = height}, time);
    }
};

}

}

SIMULATION_GRID(crystal, crystal, Crystal, simulation_crystal_scene, simulation_reaction_quantity)

SIMULATION_GRID(reaction, reaction, Reaction, simulation_reaction_scene, simulation_reaction_quantity)
