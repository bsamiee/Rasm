#include "gradients.h"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <ranges>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/kernel.h"
#include "graphics/simulation/domain.h"
#include "poisson.hpp"

namespace graphics::simulation {

namespace {

using scheduling::as_role;
using scheduling::buffer;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto padded(std::uint32_t length) -> std::uint32_t {
    constexpr auto coarsest = std::uint32_t{pressure_most_sweeps} / 2U;
    const auto level = *std::ranges::find_if(std::views::iota(0U), [&](std::uint32_t at) { return ((length - 1U) >> at) + 1U < coarsest; });
    const auto cells = ((length - 1U) >> level) + 1U;
    return (cells + cells % 2U) << level;
}

auto checked(const simulation_potential_problem& problem, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const bool repeats = problem.edge == simulation_side_periodic;
    const auto side = [&](scheduling::Control_name name, std::uint32_t length) {
        return within(name, length, 1U, +grid_longest_side).and_then([&] { return within(name, length, repeats ? padded(length) : 1U, +grid_longest_side); });
    };
    return every(within("pitch", problem.pitch, least_normal, greatest_finite),
        within("screening", problem.screening, 0.0, greatest_finite),
        within("edge", problem.edge, +simulation_side_closed, +simulation_side_periodic),
        within("channels", problem.channels, 1U, 4U),
        within("cycles", problem.cycles, 1U, +simulation_most_cycles),
        side("width", request.width),
        side("height", request.height));
}

auto planned(const simulation_potential_problem& problem, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return checked(problem, request).transform([&] {
        Plan plan{request, simulation_potential_role_result};
        const auto source = plan.supplied(simulation_potential_role_source);
        const auto slopes = plan.supplied(simulation_potential_role_slopes);
        const auto guide = plan.supplied(simulation_potential_role_guide);
        const auto mask = plan.supplied(simulation_potential_role_mask);
        const auto held = plan.supplied(simulation_potential_role_held);

        const std::array cells{padded(request.width), padded(request.height), 1U};
        const auto side = problem.edge == simulation_side_periodic ? simulation_side_periodic : simulation_side_closed;
        const simulation_domain domain{
            .size = {static_cast<float>(cells[0]) * problem.pitch, static_cast<float>(cells[1]) * problem.pitch, problem.pitch},
            .lower = {side, side, simulation_side_closed},
            .upper = {side, side, simulation_side_closed}
        };
        const auto made = [&](scheduling_format format) { return plan.scratch(grid_of(format, cells, scheduling_resource_kind_plane)); };
        const auto run = [&](const char* function, std::vector<Resource> targets, scheduling::Reads reads, scheduling_access access = scheduling_access_updated) {
            plan.update({.function = function, .grid = {cells[0], cells[1], 1U}, .cut = scheduling_axis_flags_all}, targets, reads, access);
        };

        // --- [PREPARATION]

        const auto wanted = made(scheduling_format_r32_float);
        const Level finest{.cells = cells, .kind = scheduling_resource_kind_plane, .faces = made(scheduling_format_rgba16_float), .drains = made(scheduling_format_r32_float)};
        std::array<Resource, 4> channels{};
        std::ranges::generate(channels | std::views::take(problem.channels), [&] { return made(scheduling_format_r32_float); });
        const auto stated = [&](std::uint32_t channel) { return Record{simulation_potential_channel{.problem = problem, .width = request.width, .height = request.height, .channel = channel}}; };
        const auto prepare = [&](std::uint32_t channel) {
            run("simulation_potential_prepare",
                {wanted, finest.faces, finest.drains, channels[channel]},
                {.resources = {source, slopes, guide, mask, held}, .records = {stated(channel)}},
                scheduling_access_written);
        };
        prepare(0U);
        const Multigrid grid{plan, domain, finest};

        // --- [CYCLES]

        const auto cycled = [&](Resource solution) {
            std::ranges::for_each(std::views::indices(problem.cycles), [&](std::uint32_t) { grid.cycle(plan, {.pressure = solution, .source = wanted}, true); });
        };
        const auto steered = [&](Resource solution) {
            const auto way = made(scheduling_format_r32_float);
            const auto curved = made(scheduling_format_r32_float);
            std::vector<Resource> sums(problem.cycles);
            std::ranges::generate(sums, [&] { return plan.scratch(buffer(pressure_sums * sizeof(float), true)); });
            const auto advance = [&](std::uint32_t turn) {
                run("simulation_pressure_measure", {curved, sums[turn]}, {.resources = {way, wanted, finest.faces, finest.drains}, .records = {Record{domain}}}, scheduling_access_written);
                run("simulation_pressure_advance", {solution, wanted}, {.resources = {way, curved, sums[turn]}});
            };
            const auto turned = [&](std::uint32_t turn) {
                const auto change = made(scheduling_format_r32_float);
                const auto aligned = plan.scratch(buffer(sizeof(float), true));
                grid.cycle(plan, {.pressure = change, .source = wanted}, false);
                run("simulation_pressure_align", {aligned}, {.resources = {change, curved}});
                run("simulation_pressure_search", {way}, {.resources = {change, aligned, sums[turn - 1U]}});
                advance(turn);
            };
            grid.cycle(plan, {.pressure = way, .source = wanted}, false);
            advance(0U);
            std::ranges::for_each(std::views::iota(1U, problem.cycles), turned);
        };
        const auto solve = [&](std::uint32_t channel) { mask == Resource::none ? cycled(channels[channel]) : steered(channels[channel]); };
        solve(0U);
        std::ranges::for_each(std::views::iota(1U, problem.channels), [&](std::uint32_t channel) {
            prepare(channel);
            solve(channel);
        });
        plan.output({.function = "simulation_potential_compose"},
            as_role(simulation_potential_role_result, plan.picture(scheduling_format_any)),
            {.resources = {channels[0], channels[1], channels[2], channels[3], mask, held}, .records = {stated(0U)}});
        return plan;
    });
}

}

extern "C" auto simulation_potential_plan(const simulation_potential_problem* problem, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return planned(*problem, *request); }, storage, size, refusal);
}

}
