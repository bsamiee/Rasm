#include "system.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/queue.hpp"
#include "graphics/simulation/domain.hpp"
#include "graphics/simulation/fluids/flow.hpp"
#include "graphics/simulation/graphs.hpp"
#include "graphics/simulation/world.hpp"
#include "solver.h"
#include "solver.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

namespace graphics::simulation {

class Particles {
public:
    struct Design {
        Held_nodes nodes{};
        simulation_particle_design stated{};
        std::shared_ptr<const Track<Fluid>> air{};

        explicit Design(const simulation_particle_design& design);
    };

    struct Scene {
        std::shared_ptr<const Design> design;
        Needs needs;
    };

    struct State {
        id<MTLBuffer> particles{};
        id<MTLBuffer> homes{};
        id<MTLBuffer> order{};
        id<MTLBuffer> store{};
        std::vector<std::shared_ptr<const Lease>> leases{};
    };

    Particles(const simulation_domain& domain, std::uint32_t capacity)
        : domain_{domain}, capacity_{capacity} {}

    auto scene(const simulation_particle_design& stated, double) const -> std::expected<Scene, scheduling::Failure>;

    auto blank(Step&, const Scene&) const -> std::expected<State, scheduling::Failure> { return State{}; }

    auto stepped(Step& step, const Scene& scene, const State& before) const -> std::expected<State, scheduling::Failure>;

    auto joined(const Scene&, const Scene& next) const -> Scene { return next; }

private:
    struct Plan : Planner<simulation_particle_step, simulation_particles_plan> {};

    auto step_of(const Design& design, double time, double interval) const -> simulation_particle_step {
        return {.design = &design.stated, .domain = design.air ? design.air->solver().domain() : domain_, .capacity = capacity_, .time = time, .interval = interval};
    }

    simulation_domain domain_;
    std::uint32_t capacity_;
};

}

struct simulation_particles {
    graphics::simulation::Handle<graphics::simulation::Particles> held;
};

namespace {

using data::outcomes::borrowed;
using graphics::scheduling::Bound;
using graphics::scheduling::Failure;
using graphics::scheduling::refused;
using graphics::scheduling::reported;
using graphics::simulation::Particles;

}

namespace graphics::simulation {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SCENE]

Particles::Design::Design(const simulation_particle_design& design)
    : stated{design}, air{design.fluid != nullptr ? design.fluid->held.track : nullptr} {
    stated.fields = nodes.fields(borrowed(design.fields, design.field_count), particle_fields).data();
    stated.sources = nodes.hold(borrowed(design.sources, design.source_count), source_bytes).data();
    stated.forces = nodes.hold(borrowed(design.forces, design.force_count), force_bytes).data();
    stated.fluid = nullptr;
}

auto Particles::scene(const simulation_particle_design& stated, double) const -> std::expected<Scene, Failure> {
    return scheduling::valid({bounded(domain_)}).and_then([&] { return Plan::accepted(step_of(Design{stated}, 0.0, 1.0), {}); }).transform([&] {
        const auto design = std::make_shared<const Design>(stated);
        const auto textures = design->nodes.textures() | std::views::transform([](void* texture) static -> id<MTLAllocation> { return (__bridge id<MTLTexture>)texture; });
        Needs needs{.named = textures | std::ranges::to<std::vector>(), .passing = stated.passing != 0U};
        needs.followed.append_range(std::views::repeat(design->air, design->air ? 1 : 0));
        return Scene{.design = design, .needs = std::move(needs)};
    });
}

// --- [STEPS]

auto Particles::stepped(Step& step, const Scene& scene, const State& before) const -> std::expected<State, Failure> {
    constexpr auto wanted = std::uint64_t{1} << simulation_particles_role_particles
                            | std::uint64_t{1} << simulation_particles_role_homes
                            | std::uint64_t{1} << simulation_particles_role_order
                            | std::uint64_t{1} << simulation_particles_role_store;
    const auto record = step_of(*scene.design, step.moment.start(), step.moment.interval);
    const auto named = pictures(record);
    const auto solved = [&](const std::vector<field_picture_slot>& slots) {
        std::vector<Bound> resources(simulation_particles_role_pictures + slots.size());
        resources[simulation_particles_role_before].resource = before.particles;
        resources[simulation_particles_role_order_before].resource = before.order;
        resources[simulation_particles_role_store_before].resource = before.store;
        resources[simulation_particles_role_homes_before].resource = before.homes;
        std::ranges::for_each(std::views::zip(slots, resources | std::views::drop(simulation_particles_role_pictures)), [](auto pair) static {
            auto& [slot, bound] = pair;
            bound.resource = (__bridge id<MTLTexture>)slot.texture;
        });
        std::ranges::for_each(std::views::repeat(scene.design->air, scene.design->air ? 1 : 0), [&](const std::shared_ptr<const Track<Fluid>>& air) {
            std::ranges::for_each(step.state(*air).transform([](const Fluid::State& state) static { return std::vector{state}; }).value_or({}), [&](const Fluid::State& state) {
                resources[simulation_particles_role_velocity].resource = state.texture(simulation_fluid_role_velocity);
                resources[simulation_particles_role_faces].resource = state.texture(simulation_fluid_role_faces);
                resources[simulation_particles_role_walls].resource = state.texture(simulation_fluid_role_walls);
            });
        });
        const auto buffer_of = [&](simulation_particles_role role) { return static_cast<id<MTLBuffer>>(resources[role].resource); };
        return step.run(Plan::operation(record, resources, wanted)).transform([&](const std::shared_ptr<const Lease>& lease) {
            return State{
                .particles = buffer_of(simulation_particles_role_particles),
                .homes = buffer_of(simulation_particles_role_homes),
                .order = buffer_of(simulation_particles_role_order),
                .store = buffer_of(simulation_particles_role_store),
                .leases = {lease}
            };
        });
    };
    return named ? solved(*named) : refused(named.error());
}

// --- [INTERFACE]

extern "C" auto simulation_particles_create(
    simulation_world* world, const simulation_domain* domain, uint32_t capacity, const simulation_particle_design* design, simulation_particles** particles, void** error) noexcept
    -> scheduling_status {
    return reported(error, [&] { return created(*world, Particles{*domain, capacity}, *design, particles); });
}

extern "C" auto simulation_particles_edit(simulation_particles* particles, const simulation_particle_design* design, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return particles->held.edit(*design); });
}

extern "C" auto simulation_particles_buffers_read(const simulation_particles* particles, const simulation_frame* frame, simulation_particle_buffers* buffers, void** error) noexcept
    -> scheduling_status {
    return reported(error, [&] {
        return particles->held.state(*frame).transform(
            [&](const Particles::State& state) { *buffers = {.particles = state.particles, .homes = state.homes, .order = state.order, .store = state.store, .time = frame->held->time()}; });
    });
}

extern "C" auto simulation_particles_destroy(simulation_particles* _Nullable particles) noexcept -> void { std::default_delete<simulation_particles>{}(particles); }

}
