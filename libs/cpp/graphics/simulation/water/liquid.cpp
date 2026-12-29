#include "liquid.hxx"

#include <algorithm>
#include <array>
#include <cstdint>
#include <expected>
#include <ranges>
#include <utility>

#include "graphics/imaging/potentials/multigrid.hxx"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/ordering.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/lowering.h"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/domain.hxx"
#include "graphics/simulation/fields.h"
#include "graphics/simulation/fields.hxx"
#include "graphics/simulation/fluids/flow.h"
#include "graphics/simulation/fluids/poisson.hxx"
#include "graphics/simulation/particles/state.h"
#include "liquid.h"

namespace graphics::simulation {
namespace {

using imaging::Multigrid;
using scheduling::as_role;
using scheduling::buffer;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

struct Parcels {
    Resource points;
    Resource affine;
};

struct Tank {
    Plan& plan;
    const simulation_liquid_frame& frame;
    std::array<std::uint32_t, 3> cells{std::to_array(frame.cells)};
    std::uint32_t size;
    scheduling_resource volume{grid_of(scheduling_format_rgba32_float, cells)};
    scheduling_resource particles{buffer(std::uint64_t{frame.count} * sizeof(simulation_particle))};
    scheduling_resource affine{buffer(std::uint64_t{frame.count} * sizeof(simulation_liquid_affine))};
    Resource walls{plan.supplied(simulation_liquid_role_openness, grid_of(scheduling_format_any, cells))};
    Resource moving{plan.supplied(simulation_liquid_role_velocity, grid_of(scheduling_format_any, cells))};
    Resource container{plan.supplied(simulation_liquid_role_container)};
    Resource sea;
    Resource source;
    Resource colors;

    Tank(Plan& passes [[clang::lifetimebound]], const simulation_liquid_frame& step [[clang::lifetimebound]], std::uint32_t count, Resource ocean, Resource inflow, Resource dye)
        : plan{passes}, frame{step}, size{count}, sea{ocean}, source{inflow}, colors{dye} {}

    Tank(Tank&&) = delete("the tank records passes into its plan");

    auto over(scheduling::Control_name function) const -> scheduling_pass { return {.function = function.text, .grid = {frame.count, 1U, 1U}, .cut = scheduling_axis_flags_x}; }

    auto blank() const -> Parcels { return {.points = plan.scratch(particles), .affine = plan.scratch(affine)}; }

    auto order(Resource points) const -> scheduling::Indexed {
        const auto pairs = plan.run(over("simulation_liquid_cells"), scheduling::pairs(frame.count), {.resources = {points}, .records = {Record{frame}}});
        return scheduling::indexed(plan, pairs, {.capacity = frame.count, .buckets = size});
    }

    auto fill(Parcels held) const -> Parcels {
        const auto sorted = order(held.points);
        const auto births = plan.run({.function = "simulation_liquid_births", .grid = {cells[0], cells[1], cells[2]}, .cut = scheduling_axis_flags_all},
            scheduling::counts(size),
            {.resources = {sorted.starts, source, walls}, .records = {Record{frame}}});
        const auto sums = scheduling::summed(plan, births, size);
        const auto next = blank();
        plan.update(over("simulation_liquid_fill"),
            std::array{next.points, next.affine},
            {.resources = {held.points, held.affine, sorted.sorted, sorted.starts, sums, source, colors}, .records = {Record{frame}}},
            scheduling_access_written);
        return next;
    }

    auto project(Resource grid) const -> Resource {
        const auto faces = plan.scratch(volume);
        const auto drains = plan.scratch(volume);
        const Multigrid::Equation equation{.solution = plan.scratch(volume), .source = plan.scratch(volume)};
        run(plan, "simulation_liquid_pressure", cells, {faces, drains, equation.source}, {.resources = {grid, walls, moving, container}, .records = {Record{frame}}});
        const Multigrid system{plan, box_of(frame.domain), {.cells = cells, .kind = scheduling_resource_kind_volume, .faces = faces, .drains = drains, .format = scheduling_format_rgba32_float}};
        system.solve(plan, equation, frame.cycles, false);
        return equation.solution;
    }

    auto gather(Parcels held, Resource grid, Resource dye, scheduling::Indexed sorted) const -> void {
        plan.add({.function = "simulation_liquid_gather", .grid = {cells[0], cells[1], cells[2]}, .cut = scheduling_axis_flags_all},
            {scheduling::texture(0U, grid, scheduling_access_written),
                scheduling::texture(1U, dye, scheduling_access_written),
                scheduling::storage(0U, held.points),
                scheduling::storage(1U, held.affine),
                scheduling::storage(2U, sorted.sorted),
                scheduling::storage(3U, sorted.starts)},
            {.records = {Record{frame}}});
    }

    auto advance(Parcels before, Parcels next) const -> void {
        const auto fed = source != Resource::none ? fill(before) : before;
        const auto grid = plan.scratch(volume);
        const auto dye = plan.scratch(volume);
        const auto sorted = order(fed.points);
        gather(fed, grid, dye, sorted);
        const auto potential = project(grid);
        const auto projected = plan.scratch(volume);
        const auto shift = plan.scratch(volume);
        const Record record{frame};
        run(plan, "simulation_liquid_project", cells, {projected, shift}, {.resources = {grid, potential, walls, moving, container, sea}, .records = {record}});
        plan.update(over("simulation_liquid_carry"),
            std::array{next.points, next.affine},
            {.resources = {fed.points, fed.affine, sorted.sorted, projected, shift, dye, walls, moving, container}, .records = {record}},
            scheduling_access_written);
    }

