#include "ocean.h"

#include <cstdint>
#include <memory>
#include <optional>
#include <utility>
#include <vector>

#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/queue.hpp"
#include "graphics/simulation/world.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

namespace graphics::simulation {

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
        const simulation_ocean_frame frame{.sea = sea, .bands = {}, .side = side, .time = 0.0};
        return accepted(operation_of<simulation_ocean_plan>(frame)).transform([&](std::optional<std::int64_t> memory) {
            return Scene{.sea = sea, .bands = simulation_ocean_bands(&sea, side), .needs = {.memory = memory}};
        });
    }

    auto stepped(Step& step, const Scene& scene, const State&) const -> std::expected<State, scheduling::Failure> {
        const simulation_ocean_frame frame{.sea = scene.sea, .bands = scene.bands, .side = side, .time = step.moment.end()};
        std::vector<scheduling::Bound> resources(simulation_ocean_role_spectrum + 1U);
        return step.run(operation_of<simulation_ocean_plan>(frame, resources, roles(simulation_ocean_role_waves, simulation_ocean_role_motion))).transform([&](Results made) {
            return State{.made = std::move(made), .bands = scene.bands};
        });
    }
};

struct Foam {
    struct Scene {
        simulation_foam foam;
        std::shared_ptr<const Track<Ocean>> ocean;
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

struct simulation_ocean {
    graphics::simulation::Handle<graphics::simulation::Ocean> held;
};

struct simulation_foams {
    graphics::simulation::Handle<graphics::simulation::Foam> held;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FOAM]

namespace graphics::simulation {

auto Foam::scene(const simulation_foam_scene& stated, double frame) const -> std::expected<Scene, scheduling::Failure> {
    const simulation_foam_frame first{.foam = stated.foam, .before = {}, .bands = {}, .side = side, .time = 0.0, .interval = static_cast<float>(frame)};
    return accepted(operation_of<simulation_foam_plan>(first)).transform([&](std::optional<std::int64_t> memory) {
        const std::shared_ptr<const Track<Ocean>> ocean = stated.ocean->held.track;
        return Scene{.foam = stated.foam, .ocean = ocean, .needs = {.followed = {ocean}, .memory = memory}};
    });
}

auto Foam::stepped(Step& step, const Scene& scene, const State& before) const -> std::expected<State, scheduling::Failure> {
    const auto sea = step.state(*scene.ocean).transform([](const Ocean::State& held) static { return held; }).value_or(Ocean::State{});
    const simulation_foam_frame frame{.foam = scene.foam, .before = before.window, .bands = sea.bands, .side = side, .time = step.moment.end(), .interval = static_cast<float>(step.moment.interval)};
    std::vector<scheduling::Bound> resources(simulation_foam_role_waves + 1U);
    resources[simulation_foam_role_waves].resource = sea.made.at(simulation_ocean_role_waves);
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
    return reported(error, [&] { return created(*world, *sea, ocean, side); });
}

auto simulation_ocean_edit(simulation_ocean* ocean, const simulation_ocean_sea* sea, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return ocean->held.edit(*sea); });
}

auto simulation_ocean_planes_read(const simulation_ocean* ocean, const simulation_frame* frame, simulation_ocean_planes* planes, void** error) noexcept -> scheduling_status {
    return reported(error, [&] {
        return ocean->held.state(*frame).transform([&](const Ocean::State& state) {
            *planes = {.waves = state.made.at(simulation_ocean_role_waves), .motion = state.made.at(simulation_ocean_role_motion), .bands = state.bands, .time = frame->held->time()};
        });
    });
}

auto simulation_ocean_destroy(simulation_ocean* _Nullable ocean) noexcept -> void { std::default_delete<simulation_ocean>{}(ocean); }

auto simulation_foams_create(simulation_world* world, const simulation_foam_scene* scene, uint32_t side, simulation_foams** foams, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return created(*world, *scene, foams, side); });
}

auto simulation_foams_edit(simulation_foams* foams, const simulation_foam_scene* scene, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return foams->held.edit(*scene); });
}

auto simulation_foams_planes_read(const simulation_foams* foams, const simulation_frame* frame, simulation_foam_planes* planes, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return foams->held.state(*frame).transform([&](const Foam::State& state) { *planes = {.age = state.made.at(simulation_foam_role_age), .window = state.window}; }); });
}

auto simulation_foams_destroy(simulation_foams* _Nullable foams) noexcept -> void { std::default_delete<simulation_foams>{}(foams); }
