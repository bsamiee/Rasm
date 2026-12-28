#include "reaction.h"

#include <Metal/Metal.h>

#include <array>
#include <cstdint>
#include <memory>

#include "graphics/scheduling/outcome.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/simulation/bodies.hxx"
#include "graphics/simulation/domain.hxx"
#include "graphics/simulation/fields.hxx"
#include "graphics/simulation/world.hxx"

// --- [TYPES] ---------------------------------------------------------------------------

namespace graphics::simulation {

namespace {

struct Reaction {
    struct Kept {
        id<MTLTexture> _Nullable raised{};
        float height{};
    };

    static constexpr std::uint32_t openness = simulation_reaction_role_openness;

    static auto kept(const simulation_reaction_scene& scene) -> Kept { return {.raised = scene.raised, .height = scene.parameters.height}; }

    static auto given(const simulation_reaction_scene& scene) -> std::array<Given, 4> {
        return {{
            {.texture = scene.raised, .member = "raised", .role = simulation_reaction_role_raised},
            {.texture = scene.rates, .member = "rates", .role = simulation_reaction_role_rates},
            {.texture = scene.pace, .member = "pace", .role = simulation_reaction_role_pace},
            {.texture = scene.grain, .member = "grain", .role = simulation_reaction_role_grain},
        }};
    }

    static auto record(const simulation_reaction_scene& scene, const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells, Field_moment moment, const Kept& before)
        -> simulation_reaction_step {
        return {
            .domain = domain,
            .cells = {cells[0], cells[1], cells[2]},
            .parameters = scene.parameters,
            .time = static_cast<float>(moment.time),
            .interval = static_cast<float>(moment.interval),
            .begins = scene.raised != before.raised ? 1U : 0U
        };
    }

    static auto quantities(const Kept& kept, double time) -> std::array<Quantity, simulation_reaction_quantity_count> {
        constexpr std::uint32_t role = simulation_reaction_role_state;
        return {{
            {.role = role},
            {.role = role, .first = 1U},
            {.role = role, .unit = parameter_unit_meter, .scale = kept.height},
            {.role = role, .unit = parameter_unit_second, .first = 2U},
            {.role = role, .unit = parameter_unit_second, .scale = -1.0F, .offset = static_cast<float>(time), .first = 2U},
            {.role = role, .unit = parameter_unit_meter, .first = 3U},
        }};
    }
};

}

}

struct simulation_reaction {
    graphics::simulation::Handle<graphics::simulation::Grid_solver<graphics::simulation::Reaction, simulation_reaction_scene, simulation_reaction_plan>> held;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

using graphics::scheduling::reported;
using graphics::simulation::created;

auto simulation_reaction_create(simulation_world* world, const simulation_domain* domain, float cell, const simulation_reaction_scene* scene, simulation_reaction** reaction, void** error) noexcept
    -> scheduling_status {
    return created(*world, *scene, reaction, error, *domain, cell);
}

auto simulation_reaction_edit(simulation_reaction* reaction, const simulation_reaction_scene* scene, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return reaction->held.edit(*scene); });
}

auto simulation_reaction_field_read(const simulation_reaction* reaction, const simulation_frame* frame, simulation_reaction_quantity quantity, field_picture* volume, void** error) noexcept
    -> scheduling_status {
    return reported(error, [&] { return reaction->held.read(*frame, quantity, *volume); });
}

auto simulation_reaction_destroy(simulation_reaction* _Nullable reaction) noexcept -> void { std::default_delete<simulation_reaction>{}(reaction); }