    auto evolved() const -> Parcels {
        const auto points = plan.kept(simulation_liquid_role_particles, as_role(simulation_liquid_role_particles, particles));
        const auto motion = plan.kept(simulation_liquid_role_affine, as_role(simulation_liquid_role_affine, affine));
        const auto seed = [&] {
            const auto start = blank();
            plan.update(over("simulation_liquid_seed"), std::array{start.points, start.affine}, {.records = {Record{frame}}}, scheduling_access_written);
            return start;
        };
        const bool begins = points.previous == Resource::none || motion.previous == Resource::none;
        const auto first = begins ? seed() : Parcels{.points = points.previous, .affine = motion.previous};
        const Parcels last{.points = points.next, .affine = motion.next};
        const auto count = frame.interval > 0.0F ? frame.substeps : 1U;
        evolve(count, first, last, [&] { return blank(); }, [&](Parcels before, Parcels after, std::uint32_t) { advance(before, after); });
        return last;
    }

    auto show(Parcels held) const -> void {
        const auto grid = plan.result(simulation_liquid_role_grid, volume);
        const auto dye = plan.result(simulation_liquid_role_dye, volume);
        const Record record{frame};
        gather(held, grid, dye, order(held.points));
        const auto distance =
            plan.run({.function = "simulation_liquid_distance"}, as_role(simulation_liquid_role_distance, grid_of(scheduling_format_r32_float, cells)), {.resources = {grid}, .records = {record}});
        std::ranges::for_each(std::views::repeat(distance, plan.wants(simulation_liquid_role_outline) ? 1 : 0), [&](Resource field) {
            plan.output({.function = "simulation_liquid_outline"}, as_role(simulation_liquid_role_outline, plan.picture(scheduling_format_r16_float)), {.resources = {field}, .records = {record}});
        });
    }
};

auto planned(const simulation_liquid_step& step, scheduling_request request) -> std::expected<Plan, scheduling_refusal> {
    auto frame = step.frame;
    const auto cells = std::to_array(frame.cells);
    const auto size = std::uint64_t{cells[0]} * cells[1] * cells[2];
    return scheduling::every(
        bounded(frame.domain, cells), scheduling::within_limits(step, step.frame), within("sources", step.sources.count, 0U, +simulation_most_sources), within("cells", size, 1U, UINT32_MAX - 1U))
        .and_then([&] { return liquid_sources(step).transform_error([](const field_lowered& problem) static { return refusal_of("sources", problem); }); })
        .and_then([&](Rows rows) {
            auto pictures = pictures_in(rows);
            constexpr auto first = simulation_liquid_role_openness + 1U;
            return within("sources.fields", pictures.size(), 0U, 64U - first).transform([&] {
                constexpr auto fields = scheduling::role_mask(simulation_liquid_role_grid, simulation_liquid_role_distance, simulation_liquid_role_dye);
                request.wanted = request.wanted == 0U ? fields : request.wanted;
                Plan plan{request, simulation_liquid_role_grid};
                const auto volume = grid_of(scheduling_format_rgba32_float, cells);
                const auto sea = plan.supplied(simulation_liquid_role_sea, grid_of(scheduling_format_any, {cells[0], cells[2], 1U}));
                const auto supply = [&] {
                    const Bound_pictures bound{plan, first, std::move(pictures)};
                    rows.bytes.resize(std::max(rows.bytes.size(), sizeof(simulation_row)));
                    const auto flow = plan.scratch(volume);
                    const auto dye = plan.scratch(volume);
                    run(plan,
                        "simulation_liquid_sources",
                        cells,
                        {flow, dye},
                        {.resources = {sea},
                            .records = {Record{frame}, Record{rows.count}, Record{rows.bytes}},
                            .constants = {scheduling::constant(simulation_constant_followed, rows.follows ? 1U : 0U)},
                            .handles = bound.handles(rows, 2U)});
                    return std::pair{flow, dye};
                };
                const auto [flow, dye] = rows.count > 0U || sea != Resource::none ? supply() : std::pair{Resource::none, Resource::none};
                frame.interval /= static_cast<float>(frame.substeps);
                const Tank tank{plan, frame, static_cast<std::uint32_t>(size), sea, flow, dye};
                const auto provided = plan.supplied(simulation_liquid_role_particles, tank.particles);
                const auto held = provided == Resource::none ? tank.evolved() : Parcels{.points = provided, .affine = plan.supplied(simulation_liquid_role_affine, tank.affine)};
                constexpr auto draws = fields | scheduling::role_mask(simulation_liquid_role_outline);
                std::ranges::for_each(std::views::repeat(held, (request.wanted & draws) != 0U ? 1 : 0), [&](Parcels parcels) { tank.show(parcels); });
                return plan;
            });
        });
}

}

SCHEDULING_PLAN(simulation_liquid, simulation_liquid_step, frame)

}
