#include "shallow_water.h"

#include <Metal/Metal.h>
#include <objc/objc.h>

#include <array>
#include <cstdint>
#include <memory>
#include <ranges>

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

struct Shallows {
    struct Kept {};

    static constexpr std::uint32_t velocity = simulation_shallow_role_velocity;
    static constexpr std::uint32_t openness = simulation_shallow_role_openness;

    static auto kept(const simulation_shallow_scene&) -> Kept { return {}; }

    static auto given(const simulation_shallow_scene& scene) -> std::array<Given, 5> {
        return {{
            {.texture = scene.bed, .member = "bed", .role = simulation_shallow_role_bed},
            {.texture = scene.raised, .member = "raised", .role = simulation_shallow_role_raised, .starts = true},
            {.texture = scene.inflow, .member = "inflow", .role = simulation_shallow_role_inflow},
            {.texture = scene.pressure, .member = "pressure", .role = simulation_shallow_role_pressure},
            {.texture = scene.sea, .member = "sea", .role = simulation_shallow_role_sea},
        }};
    }

    static auto record(const simulation_shallow_scene& scene, const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells, Field_moment moment, const Kept&) -> simulation_shallow_step {
        return {.domain = domain, .cells = {cells[0], cells[1], cells[2]}, .water = scene.water, .interval = static_cast<float>(moment.interval)};
    }

    static auto quantities(const Kept&, double) -> std::array<Quantity, simulation_shallow_quantity_openness + 1U> {
        return {{
            {.role = simulation_shallow_role_state, .unit = parameter_unit_meter},
            {.role = simulation_shallow_role_state, .unit = parameter_unit_meter_per_second, .first = 1U, .lanes = 2U},
            {.role = simulation_shallow_role_state, .unit = parameter_unit_meter, .first = 3U},
            {.role = openness, .first = 3U},
        }};
    }

    template <typename Scene>
    static auto joined(const Scene& held, const Scene& next) -> Scene {
        const id<MTLTexture> _Nullable before = next.stated.raised == nil ? held.stated.raised : nil;
        auto both = next;
        both.stated.raised = before != nil ? before : next.stated.raised;
        both.needs.named.append_range(held.needs.named | std::views::filter([before](const Named& row) { return before != nil && row.allocation == before; }));
        both.needs.passing = next.needs.passing || (before != nil && held.needs.passing);
        return both;
    }
};

}

}

struct simulation_shallow {
    graphics::simulation::Handle<graphics::simulation::Grid_solver<graphics::simulation::Shallows, simulation_shallow_scene, simulation_shallow_plan>> held;
};

namespace graphics::simulation {

auto surface_of(const simulation_shallow& water) -> Foam_input {
    return Foam_input::from(water.held, [](const auto& solver, const auto& state) static { return Water{.domain = solver.domain(), .shallow = state.grid.at(simulation_shallow_role_state)}; });
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

using graphics::scheduling::reported;
using graphics::simulation::created;

auto simulation_shallow_create(simulation_world* world, const simulation_domain* domain, float cell, const simulation_shallow_scene* scene, simulation_shallow** water, void** error) noexcept
    -> scheduling_status {
    return created(*world, *scene, water, error, *domain, cell);
}

auto simulation_shallow_edit(simulation_shallow* water, const simulation_shallow_scene* scene, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return water->held.edit(*scene); });
}

auto simulation_shallow_field_read(const simulation_shallow* water, const simulation_frame* frame, simulation_shallow_quantity quantity, field_picture* volume, void** error) noexcept
    -> scheduling_status {
    return reported(error, [&] { return water->held.read(*frame, quantity, *volume); });
}

auto simulation_shallow_destroy(simulation_shallow* _Nullable water) noexcept -> void { std::default_delete<simulation_shallow>{}(water); }
