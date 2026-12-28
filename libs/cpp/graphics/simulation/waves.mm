#include "waves.h"

#include <Metal/Metal.h>
#include <objc/objc.h>

#include <array>
#include <cstdint>
#include <memory>
#include <ranges>

#include "bodies.hxx"
#include "domain.hxx"
#include "fields.hxx"
#include "graphics/scheduling/outcome.hxx"
#include "graphics/scheduling/queue.h"
#include "world.hxx"

// --- [TYPES] ---------------------------------------------------------------------------

namespace graphics::simulation {

namespace {

struct Waves {
    struct Kept {};

    static constexpr std::uint32_t openness = simulation_wave_role_openness;

    static auto kept(const simulation_wave_scene&) -> Kept { return {}; }

    static auto given(const simulation_wave_scene& scene) -> std::array<Given, 3> {
        return {{
            {.texture = scene.forcing, .member = "forcing", .role = simulation_wave_role_forcing},
            {.texture = scene.speeds, .member = "speeds", .role = simulation_wave_role_speeds},
            {.texture = scene.raised, .member = "raised", .role = simulation_wave_role_raised, .starts = true},
        }};
    }

    static auto record(const simulation_wave_scene& scene, const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells, Field_moment moment, const Kept&) -> simulation_wave_step {
        return {
            .domain = domain, .cells = {cells[0], cells[1], cells[2]}, .speed = scene.speed, .damping = scene.damping, .absorption = scene.absorption, .interval = static_cast<float>(moment.interval)
        };
    }

    static auto quantities(const Kept&, double) -> std::array<Quantity, simulation_wave_quantity_count> {
        return {{
            {.role = simulation_wave_role_state, .unit = parameter_unit_meter},
            {.role = simulation_wave_role_state, .unit = parameter_unit_meter_per_second, .first = 1U},
            {.role = simulation_wave_role_surface, .first = 1U, .lanes = 3U},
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

struct simulation_waves {
    graphics::simulation::Handle<graphics::simulation::Grid_solver<graphics::simulation::Waves, simulation_wave_scene, simulation_waves_plan>> held;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

using graphics::scheduling::reported;
using graphics::simulation::created;

auto simulation_waves_create(simulation_world* world, const simulation_domain* domain, float cell, const simulation_wave_scene* scene, simulation_waves** waves, void** error) noexcept
    -> scheduling_status {
    return created(*world, *scene, waves, error, *domain, cell);
}

auto simulation_waves_edit(simulation_waves* waves, const simulation_wave_scene* scene, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return waves->held.edit(*scene); });
}

auto simulation_waves_field_read(const simulation_waves* waves, const simulation_frame* frame, simulation_wave_quantity quantity, field_picture* volume, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return waves->held.read(*frame, quantity, *volume); });
}

auto simulation_waves_destroy(simulation_waves* _Nullable waves) noexcept -> void { std::default_delete<simulation_waves>{}(waves); }
