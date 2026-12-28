#include "liquid.hxx"

#include <Metal/Metal.h>
#include <objc/objc.h>

#include <array>
#include <cstdint>
#include <memory>
#include <vector>

#include "foam.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/simulation/bodies.hxx"
#include "graphics/simulation/domain.hxx"
#include "graphics/simulation/fields.hxx"
#include "graphics/simulation/world.hxx"

// --- [TYPES] ---------------------------------------------------------------------------

namespace graphics::simulation {

namespace {

struct Liquid {
    struct Kept {};

    static constexpr std::uint32_t velocity = simulation_liquid_role_velocity;
    static constexpr std::uint32_t openness = simulation_liquid_role_openness;

    static auto kept(const simulation_liquid_scene&) -> Kept { return {}; }

    static auto given(const simulation_liquid_scene& scene) -> std::array<Given, 1> { return {{{.texture = scene.sea, .member = "sea", .role = simulation_liquid_role_sea}}}; }

    static auto pictures(const simulation_liquid_step& step) -> std::vector<field_picture_slot> { return pictures_in(liquid_sources(step).value_or(Rows{})); }

    static auto record(const simulation_liquid_scene& scene, const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells, Field_moment moment, const Kept&) -> simulation_liquid_step {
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

    static auto quantities(const Kept&, double) -> std::array<Quantity, simulation_liquid_quantity_temperature + 1U> {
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

struct simulation_liquid {
    graphics::simulation::Handle<graphics::simulation::Grid_solver<graphics::simulation::Liquid, simulation_liquid_scene, simulation_liquid_plan>> held;
};

namespace graphics::simulation {

auto surface_of(const simulation_liquid& water) -> Foam_input {
    return Foam_input::from(water.held, [](const auto& solver, const auto& state) static { return Water{.domain = solver.domain(), .liquid = state.grid.at(simulation_liquid_role_grid)}; });
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

using graphics::scheduling::reported;
using graphics::simulation::created;

auto simulation_liquid_create(simulation_world* world, const simulation_domain* domain, float cell, const simulation_liquid_scene* scene, simulation_liquid** liquid, void** error) noexcept
    -> scheduling_status {
    return created(*world, *scene, liquid, error, *domain, cell);
}

auto simulation_liquid_edit(simulation_liquid* liquid, const simulation_liquid_scene* scene, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return liquid->held.edit(*scene); });
}

auto simulation_liquid_field_read(const simulation_liquid* liquid, const simulation_frame* frame, simulation_liquid_quantity quantity, field_picture* volume, void** error) noexcept
    -> scheduling_status {
    return reported(error, [&] { return liquid->held.read(*frame, quantity, *volume); });
}

auto simulation_liquid_destroy(simulation_liquid* _Nullable liquid) noexcept -> void { std::default_delete<simulation_liquid>{}(liquid); }
