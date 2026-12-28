#include "gradients.hxx"

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <utility>
#include <vector>

#include "gradients.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/kernel.h"
#include "multigrid.hxx"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::halved;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_poisson_problem& problem, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_poisson_role_result};
    const Potential asked{
        .problem = problem,
        .extent = {request.width, request.height},
        .source = plan.supplied(imaging_poisson_role_source),
        .slopes = plan.supplied(imaging_poisson_role_slopes),
        .guide = plan.supplied(imaging_poisson_role_guide),
        .mask = plan.supplied(imaging_poisson_role_mask),
        .held = plan.supplied(imaging_poisson_role_held),
        .joints = plan.supplied(imaging_poisson_role_joints)
    };
    return asked.accepted().transform([&] {
        asked.solved(plan, as_role(imaging_poisson_role_result, plan.picture(scheduling_format_any)));
        return std::move(plan);
    });
}

}

// --- [REFUSALS]

auto Potential::accepted() const -> std::expected<void, scheduling_refusal> {
    return every(within("width", extent[0], 1U, +shading_grid_longest_side),
        within("height", extent[1], 1U, +shading_grid_longest_side),
        within_limits(problem),
        within("across", problem.across, +imaging_poisson_edge_closed, +imaging_poisson_edge_joined),
        within("down", problem.down, +imaging_poisson_edge_closed, +imaging_poisson_edge_joined),
        within("cycles", problem.cycles, rises() ? 0U : 1U, +imaging_poisson_cycles));
}

// --- [PASSES]

auto Potential::rises() const -> bool {
    return slopes != Resource::none && std::ranges::all_of(std::array{source, guide, mask, held}, [](Resource beside) static { return beside == Resource::none; });
}

auto Potential::stated(std::uint32_t channel) const -> Record { return Record{imaging_poisson_channel{.problem = problem, .width = extent[0], .height = extent[1], .channel = channel}}; }

auto Potential::solved(Plan& plan, const scheduling_resource& result) const -> Resource { return problem.cycles > 0U ? settled(plan, result) : raised(plan, result); }

auto Potential::raised(Plan& plan, const scheduling_resource& result) const -> Resource {
    const auto levels = std::views::indices(static_cast<std::uint32_t>(std::bit_width(std::max(extent[0], extent[1]) - 1U)) + 1U);
    const auto leveled = [&](scheduling_format format, std::uint32_t level) { return halved(plane(format, extent[0], extent[1]), level); };
    const auto climbs = std::ranges::fold_left(levels, std::vector<Resource>{}, [&](std::vector<Resource> made, std::uint32_t level) {
        const auto finer = made.empty() ? Resource::none : made.back();
        made.push_back(plan.run(
            {.function = "imaging_poisson_rises"}, leveled(scheduling_format_rg32_float, level), {.resources = {finer == Resource::none ? slopes : Resource::none, finer}, .records = {stated(0U)}}));
        return made;
    });
    return std::ranges::fold_left(levels | std::views::reverse, Resource::none, [&](Resource coarse, std::uint32_t level) {
        return plan.run({.function = "imaging_poisson_raised"}, level == 0U ? result : leveled(scheduling_format_r32_float, level), {.resources = {climbs[level], coarse}});
    });
}

auto Potential::settled(Plan& plan, const scheduling_resource& result) const -> Resource {
    const std::array cells{coarsenable(extent[0]), coarsenable(extent[1]), 1U};
    const std::array edges{problem.across, problem.down};
    const std::array joins{edges[0] == imaging_poisson_edge_joined, edges[1] == imaging_poisson_edge_joined};
    const std::array filled{cells[0] != extent[0], cells[1] != extent[1]};
    const bool cut = mask != Resource::none || joints != Resource::none;
    const bool drained = mask != Resource::none || problem.screening > 0.0F || std::ranges::contains(edges, imaging_poisson_edge_open);
    const auto made = [&](bool holds, scheduling_format format) { return holds ? plan.scratch(plane(format, cells[0], cells[1])) : Resource::none; };
    const multigrid_box box{
        .size = {.x = static_cast<float>(cells[0]) * problem.pitch.x, .y = static_cast<float>(cells[1]) * problem.pitch.y, .z = problem.pitch.x},
        .joined = (joins[0] ? 1U : 0U) | (joins[1] ? 2U : 0U),
        .open = 0U
    };

    // --- [PREPARATION]

    const auto start = rises() ? raised(plan, plane(scheduling_format_r32_float, extent[0], extent[1])) : Resource::none;
    const auto wanted = made(true, scheduling_format_r32_float);
    const Multigrid::Level finest{
        .cells = cells, .kind = scheduling_resource_kind_plane, .faces = made(cut || filled[0] || filled[1], scheduling_format_rgba16_float), .drains = made(drained, scheduling_format_r32_float)
    };
    std::array<Resource, 4> channels{};
    std::ranges::generate(channels | std::views::take(problem.channels), [&] { return made(true, scheduling_format_r32_float); });
    const auto prepare = [&](std::uint32_t channel) {
        plan.update({.function = "imaging_poisson_prepare", .grid = {cells[0], cells[1], 1U}, .cut = scheduling_axis_flags_all},
            std::array{wanted, finest.faces, finest.drains, channels.at(channel)},
            {.resources = {source, slopes, guide, mask, held, joints, start}, .records = {stated(channel)}},
            scheduling_access_written);
    };
    prepare(0U);
    const Multigrid grid{plan, box, finest};

    // --- [CYCLES]

    const bool steers = cut || (joins[0] && filled[0]) || (joins[1] && filled[1]);
    const auto solve = [&](std::uint32_t channel) {
        const Multigrid::Equation equation{.solution = channels.at(channel), .source = wanted};
        steers ? grid.steer(plan, equation, problem.cycles) : grid.solve(plan, equation, problem.cycles);
    };
    solve(0U);
    std::ranges::for_each(std::views::iota(1U, problem.channels), [&](std::uint32_t channel) {
        prepare(channel);
        solve(channel);
    });
    return plan.run({.function = "imaging_poisson_compose"}, result, {.resources = {channels[0], channels[1], channels[2], channels[3], mask, held, start}, .records = {stated(0U)}});
}

// --- [INTERFACE]

extern "C" auto imaging_poisson_plan(const imaging_poisson_problem* problem, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*problem, *request); }, storage, size, refusal);
}

}
