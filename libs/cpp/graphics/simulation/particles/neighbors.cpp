#include "neighbors.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <span>

#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/ordering.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::simulation {

namespace {

using scheduling::buffer;
using scheduling::Plan;
using scheduling::Record;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto counted(const neighbor_grid& grid) -> std::expected<double, scheduling_refusal> {
    constexpr auto most = std::numeric_limits<std::uint32_t>::max() - 1.0;
    return std::ranges::fold_left(std::views::zip(std::views::iota(1U), std::span{grid.cells}),
        std::expected<double, scheduling_refusal>{1.0},
        [](const std::expected<double, scheduling_refusal>& held, const auto& axis) static {
            const auto& [row, count] = axis;
            return held.and_then([&](double before) { return within("grid.cells", count, 1.0, std::floor(most / before), row).transform([&] { return before * count; }); });
        });
}

auto planned(const simulation_neighbors& neighbors, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto axes = 3U;
    constexpr auto unbounded = double{std::numeric_limits<std::uint32_t>::max()};
    const auto& [grid, capacity] = neighbors;
    return within("capacity", capacity, 1.0, unbounded)
        .and_then([&] { return within("grid.stride", grid.stride, 2.0, unbounded); })
        .and_then([&] { return within("grid.reach", double{grid.reach}, double{std::numeric_limits<float>::min()}, double{std::numeric_limits<float>::max()}); })
        .and_then([&] { return counted(grid); })
        .transform([&](double cells) {
            Plan plan{request, simulation_neighbors_role_order};
            const scheduling_index index{.capacity = capacity, .buckets = static_cast<std::uint32_t>(cells)};
            const auto count = plan.supplied(simulation_neighbors_role_count, buffer(sizeof(std::uint32_t)));
            const auto points = plan.supplied(simulation_neighbors_role_points, buffer((std::uint64_t{capacity - 1U} * grid.stride + std::min(grid.stride, axes)) * sizeof(float)));
            const auto placed = plan.run(scheduling::grouped(plan, capacity, scheduling_group_threads, count).over({.function = "simulation_neighbors_cells", .cut = scheduling_axis_flags_x}),
                scheduling::pairs(capacity),
                scheduling::counting({.resources = {points}, .records = {Record{grid}}}, capacity, count));
            const auto starts = plan.result(simulation_neighbors_role_starts, scheduling::bounds(index.buckets));
            scheduling::indexed(plan, placed, index, count, starts, plan.result(simulation_neighbors_role_order, scheduling::pairs(capacity)));
            return plan;
        });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_neighbors_plan(const simulation_neighbors* neighbors, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::simulation::planned(*neighbors, *request); }, storage, size, refusal);
}
