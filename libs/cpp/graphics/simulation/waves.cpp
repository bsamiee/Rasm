#include "waves.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <expected>
#include <ranges>

#include "domain.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

namespace graphics::simulation {

namespace {

using scheduling::as_role;
using scheduling::greatest_finite;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;
using scheduling::within_limits;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto stable_crossing = 0.8;
constexpr auto most_steps = 4096.0;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const simulation_wave_step& frame, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto steepness = std::ranges::fold_left(std::views::zip(frame.cells, dimensions(frame.domain)), 0.0, [](double held, const auto& axis) static {
        const auto& [count, size] = axis;
        return held + (count > 1U ? std::pow(count / double{size}, 2.0) : 0.0);
    });
    const auto crossed = double{frame.speed} * std::sqrt(steepness);
    const auto duration = crossed > 0.0 ? std::min(most_steps * stable_crossing / crossed, greatest_finite) : greatest_finite;
    return scheduling::every(bounded(frame.domain, frame.cells), within_limits(frame, frame.speed), within("interval", frame.interval, 0.0, duration)).transform([&] {
        Plan plan{request, simulation_wave_role_surface};
        const auto cells = std::to_array(frame.cells);
        const auto supplied = [&](simulation_wave_role role) { return plan.supplied(role, grid_of(scheduling_format_any, cells)); };
        const auto raised = supplied(simulation_wave_role_raised);
        const auto openness = supplied(simulation_wave_role_openness);
        const auto speeds = supplied(simulation_wave_role_speeds);
        const auto forcing = supplied(simulation_wave_role_forcing);
        const auto motion = grid_of(scheduling_format_rg32_float, cells);
        const auto state = plan.kept(simulation_wave_role_state, as_role(simulation_wave_role_state, motion));

        // --- [START]

        const bool runs_on = raised == Resource::none && state.previous != Resource::none;
        const auto start = runs_on ? state.previous : plan.run({.function = "simulation_wave_raise"}, motion, {.resources = {raised, openness}, .records = {Record{frame}}});

        // --- [STEPS]

        const auto steps = static_cast<std::uint32_t>(std::max(std::ceil(double{frame.interval} * crossed / stable_crossing), 1.0));
        auto divided = frame;
        divided.interval /= static_cast<float>(steps);
        const Record record{divided};
        evolve(
            steps,
            start,
            state.next,
            [&] { return plan.scratch(motion); },
            [&](Resource before, Resource after, std::uint32_t) { run(plan, "simulation_wave_advance", cells, {after}, {.resources = {before, openness, speeds, forcing}, .records = {record}}); });
        plan.output({.function = "simulation_wave_slopes"},
            as_role(simulation_wave_role_surface, grid_of(scheduling_format_rgba16_float, cells)),
            {.resources = {state.next, openness, speeds}, .records = {record}});
        return plan;
    });
}

}

SCHEDULING_PLAN(simulation_waves, simulation_wave_step, frame)

}
