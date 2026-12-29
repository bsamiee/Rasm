#include "gradients.hxx"

#include <algorithm>
#include <array>
#include <cstdint>
#include <expected>
#include <ranges>
#include <utility>

#include "gradients.h"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/kernel.h"
#include "multigrid.hxx"

namespace graphics::imaging {

namespace {

using scheduling::every;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto rises(const Potential& asked) -> bool {
    return asked.slopes != Resource::none && std::ranges::all_of(std::array{asked.source, asked.guide, asked.mask, asked.held}, [](Resource beside) static { return beside == Resource::none; });
}

auto stated(const Potential& asked, std::uint32_t channel) -> Record {
    return Record{imaging_poisson_channel{.problem = asked.problem, .width = asked.extent[0], .height = asked.extent[1], .channel = channel}};
}

auto raised(const Potential& asked, Plan& plan, const scheduling_resource& result) -> Resource {
    const auto levels = halvings(plane(scheduling_format_rg32_float, asked.extent[0], asked.extent[1]));
    const auto count = static_cast<std::uint32_t>(levels.size());
    const auto gather = [&](std::uint32_t level, Resource finer) {
        return plan.run({.function = "imaging_poisson_rises"}, levels[level], {.resources = {level == 0U ? asked.slopes : Resource::none, finer}, .records = {stated(asked, 0U)}});
    };
    const auto join = [&](std::uint32_t level, Resource fine, Resource coarse) {
        auto height = levels[level];
        height.format = scheduling_format_r32_float;
        return plan.run({.function = "imaging_poisson_raised"}, level == 0U ? result : height, {.resources = {fine, coarse}});
    };
    return spread_levels(gather(0U, Resource::none), count, count, gather, join).front().joined;
}

auto settled(const Potential& asked, Plan& plan, const scheduling_resource& result) -> Resource {
    const auto& [problem, extent, source, slopes, guide, mask, held, joints] = asked;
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

    const auto start = rises(asked) ? raised(asked, plan, plane(scheduling_format_r32_float, extent[0], extent[1])) : Resource::none;
    const auto wanted = made(true, scheduling_format_r32_float);
    const Multigrid::Level finest{
        .cells = cells, .kind = scheduling_resource_kind_plane, .faces = made(cut || filled[0] || filled[1], scheduling_format_rgba16_float), .drains = made(drained, scheduling_format_r32_float)
    };
    std::array<Resource, 4> channels{};
    std::ranges::generate(channels | std::views::take(problem.channels), [&] { return made(true, scheduling_format_r32_float); });
    const auto prepare = [&](std::uint32_t channel, Resource faces = {}, Resource drains = {}) {
        plan.update({.function = "imaging_poisson_prepare", .grid = {cells[0], cells[1], 1U}, .cut = scheduling_axis_flags_all},
            std::array{wanted, faces, drains},
            {.resources = {source, slopes, guide, mask, held, joints, start}, .records = {stated(asked, channel)}},
            scheduling_access_written);
    };
    prepare(0U, finest.faces, finest.drains);
    const Multigrid grid{plan, box, finest};

    // --- [CYCLES]

    const bool steers = cut || (joins[0] && filled[0]) || (joins[1] && filled[1]);
    const auto solve = [&](std::uint32_t channel) {
        const Multigrid::Equation equation{.solution = channels[channel], .source = wanted};
        steers ? grid.steer(plan, equation, problem.cycles, false) : grid.solve(plan, equation, problem.cycles, false);
    };
    solve(0U);
    std::ranges::for_each(std::views::iota(1U, problem.channels), [&](std::uint32_t channel) {
        prepare(channel);
        solve(channel);
    });
    return plan.run({.function = "imaging_poisson_compose"}, result, {.resources = {channels[0], channels[1], channels[2], channels[3], mask, held, start}, .records = {stated(asked, 0U)}});
}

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
        plan.deliver(imaging_poisson_role_result, asked.solved(plan, plan.picture(scheduling_format_any)));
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
        within("cycles", problem.cycles, rises(*this) ? 0U : 1U, +imaging_poisson_cycles));
}

// --- [PASSES]

auto Potential::solved(Plan& plan, const scheduling_resource& result) const -> Resource { return problem.cycles > 0U ? settled(*this, plan, result) : raised(*this, plan, result); }

// --- [INTERFACE]

SCHEDULING_PLAN(imaging_poisson, imaging_poisson_problem, problem)

}
