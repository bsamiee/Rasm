#include "shallow_water.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>

#include "data/parameters/vectors.h"
#include "graphics/imaging/potentials/multigrid.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/primitives.h"
#include "graphics/simulation/domain.hxx"
#include "ocean.h"

namespace graphics::simulation {

namespace {

using imaging::Multigrid;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [DISPERSION]

auto dispersed(Plan& plan, const simulation_shallow_step& frame, Resource state, Resource openness) -> Resource {
    const auto cells = std::to_array(frame.cells);
    const auto scalar = grid_of(scheduling_format_r32_float, cells);
    const auto faces = plan.scratch(grid_of(scheduling_format_rgba32_float, cells));
    const auto drains = plan.scratch(scalar);
    const Multigrid::Equation split{.solution = plan.scratch(scalar), .source = plan.scratch(scalar)};
    run(plan, "simulation_shallow_split", cells, {faces, drains, split.source}, {.resources = {state, openness}, .records = {Record{frame}}});
    const auto& domain = frame.domain;
    const auto joined = (domain.lower[0] == simulation_side_periodic ? 1U : 0U) | (domain.lower[1] == simulation_side_periodic ? 2U : 0U);
    const Multigrid grid{plan, {.size = domain.size, .joined = joined}, {.cells = cells, .kind = scheduling_resource_kind_volume, .faces = faces, .drains = drains}};
    grid.solve(plan, split, frame.water.cycles > 0U ? frame.water.cycles : 2U);

    const auto spectrum = grid_of(scheduling_format_rgba32_float, cells);
    const auto transform = [&](Resource before, std::uint32_t axis, bool inverse) {
        const auto size = cells[axis];
        const auto rows = cells[1U - axis];
        const auto lanes = std::max(size / simulation_ocean_radix, 1U);
        const auto lines = std::min(rows, std::max(32U / lanes, 1U));
        const auto after = plan.scratch(spectrum);
        plan.add({.function = "simulation_shallow_transform", .grid = {lanes, rows, 1U}, .group = {lanes, lines, 1U}, .cut = scheduling_axis_flags_y},
            {scheduling::texture(0U, after, scheduling_access_written), scheduling::texture(1U, before), scheduling::memory(0U, std::uint64_t{2U} * size * lines * sizeof(packed_float4))},
            {.records = {Record{axis}, Record{inverse ? -1.0F : 1.0F}}});
        return after;
    };
    const auto residual = plan.run({.function = "simulation_shallow_residual"}, spectrum, {.resources = {split.solution, state}});
    const auto waves = transform(transform(residual, 0U, false), 1U, false);
    const auto pressure = plan.run({.function = "simulation_shallow_airy"}, spectrum, {.resources = {waves}, .records = {Record{frame}}});
    return transform(transform(pressure, 1U, true), 0U, true);
}

// --- [PASSES]

auto planned(const simulation_shallow_step& frame, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto cells = std::to_array(frame.cells);
    const auto& water = frame.water;
    const auto pitch = double{narrowest(frame.domain, cells)};
    const auto speed = std::sqrt((double{shading_standard_gravity} + 0.008 * water.tension / (pitch * pitch)) * water.depth);
    const auto steps = std::max(1.0, std::ceil(3.0 * speed * frame.interval / pitch));
    const auto longest = static_cast<std::uint32_t>(water.dispersion > 0.0F ? +simulation_ocean_longest_side : +simulation_most_side);
    const auto spectrum = [&](std::uint32_t length, std::uint32_t axis) { return within("cells", length, 1U, water.dispersion <= 0.0F || halves(length) ? longest : 0U, axis); };
    return scheduling::every(
        bounded(frame.domain, cells), scheduling::within_limits(frame), spectrum(cells[0], 0U), spectrum(cells[1], 1U), within("cells[2]", cells[2], 1U, 1U), within("steps", steps, 1.0, 4096.0))
        .transform([&] {
            Plan plan{request, simulation_shallow_role_state};
            const auto input = [&](simulation_shallow_role role) { return plan.supplied(role, grid_of(scheduling_format_any, cells)); };
            const auto bed = input(simulation_shallow_role_bed);
            const auto raised = input(simulation_shallow_role_raised);
            const auto walls = input(simulation_shallow_role_openness);
            const auto moving = input(simulation_shallow_role_velocity);
            const auto sea = input(simulation_shallow_role_sea);
            const auto pressure = input(simulation_shallow_role_pressure);
            const auto inflow = input(simulation_shallow_role_inflow);
            const auto sheet = grid_of(scheduling_format_rgba32_float, cells);
            const auto state = plan.kept(simulation_shallow_role_state, scheduling::as_role(simulation_shallow_role_state, sheet));
            const bool begin = state.previous == Resource::none || raised != Resource::none;
            const auto start = begin ? plan.run({.function = "simulation_shallow_raise"}, sheet, {.resources = {bed, raised, walls}, .records = {Record{frame}}}) : state.previous;
            auto step = frame;
            step.interval /= static_cast<float>(steps);
            const Record record{step};
            const auto count = static_cast<std::uint32_t>(steps);
            const auto advance = [&](Resource before, std::uint32_t index) {
                const auto waves = water.dispersion > 0.0F && step.interval > 0.0F ? dispersed(plan, step, before, walls) : Resource::none;
                const auto flow = plan.run({.function = "simulation_shallow_flow"}, sheet, {.resources = {before, walls, moving, pressure, waves, sea}, .records = {record}});
                const auto after = index + 1U == count ? state.next : plan.scratch(sheet);
                run(plan, "simulation_shallow_carry", cells, {after}, {.resources = {before, flow, bed, walls, inflow, sea}, .records = {record}});
                return after;
            };
            std::ranges::fold_left(std::views::indices(count), start, advance);
            return plan;
        });
}

}

extern "C" auto simulation_shallow_plan(const simulation_shallow_step* frame, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*frame, *request); }, storage, size, refusal);
}

}
