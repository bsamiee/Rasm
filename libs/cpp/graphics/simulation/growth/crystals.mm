#include "crystals.h"

#include <Metal/Metal.h>

#include <array>
#include <cstdint>
#include <memory>

#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/simulation/bodies.hxx"
#include "graphics/simulation/domain.hxx"
#include "graphics/simulation/fields.hxx"
#include "graphics/simulation/world.hxx"

// --- [TYPES] ---------------------------------------------------------------------------

namespace graphics::simulation {

namespace {

struct Crystal {
    struct Kept {};

    static constexpr std::uint32_t openness = simulation_crystal_role_openness;

    static auto kept(const simulation_crystal_scene&) -> Kept { return {}; }

    static auto given(const simulation_crystal_scene& scene) -> std::array<Given, 2> {
        return {{
            {.texture = scene.raised, .member = "raised", .role = simulation_crystal_role_raised, .starts = true},
            {.texture = scene.vapor, .member = "vapor", .role = simulation_crystal_role_vapor},
        }};
    }

    static auto record(const simulation_crystal_scene& scene, const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells, Field_moment moment, const Kept&) -> simulation_crystal_step {
        return {.domain = domain, .cells = {cells[0], cells[1], cells[2]}, .parameters = scene.parameters, .time = static_cast<float>(moment.time), .interval = static_cast<float>(moment.interval)};
    }

    static auto quantities(const Kept&, double time) -> std::array<Quantity, simulation_reaction_quantity_count> {
        constexpr std::uint32_t role = simulation_crystal_role_state;
        return {{
            {.role = role},
            {.role = role, .first = 1U},
            {.role = simulation_crystal_role_height, .unit = parameter_unit_meter},
            {.role = role, .unit = parameter_unit_second, .first = 2U},
            {.role = role, .unit = parameter_unit_second, .scale = -1.0F, .offset = static_cast<float>(time), .first = 2U},
            {.role = role, .unit = parameter_unit_meter, .first = 3U},
        }};
    }
};

}

}

struct simulation_crystal {
    graphics::simulation::Handle<graphics::simulation::Grid_solver<graphics::simulation::Crystal, simulation_crystal_scene, simulation_crystal_plan>> held;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

using graphics::scheduling::reported;
using graphics::simulation::created;

auto simulation_crystal_create(simulation_world* world, const simulation_domain* domain, float cell, const simulation_crystal_scene* scene, simulation_crystal** crystal, void** error) noexcept
    -> scheduling_status {
    return created(*world, *scene, crystal, error, *domain, cell);
}

auto simulation_crystal_edit(simulation_crystal* crystal, const simulation_crystal_scene* scene, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return crystal->held.edit(*scene); });
}

auto simulation_crystal_field_read(const simulation_crystal* crystal, const simulation_frame* frame, simulation_reaction_quantity quantity, field_picture* volume, void** error) noexcept
    -> scheduling_status {
    return reported(error, [&] { return crystal->held.read(*frame, quantity, *volume); });
}

auto simulation_crystal_destroy(simulation_crystal* _Nullable crystal) noexcept -> void { std::default_delete<simulation_crystal>{}(crystal); }
