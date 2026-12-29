#include "liquid.hxx"

#include <algorithm>
#include <array>
#include <cstddef>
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
        const auto next =
            std::array{plan.scratch(buffer(std::uint64_t{frame.count} * sizeof(simulation_particle))), plan.scratch(buffer(std::uint64_t{frame.count} * sizeof(simulation_liquid_affine)))};
        plan.update(
            over("simulation_liquid_fill"), next, {.resources = {held.points, held.affine, sorted.sorted, sorted.starts, sums, source, colors}, .records = {Record{frame}}}, scheduling_access_written);
        return {.points = next[0], .affine = next[1]};
    }

    auto project(Resource grid) const -> Resource {
        const auto faces = plan.scratch(volume);
        const auto drains = plan.scratch(volume);
        const Multigrid::Equation equation{.solution = plan.scratch(volume), .source = plan.scratch(volume)};
        run(plan, "simulation_liquid_pressure", cells, {faces, drains, equation.source}, {.resources = {grid, walls, moving, container}, .records = {Record{frame}}});
        const Multigrid system{plan, box_of(frame.domain), {.cells = cells, .kind = scheduling_resource_kind_volume, .faces = faces, .drains = drains, .format = scheduling_format_rgba32_float}};
        system.solve(plan, equation, frame.cycles);
        return equation.solution;
    }

    auto advance(Parcels before, Parcels next) const -> Parcels {
        const auto fed = source != Resource::none ? fill(before) : before;
        const auto sorted = order(fed.points);
        const auto grid = plan.scratch(volume);
        const auto dye = plan.scratch(volume);
        const Record record{frame};
        run(plan, "simulation_liquid_gather", cells, {grid, dye}, {.resources = {fed.points, fed.affine, sorted.sorted, sorted.starts}, .records = {record}});
        const auto potential = project(grid);
        const auto projected = plan.scratch(volume);
        const auto shift = plan.scratch(volume);
        run(plan, "simulation_liquid_project", cells, {projected, shift}, {.resources = {grid, potential, walls, moving, container, sea}, .records = {record}});
        plan.update(over("simulation_liquid_carry"),
            std::array{next.points, next.affine},
            {.resources = {fed.points, fed.affine, sorted.sorted, projected, shift, dye, walls, moving, container}, .records = {record}},
            scheduling_access_written);
        return next;
    }

    auto evolve() const -> Parcels {
        const auto particles = buffer(std::uint64_t{frame.count} * sizeof(simulation_particle));
        const auto affine = buffer(std::uint64_t{frame.count} * sizeof(simulation_liquid_affine));
        const auto points = plan.kept(simulation_liquid_role_particles, as_role(simulation_liquid_role_particles, particles));
        const auto motion = plan.kept(simulation_liquid_role_affine, as_role(simulation_liquid_role_affine, affine));
        const auto blank = [&] {
            const auto start = std::array{plan.scratch(particles), plan.scratch(affine)};
            plan.update(over("simulation_liquid_seed"), start, {.records = {Record{frame}}}, scheduling_access_written);
            return Parcels{.points = start[0], .affine = start[1]};
        };
        const bool begins = points.previous == Resource::none || motion.previous == Resource::none;
        const auto first = begins ? blank() : Parcels{.points = points.previous, .affine = motion.previous};
        const auto count = frame.interval > 0.0F ? frame.substeps : 1U;
        return std::ranges::fold_left(std::views::indices(count), first, [&](Parcels previous, std::uint32_t index) {
            return advance(previous, index + 1U == count ? Parcels{.points = points.next, .affine = motion.next} : Parcels{.points = plan.scratch(particles), .affine = plan.scratch(affine)});
        });
    }

    auto show(Parcels held) const -> void {
        const auto sorted = order(held.points);
        const auto grid = plan.result(simulation_liquid_role_grid, volume);
        const auto dye = plan.result(simulation_liquid_role_dye, volume);
        const Record record{frame};
        const auto outputs = std::array{grid, dye};
        plan.add({.function = "simulation_liquid_gather", .grid = {cells[0], cells[1], cells[2]}, .cut = scheduling_axis_flags_all},
            {scheduling::texture(0U, outputs[0], scheduling_access_written),
                scheduling::texture(1U, outputs[1], scheduling_access_written),
                scheduling::storage(0U, held.points),
                scheduling::storage(1U, held.affine),
                scheduling::storage(2U, sorted.sorted),
                scheduling::storage(3U, sorted.starts)},
            {.records = {record}});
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
                const auto provided = plan.supplied(simulation_liquid_role_particles, buffer(std::uint64_t{frame.count} * sizeof(simulation_particle)));
                const auto held = provided == Resource::none
                                      ? tank.evolve()
                                      : Parcels{.points = provided, .affine = plan.supplied(simulation_liquid_role_affine, buffer(std::uint64_t{frame.count} * sizeof(simulation_liquid_affine)))};
                constexpr auto draws = fields | scheduling::role_mask(simulation_liquid_role_outline);
                std::ranges::for_each(std::views::repeat(held, (request.wanted & draws) != 0U ? 1 : 0), [&](Parcels parcels) { tank.show(parcels); });
                return plan;
            });
        });
}

}

extern "C" auto simulation_liquid_plan(const simulation_liquid_step* frame, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*frame, *request); }, storage, size, refusal);
}

}
