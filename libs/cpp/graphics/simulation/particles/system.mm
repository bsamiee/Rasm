#include "system.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <utility>
#include <vector>

#import <Metal/Metal.h>

#include "data/outcomes/borrowed.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/plan.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/scheduling/queue.hxx"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/simulation/bodies.hxx"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/fields.h"
#include "graphics/simulation/fields.hxx"
#include "graphics/simulation/fluids/flow.h"
#include "graphics/simulation/fluids/flow.hxx"
#include "graphics/simulation/world.h"
#include "graphics/simulation/world.hxx"

#include "solver.h"
#include "solver.hxx"

using graphics::scheduling::reported;
using graphics::simulation::created;

namespace graphics::simulation {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

class Particles {
public:
    struct Scene {
        simulation_particle_design stated;
        std::shared_ptr<const Held_lists> lists{};
        std::shared_ptr<const Track<Fluid>> air;
        Needs needs{};
    };

    struct State {
        Results made{};
    };

    Particles(const simulation_domain& domain, std::uint32_t capacity)
        : domain_{domain}, capacity_{capacity} {}

    auto scene(const simulation_particle_design& stated, double frame) const -> std::expected<Scene, scheduling::Failure> {
        Scene made{.stated = stated, .air = stated.fluid != nullptr ? stated.fluid->held.track : nullptr};
        const auto lists = std::make_shared<Held_lists>();
        return plan_size(operation_of<simulation_particles_plan>(step_of(made, 0.0, frame)))
            .and_then([&](std::size_t) { return lists->followed({.fields = stated.fields, .field_count = stated.field_count}, particle_fields); })
            .transform([&](const simulation_fields& fields) {
                made.stated.fields = fields.fields;
                made.stated.sources = lists->nodes(data::outcomes::borrowed(stated.sources, stated.source_count), source_sizes).data();
                made.stated.forces = lists->nodes(data::outcomes::borrowed(stated.forces, stated.force_count), force_sizes).data();
                made.stated.fluid = nullptr;
                made.lists = lists;
                made.needs = {.named = named(lists->textures(), "fields"), .passing = stated.passing != 0U};
                made.needs.followed.append_range(made.air ? std::optional{made.air} : std::nullopt);
                return std::move(made);
            });
    }

    auto stepped(Step& step, const Scene& scene, const State& before) const -> std::expected<State, scheduling::Failure> {
        constexpr auto wanted = scheduling::role_mask(simulation_particles_role_particles, simulation_particles_role_homes, simulation_particles_role_order, simulation_particles_role_store);
        const auto record = step_of(scene, step.moment.start(), step.moment.interval);
        const auto solved = [&](const std::vector<field_picture_slot>& slots) {
            auto resources = bound_after(simulation_particles_role_pictures, slots);
            const auto carry = [&](const Results& from, simulation_particles_role into, std::uint32_t role) { resources[into].resource = from.at<id<MTLResource>>(role); };
            carry(before.made, simulation_particles_role_before, simulation_particles_role_particles);
            carry(before.made, simulation_particles_role_order_before, simulation_particles_role_order);
            carry(before.made, simulation_particles_role_store_before, simulation_particles_role_store);
            carry(before.made, simulation_particles_role_homes_before, simulation_particles_role_homes);
            const auto air = scene.air != nullptr ? step.state(*scene.air) : std::nullopt;
            std::ranges::for_each(air, [&](const Fluid::State& flow) {
                carry(flow.made, simulation_particles_role_velocity, simulation_fluid_role_velocity);
                carry(flow.made, simulation_particles_role_faces, simulation_fluid_role_faces);
                carry(flow.made, simulation_particles_role_walls, simulation_fluid_role_walls);
            });
            return step.run(operation_of<simulation_particles_plan>(record, resources, wanted)).transform([](Results made) static { return State{.made = std::move(made)}; });
        };
        return pictures(record).transform_error(refusing).and_then(solved);
    }

private:
    auto step_of(const Scene& scene, double time, double interval) const -> simulation_particle_step {
        return {.design = &scene.stated, .domain = scene.air ? scene.air->solver().domain() : domain_, .capacity = capacity_, .time = time, .interval = interval};
    }

    simulation_domain domain_;
    std::uint32_t capacity_;
};

}

}

struct simulation_particles {
    graphics::simulation::Handle<graphics::simulation::Particles> held;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto simulation_particles_create(
    simulation_world* world, const simulation_domain* domain, uint32_t capacity, const simulation_particle_design* design, simulation_particles** particles, void** error) noexcept
    -> scheduling_status {
    return created(*world, *design, particles, error, *domain, capacity);
}

auto simulation_particles_edit(simulation_particles* particles, const simulation_particle_design* design, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return particles->held.edit(*design); });
}

auto simulation_particles_buffers_read(const simulation_particles* particles, const simulation_frame* frame, simulation_particle_buffers* buffers, void** error) noexcept -> scheduling_status {
    return reported(error, [&] {
        return particles->held.state(*frame).transform([&](const graphics::simulation::Particles::State& state) {
            const auto buffer = [&](simulation_particles_role role) { return state.made.at<id<MTLBuffer>>(role); };
            *buffers = {
                .particles = buffer(simulation_particles_role_particles),
                .homes = buffer(simulation_particles_role_homes),
                .order = buffer(simulation_particles_role_order),
                .store = buffer(simulation_particles_role_store),
                .time = frame->held->seconds
            };
        });
    });
}

auto simulation_particles_destroy(simulation_particles* _Nullable particles) noexcept -> void { std::default_delete<simulation_particles>{}(particles); }
