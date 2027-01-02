#include "ocean.h"

#include <algorithm>
#include <array>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <utility>
#include <variant>
#include <vector>

#import <Metal/Metal.h>

#include "data/outcomes/overloaded.hxx"
#include "data/parameters/parameter.h"
#include "graphics/effects/water/surface.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/plan.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/scheduling/queue.hxx"
#include "graphics/shading/fields/pictures.h"
#include "graphics/simulation/bodies.hxx"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/domain.hxx"
#include "graphics/simulation/fields.hxx"
#include "graphics/simulation/world.h"
#include "graphics/simulation/world.hxx"

#include "liquid.h"
#include "liquid.hxx"
#include "shallow_water.h"

using graphics::scheduling::reported;
using graphics::simulation::created;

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
        std::array<scheduling::Bound, simulation_ocean_role_spectrum + 1U> resources{};
        return step.run(operation_of<simulation_ocean_plan>(frame, resources, scheduling::role_mask(simulation_ocean_role_waves, simulation_ocean_role_motion))).transform([&](Results made) {
            return State{.made = std::move(made), .bands = scene.bands};
        });
    }
};

struct Liquid : Grid_problem<&simulation_liquid_scene::sources> {
    static constexpr std::pair surface{simulation_foam_role_liquid, simulation_liquid_role_grid};
    static constexpr std::array walls{simulation_liquid_role_openness, simulation_liquid_role_velocity};

    static auto given(const simulation_liquid_scene& scene) -> std::array<Given, 1> { return {{{.texture = scene.sea, .member = "sea", .role = simulation_liquid_role_sea}}}; }

    static auto pictures(const simulation_liquid_step& step) -> std::vector<field_picture_slot> { return pictures_in(liquid_sources(step).value_or(Rows{})); }

    static auto record(const simulation_liquid_scene& scene, const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells, Field_moment moment) -> simulation_liquid_step {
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

    static auto quantities(double) -> std::array<Quantity, simulation_liquid_quantity_temperature + 1U> {
        return {{
            {.role = simulation_liquid_role_grid, .unit = parameter_unit_meter_per_second, .lanes = 3U},
            {.role = simulation_liquid_role_grid, .first = 3U},
            {.role = simulation_liquid_role_distance, .unit = parameter_unit_meter},
            {.role = simulation_liquid_role_dye, .lanes = 3U},
            {.role = simulation_liquid_role_dye, .unit = parameter_unit_kelvin, .first = 3U},
        }};
    }
};

struct Shallows : Grid_problem<> {
    static constexpr std::pair surface{simulation_foam_role_shallow, simulation_shallow_role_state};
    static constexpr std::array walls{simulation_shallow_role_openness, simulation_shallow_role_velocity};
    static constexpr bool keeps_raised = true;

    static auto given(const simulation_shallow_scene& scene) -> std::array<Given, 5> {
        return {{
            {.texture = scene.bed, .member = "bed", .role = simulation_shallow_role_bed},
            {.texture = scene.raised, .member = "raised", .role = simulation_shallow_role_raised, .starts = true},
            {.texture = scene.inflow, .member = "inflow", .role = simulation_shallow_role_inflow},
            {.texture = scene.pressure, .member = "pressure", .role = simulation_shallow_role_pressure},
            {.texture = scene.sea, .member = "sea", .role = simulation_shallow_role_sea},
        }};
    }

    static auto record(const simulation_shallow_scene& scene, const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells, Field_moment moment) -> simulation_shallow_step {
        return {.domain = domain, .cells = {cells[0], cells[1], cells[2]}, .water = scene.water, .interval = static_cast<float>(moment.interval)};
    }

    static auto quantities(double) -> std::array<Quantity, simulation_shallow_quantity_openness + 1U> {
        return {{
            {.role = simulation_shallow_role_state, .unit = parameter_unit_meter},
            {.role = simulation_shallow_role_state, .unit = parameter_unit_meter_per_second, .first = 1U, .lanes = 2U},
            {.role = simulation_shallow_role_state, .unit = parameter_unit_meter, .first = 3U},
            {.role = simulation_shallow_role_openness, .first = 3U},
        }};
    }
};

}

}

SIMULATION_GRID(liquid, liquid, Liquid, simulation_liquid_scene, simulation_liquid_quantity)

SIMULATION_GRID(shallow, water, Shallows, simulation_shallow_scene, simulation_shallow_quantity)

extern "C" struct simulation_ocean {
    graphics::simulation::Handle<graphics::simulation::Ocean> held;
};

