#include "poisson.hxx"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <ranges>
#include <span>

#include "graphics/imaging/potentials/multigrid.hxx"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/numerics/fourier.h"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/domain.hxx"
#include "graphics/simulation/grids.h"

namespace graphics::simulation {

namespace {

using scheduling::constant;
using scheduling::Plan;
using scheduling::Record;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto lines_of(const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells) {
    const auto length = [](std::uint32_t count, simulation_side lower, simulation_side upper) static { return count > 1U ? count * (lower == upper ? 1U : 2U) : 0U; };
    return std::views::zip_transform(length, cells, domain.lower, domain.upper);
}

}

auto box_of(const simulation_domain& domain, simulation_side edge) -> multigrid_box {
    const auto sides = [](std::span<const simulation_side, 3U> ends, simulation_side kind) static {
        return std::ranges::fold_left(std::views::indices(ends.size()), 0U, [&](std::uint32_t mask, std::size_t axis) { return mask | (ends[axis] == kind ? 1U << axis : 0U); });
    };
    return {
        .size = domain.size,
        .joined = sides(domain.lower, simulation_side_periodic) & sides(domain.upper, simulation_side_periodic),
        .open = sides(domain.lower, edge) | sides(domain.upper, edge) << std::size(domain.lower)
    };
}

auto longest_line(const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells) -> std::uint32_t { return std::ranges::max(lines_of(domain, cells)); }

auto solve_spectrally(Plan& plan, const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells, const imaging::Multigrid::Equation& equation) -> void {
    constexpr auto bundle = 4U;
    const auto lines = lines_of(domain, cells);
    auto axes = std::views::indices(static_cast<std::uint32_t>(lines.size())) | std::views::filter([&](std::uint32_t axis) { return lines[axis] > 0U; });
    const auto middle = std::ranges::distance(axes) - 1;
    const auto place = [&](auto leg) { return leg % 2 == 0 ? equation.source : equation.solution; };
    std::ranges::for_each(std::views::enumerate(std::views::concat(axes, axes | std::views::reverse | std::views::drop(1))), [&](const auto& entry) {
        const auto& [leg, axis] = entry;
        const auto rows = (cells[axis == 0U ? 1U : 0U] + bundle - 1U) / bundle * cells[axis == 2U ? 1U : 2U];
        const Fourier_grid grid{.length = lines[axis], .rows = rows, .samples = shading_fourier_longest};
        grid.transform(plan,
            "simulation_pressure_transform",
            place(leg + 1),
            place(leg),
            {.records = {Record{domain}},
                .constants = {
                    constant(simulation_pressure_axis, axis),
                    constant(simulation_pressure_cells, cells[axis]),
                    constant(simulation_pressure_forward, leg <= middle ? 1U : 0U),
                    constant(simulation_pressure_inverse, leg >= middle ? 1U : 0U)
                }});
    });
}

}
