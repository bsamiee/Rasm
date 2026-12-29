#include "ocean.h"

#include <algorithm>
#include <array>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <utility>
#include <vector>

#include "foam.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/plan.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/scheduling/queue.hxx"
#include "graphics/simulation/world.hxx"

// --- [TYPES] ---------------------------------------------------------------------------

namespace graphics::simulation {

namespace {

struct Ocean {
    struct Scene {
        simulation_ocean_sea sea;
        effect_water_bands bands;
        Needs needs{};
    };

    struct State {
        Results made{};
        effect_water_bands bands{};
    };

    std::uint32_t side;

    auto scene(const simulation_ocean_sea& sea, double) const -> std::expected<Scene, scheduling::Failure> {
        const simulation_ocean_frame frame{.sea = sea, .side = side, .time = 0.0};
        return memory_of(operation_of<simulation_ocean_plan>(frame)).transform([&](std::optional<std::int64_t> memory) {
            return Scene{.sea = sea, .bands = simulation_ocean_bands(&sea, side), .needs = {.memory = memory}};
        });
    }

    auto stepped(Step& step, const Scene& scene, const State&) const -> std::expected<State, scheduling::Failure> {
        const simulation_ocean_frame frame{.sea = scene.sea, .side = side, .time = step.moment.end()};
        std::vector<scheduling::Bound> resources(simulation_ocean_role_spectrum + 1U);
        return step.run(operation_of<simulation_ocean_plan>(frame, resources, scheduling::role_mask(simulation_ocean_role_waves, simulation_ocean_role_motion))).transform([&](Results made) {
            return State{.made = std::move(made), .bands = scene.bands};
        });
    }
};

struct Foam {
    struct Scene {
        simulation_foam foam;
        Foam_input water;
        Needs needs;
    };

    struct State {
        Results made{};
        effect_water_window window{};
    };

    std::uint32_t side;

    auto scene(const simulation_foam_scene& stated, double frame) const -> std::expected<Scene, scheduling::Failure>;
    auto stepped(Step& step, const Scene& scene, const State& before) const -> std::expected<State, scheduling::Failure>;
};

}

}

extern "C" struct simulation_ocean {
    graphics::simulation::Handle<graphics::simulation::Ocean> held;
};

extern "C" struct simulation_foams {
    graphics::simulation::Handle<graphics::simulation::Foam> held;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FOAM]

namespace graphics::simulation {

auto Foam::scene(const simulation_foam_scene& stated, double frame) const -> std::expected<Scene, scheduling::Failure> {
    const simulation_foam_frame first{.foam = stated.foam, .before = {}, .bands = {}, .side = side, .interval = static_cast<float>(frame), .time = 0.0};
    return scheduling::valid({{.holds = std::ranges::count(std::array{stated.ocean != nullptr, stated.liquid != nullptr, stated.shallow != nullptr}, true) == 1,
                                 .reason = "names one sea, sheet or liquid",
                                 .control = "water"}})
        .and_then([&] { return memory_of(operation_of<simulation_foam_plan>(first)); })
        .transform([&](std::optional<std::int64_t> memory) {
            const auto sea = [&] {
                return Foam_input::from(stated.ocean->held, [](const Ocean&, const Ocean::State& state) static {
                    return Water{.bands = state.bands, .waves = state.made.at(simulation_ocean_role_waves), .motion = state.made.at(simulation_ocean_role_motion)};
                });
            };
            const auto water = stated.shallow != nullptr ? surface_of(*stated.shallow) : stated.liquid != nullptr ? surface_of(*stated.liquid) : sea();
            return Scene{.foam = stated.foam, .water = water, .needs = {.followed = {water.track}, .memory = memory}};
        });
}

auto Foam::stepped(Step& step, const Scene& scene, const State& before) const -> std::expected<State, scheduling::Failure> {
    const auto sea = scene.water.read(step);
    const simulation_foam_frame frame{
        .foam = scene.foam, .before = before.window, .bands = sea.bands, .side = side, .interval = static_cast<float>(step.moment.interval), .time = step.moment.end(), .domain = sea.domain
    };
    std::vector<scheduling::Bound> resources(simulation_foam_role_liquid + 1U);
    resources[simulation_foam_role_waves].resource = sea.waves;
    resources[simulation_foam_role_motion].resource = sea.motion;
    resources[simulation_foam_role_shallow].resource = sea.shallow;
    resources[simulation_foam_role_liquid].resource = sea.liquid;
    return step.run(operation_of<simulation_foam_plan>(frame, resources), before.made.frames).transform([&](Results made) {
        return State{.made = std::move(made), .window = simulation_foam_window(&frame.foam, &frame.bands, side, frame.time)};
    });
}

}

// --- [INTERFACE]

using graphics::scheduling::reported;
using graphics::simulation::created;
using graphics::simulation::Foam;
using graphics::simulation::Ocean;

auto simulation_ocean_create(simulation_world* world, const simulation_ocean_sea* sea, uint32_t side, simulation_ocean** ocean, void** error) noexcept -> scheduling_status {
    return created(*world, *sea, ocean, error, side);
}

auto simulation_ocean_edit(simulation_ocean* ocean, const simulation_ocean_sea* sea, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return ocean->held.edit(*sea); });
}

auto simulation_ocean_planes_read(const simulation_ocean* ocean, const simulation_frame* frame, simulation_ocean_planes* planes, void** error) noexcept -> scheduling_status {
    return reported(error, [&] {
        return ocean->held.state(*frame).transform([&](const Ocean::State& state) {
            *planes = {.waves = state.made.at(simulation_ocean_role_waves), .motion = state.made.at(simulation_ocean_role_motion), .bands = state.bands, .time = frame->held->seconds};
        });
    });
}

auto simulation_ocean_destroy(simulation_ocean* _Nullable ocean) noexcept -> void { std::default_delete<simulation_ocean>{}(ocean); }

auto simulation_foams_create(simulation_world* world, const simulation_foam_scene* scene, uint32_t side, simulation_foams** foams, void** error) noexcept -> scheduling_status {
    return created(*world, *scene, foams, error, side);
}

auto simulation_foams_edit(simulation_foams* foams, const simulation_foam_scene* scene, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return foams->held.edit(*scene); });
}

auto simulation_foams_planes_read(const simulation_foams* foams, const simulation_frame* frame, simulation_foam_planes* planes, void** error) noexcept -> scheduling_status {
    return reported(error, [&] {
        return foams->held.state(*frame).transform([&](const Foam::State& state) {
            *planes = {
                .age = state.made.at(simulation_foam_role_age),
                .window = state.window,
                .current = state.made.at(simulation_foam_role_current),
                .release = state.made.at(simulation_foam_role_release),
                .contacts = state.made.at(simulation_foam_role_contacts),
                .particles = state.made.at<id<MTLBuffer>>(simulation_foam_role_particles)
            };
        });
    });
}

auto simulation_foams_destroy(simulation_foams* _Nullable foams) noexcept -> void { std::default_delete<simulation_foams>{}(foams); }