namespace graphics::simulation {

namespace {

struct Foam {
    struct Scene {
        simulation_foam foam;
        std::variant<decltype(simulation_ocean::held.track), decltype(simulation_liquid::held.track), decltype(simulation_shallow::held.track)> water;
        Needs needs;
    };

    struct State {
        Results made{};
        effect_water_window window{};
    };

    std::uint32_t side;

    auto scene(const simulation_foam_scene& stated, double frame) const -> std::expected<Scene, scheduling::Failure> {
        const simulation_foam_frame first{.foam = stated.foam, .before = {}, .bands = {}, .side = side, .interval = static_cast<float>(frame), .time = 0.0};
        return scheduling::valid({{.holds = std::ranges::count(std::array{stated.ocean != nullptr, stated.liquid != nullptr, stated.shallow != nullptr}, true) == 1,
                                     .reason = "names one sea, sheet or liquid",
                                     .control = "water"}})
            .and_then([&] { return memory_of(operation_of<simulation_foam_plan>(first)); })
            .transform([&](std::optional<std::int64_t> memory) {
                const auto following = [&](const auto& source) { return Scene{.foam = stated.foam, .water = source.held.track, .needs = {.followed = {source.held.track}, .memory = memory}}; };
                return stated.shallow != nullptr ? following(*stated.shallow) : stated.liquid != nullptr ? following(*stated.liquid) : following(*stated.ocean);
            });
    }

    auto stepped(Step& step, const Scene& scene, const State& before) const -> std::expected<State, scheduling::Failure> {
        simulation_foam_frame frame{.foam = scene.foam, .before = before.window, .side = side, .interval = static_cast<float>(step.moment.interval), .time = step.moment.end()};
        std::array<scheduling::Bound, simulation_foam_role_contacts + 1U> resources{};
        const data::outcomes::Overloaded surface{
            [&](const Ocean&, const Ocean::State& state) {
                frame.bands = state.bands;
                resources[simulation_foam_role_waves].resource = state.made.at(simulation_ocean_role_waves);
                resources[simulation_foam_role_motion].resource = state.made.at(simulation_ocean_role_motion);
            },
            [&](const auto& solver, const auto& state) {
                const auto [input, output] = decltype(state.problem)::surface;
                frame.domain = solver.domain();
                resources[input].resource = state.grid.at(output);
            }
        };
        scene.water.visit([&](const auto& track) { std::ranges::for_each(step.state(*track), [&](const auto& state) { surface(track->solver(), state); }); });
        const auto wanted = scene.foam.capacity > 0U ? scheduling::role_mask(simulation_foam_role_age, simulation_foam_role_contacts) : 0U;
        return step.run(operation_of<simulation_foam_plan>(frame, resources, wanted), before.made.frames).transform([&](Results made) {
            return State{.made = std::move(made), .window = simulation_foam_window(&frame.foam, &frame.bands, side, frame.time)};
        });
    }
};

}

}

extern "C" struct simulation_foams {
    graphics::simulation::Handle<graphics::simulation::Foam> held;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OCEAN]

auto simulation_ocean_create(simulation_world* world, const simulation_ocean_sea* sea, uint32_t side, simulation_ocean** ocean, void** error) noexcept -> scheduling_status {
    return created(*world, *sea, ocean, error, side);
}

auto simulation_ocean_edit(simulation_ocean* ocean, const simulation_ocean_sea* sea, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return ocean->held.edit(*sea); });
}

auto simulation_ocean_planes_read(const simulation_ocean* ocean, const simulation_frame* frame, simulation_ocean_planes* planes, void** error) noexcept -> scheduling_status {
    return reported(error, [&] {
        return ocean->held.state(*frame).transform([&](const graphics::simulation::Ocean::State& state) {
            *planes = {.waves = state.made.at(simulation_ocean_role_waves), .motion = state.made.at(simulation_ocean_role_motion), .bands = state.bands, .time = frame->held->seconds};
        });
    });
}

auto simulation_ocean_destroy(simulation_ocean* _Nullable ocean) noexcept -> void { std::default_delete<simulation_ocean>{}(ocean); }

// --- [FOAM]

auto simulation_foams_create(simulation_world* world, const simulation_foam_scene* scene, uint32_t side, simulation_foams** foams, void** error) noexcept -> scheduling_status {
    return created(*world, *scene, foams, error, side);
}

auto simulation_foams_edit(simulation_foams* foams, const simulation_foam_scene* scene, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return foams->held.edit(*scene); });
}

auto simulation_foams_planes_read(const simulation_foams* foams, const simulation_frame* frame, simulation_foam_planes* planes, void** error) noexcept -> scheduling_status {
    return reported(error, [&] {
        return foams->held.state(*frame).transform([&](const graphics::simulation::Foam::State& state) {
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
