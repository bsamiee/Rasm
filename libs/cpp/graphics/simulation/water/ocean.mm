#include "ocean.h"

#include <array>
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
        id<MTLTexture> _Nullable waves{};
        id<MTLTexture> _Nullable motion{};
        effect_water_bands bands{};
        std::vector<std::shared_ptr<const Lease>> leases{};
    };

    explicit Ocean(std::uint32_t side)
        : side_{side} {}

    auto scene(const simulation_ocean_sea& sea) const -> std::expected<Scene, scheduling::Failure>;

    auto blank(Step&, const Scene&) const -> std::expected<State, scheduling::Failure> { return State{}; }

    auto stepped(Step& step, const Scene& scene, const State& before) const -> std::expected<State, scheduling::Failure>;

    auto joined(const Scene&, const Scene& next) const -> Scene { return next; }

private:
    struct Plan : Planner<simulation_ocean_frame, simulation_ocean_plan> {};

    std::uint32_t side_;
};

}

struct simulation_ocean {
    graphics::simulation::Handle<graphics::simulation::Ocean> held;
};

namespace {

using graphics::scheduling::Bound;
using graphics::scheduling::Failure;
using graphics::scheduling::reported;
using graphics::simulation::Ocean;

}

namespace graphics::simulation {

// --- [SCENE] ---------------------------------------------------------------------------

auto Ocean::scene(const simulation_ocean_sea& sea) const -> std::expected<Scene, Failure> {
    return Plan::accepted({.sea = sea, .bands = {}, .side = side_, .time = 0.0}, {}).transform([&] { return Scene{.sea = sea, .bands = simulation_ocean_bands(&sea, side_)}; });
}

// --- [STEPS] ---------------------------------------------------------------------------

auto Ocean::stepped(Step& step, const Scene& scene, const State&) const -> std::expected<State, Failure> {
    constexpr auto wanted = std::uint64_t{1} << simulation_ocean_role_waves | std::uint64_t{1} << simulation_ocean_role_motion;
    Fresh fresh{step.pool};
    const simulation_ocean_frame frame{.sea = scene.sea, .bands = scene.bands, .side = side_, .time = step.moment.end()};
    std::array<Bound, simulation_ocean_role_spectrum + 1U> resources{};
    return step.run(Plan::operation(frame, resources, wanted), fresh).and_then([&] { return fresh.lease(); }).transform([&](const std::shared_ptr<const Lease>& lease) {
        return State{
            .waves = static_cast<id<MTLTexture>>(resources[simulation_ocean_role_waves].resource),
            .motion = static_cast<id<MTLTexture>>(resources[simulation_ocean_role_motion].resource),
            .bands = scene.bands,
            .leases = {lease}
        };
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_ocean_create(simulation_world* world, const simulation_ocean_sea* sea, uint32_t side, simulation_ocean** ocean, void** error) noexcept -> scheduling_status {
    return reported(error, [&] {
        Ocean solver{side};
        return solver.scene(*sea).transform([&](Ocean::Scene first) { *ocean = new simulation_ocean{.held = {world->held, std::move(solver), std::move(first)}}; });
    });
}

auto simulation_ocean_edit(simulation_ocean* ocean, const simulation_ocean_sea* sea, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return ocean->held.track->solver().scene(*sea).transform([&](Ocean::Scene next) { ocean->held.edit(std::move(next)); }); });
}

auto simulation_ocean_planes_read(const simulation_ocean* ocean, const simulation_frame* frame, simulation_ocean_planes* planes, void** error) noexcept -> scheduling_status {
    return reported(error, [&] {
        return ocean->held.state(*frame).transform([&](const Ocean::State& state) { *planes = {.waves = state.waves, .motion = state.motion, .bands = state.bands, .time = frame->held->time()}; });
    });
}

auto simulation_ocean_destroy(simulation_ocean* _Nullable ocean) noexcept -> void { std::default_delete<simulation_ocean>{}(ocean); }
