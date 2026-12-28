#include "ocean.h"

#include <array>
#include <cmath>
#include <cstdint>
#include <memory>
#include <utility>
#include <vector>

#include "graphics/simulation/world.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

namespace graphics::simulation {

class Ocean {
public:
    struct Scene {
        simulation_ocean_sea sea;
        effect_water_bands bands;
        Needs needs{.memory = 0};
    };

    struct State {
        id<MTLTexture> waves{};
        id<MTLTexture> motion{};
        effect_water_bands bands{};
        std::vector<std::shared_ptr<const Lease>> leases{};
    };

    explicit Ocean(std::uint32_t side)
        : side_{side} {}

    auto scene(const simulation_ocean_sea& sea, double) const -> std::expected<Scene, scheduling::Failure>;

    auto blank(Step&, const Scene&) const -> std::expected<State, scheduling::Failure> { return State{}; }

    auto stepped(Step& step, const Scene& scene, const State& before) const -> std::expected<State, scheduling::Failure>;

    auto joined(const Scene&, const Scene& next) const -> Scene { return next; }

private:
    struct Plan : Planner<simulation_ocean_frame, simulation_ocean_plan> {};

    std::uint32_t side_;
};

class Foam {
public:
    struct Scene {
        simulation_foam foam;
        std::shared_ptr<const Track<Ocean>> ocean;
        Needs needs;
    };

    struct State {
        scheduling::Stream frames{};
        effect_water_window window{};
        std::vector<std::shared_ptr<const Lease>> leases{};
    };

    explicit Foam(std::uint32_t side)
        : side_{side} {}

    auto scene(const simulation_foam_scene& stated, double frame) const -> std::expected<Scene, scheduling::Failure>;

    auto blank(Step&, const Scene&) const -> std::expected<State, scheduling::Failure> { return State{}; }

    auto stepped(Step& step, const Scene& scene, const State& before) const -> std::expected<State, scheduling::Failure>;

    auto joined(const Scene&, const Scene& next) const -> Scene { return next; }

private:
    struct Plan : Planner<simulation_foam_frame, simulation_foam_plan> {};

    std::uint32_t side_;
};

}

struct simulation_ocean {
    graphics::simulation::Handle<graphics::simulation::Ocean> held;
};

struct simulation_foams {
    graphics::simulation::Handle<graphics::simulation::Foam> held;
};

namespace {

using graphics::scheduling::Bound;
using graphics::scheduling::Failure;
using graphics::scheduling::reported;
using graphics::simulation::Foam;
using graphics::simulation::Ocean;

}

namespace graphics::simulation {

// --- [SCENE] ---------------------------------------------------------------------------

auto Ocean::scene(const simulation_ocean_sea& sea, double) const -> std::expected<Scene, Failure> {
    return Plan::accepted({.sea = sea, .bands = {}, .side = side_, .time = 0.0}, {}).transform([&] { return Scene{.sea = sea, .bands = simulation_ocean_bands(&sea, side_)}; });
}

// --- [STEPS] ---------------------------------------------------------------------------

auto Ocean::stepped(Step& step, const Scene& scene, const State&) const -> std::expected<State, Failure> {
    constexpr auto wanted = std::uint64_t{1} << simulation_ocean_role_waves | std::uint64_t{1} << simulation_ocean_role_motion;
    const simulation_ocean_frame frame{.sea = scene.sea, .bands = scene.bands, .side = side_, .time = step.moment.end()};
    std::array<Bound, simulation_ocean_role_spectrum + 1U> resources{};
    return step.run(Plan::operation(frame, resources, wanted)).transform([&](const std::shared_ptr<const Lease>& lease) {
        return State{
            .waves = static_cast<id<MTLTexture>>(resources[simulation_ocean_role_waves].resource),
            .motion = static_cast<id<MTLTexture>>(resources[simulation_ocean_role_motion].resource),
            .bands = scene.bands,
            .leases = {lease}
        };
    });
}

// --- [FOAM] ----------------------------------------------------------------------------

auto Foam::scene(const simulation_foam_scene& stated, double frame) const -> std::expected<Scene, Failure> {
    constexpr auto remembered = (effect_water_foam_gone + 1) / effect_water_foam_half_life;
    const auto& foam = stated.foam;
    return Plan::accepted({.foam = foam, .before = {}, .bands = {}, .side = side_, .time = 0.0, .interval = static_cast<float>(frame)}, {}).transform([&] {
        const std::shared_ptr<const Track<Ocean>> ocean = stated.ocean->held.track;
        return Scene{.foam = foam, .ocean = ocean, .needs = {.followed = {ocean}, .memory = static_cast<std::int64_t>(std::ceil(remembered * double{foam.half_life} / frame))}};
    });
}

auto Foam::stepped(Step& step, const Scene& scene, const State& before) const -> std::expected<State, Failure> {
    const auto sea = step.state(*scene.ocean).transform([](const Ocean::State& held) static { return held; }).value_or(Ocean::State{});
    const simulation_foam_frame frame{.foam = scene.foam, .before = before.window, .bands = sea.bands, .side = side_, .time = step.moment.end(), .interval = static_cast<float>(step.moment.interval)};
    std::array<Bound, simulation_foam_role_waves + 1U> resources{};
    resources[simulation_foam_role_waves].resource = sea.waves;
    State next{.frames = before.frames, .window = simulation_foam_window(&frame.foam, &frame.bands, frame.side, frame.time)};
    return step.run(Plan::operation(frame, resources, 0U, &next.frames)).transform([&](const std::shared_ptr<const Lease>& lease) {
        next.leases = {lease};
        return std::move(next);
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_ocean_create(simulation_world* world, const simulation_ocean_sea* sea, uint32_t side, simulation_ocean** ocean, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return created(*world, Ocean{side}, *sea, ocean); });
}

auto simulation_ocean_edit(simulation_ocean* ocean, const simulation_ocean_sea* sea, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return ocean->held.edit(*sea); });
}

auto simulation_ocean_planes_read(const simulation_ocean* ocean, const simulation_frame* frame, simulation_ocean_planes* planes, void** error) noexcept -> scheduling_status {
    return reported(error, [&] {
        return ocean->held.state(*frame).transform([&](const Ocean::State& state) { *planes = {.waves = state.waves, .motion = state.motion, .bands = state.bands, .time = frame->held->time()}; });
    });
}

auto simulation_ocean_destroy(simulation_ocean* _Nullable ocean) noexcept -> void { std::default_delete<simulation_ocean>{}(ocean); }

auto simulation_foams_create(simulation_world* world, const simulation_foam_scene* scene, uint32_t side, simulation_foams** foams, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return created(*world, Foam{side}, *scene, foams); });
}

auto simulation_foams_edit(simulation_foams* foams, const simulation_foam_scene* scene, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return foams->held.edit(*scene); });
}

auto simulation_foams_planes_read(const simulation_foams* foams, const simulation_frame* frame, simulation_foam_planes* planes, void** error) noexcept -> scheduling_status {
    return reported(error, [&] {
        return foams->held.state(*frame).transform(
            [&](const Foam::State& state) { *planes = {.age = static_cast<id<MTLTexture>>(state.frames.resource(simulation_foam_role_age)), .window = state.window}; });
    });
}

auto simulation_foams_destroy(simulation_foams* _Nullable foams) noexcept -> void { std::default_delete<simulation_foams>{}(foams); }
