#include "poisson.hxx"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/imaging/potentials/multigrid.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/domain.hxx"

namespace graphics::simulation {

namespace {

using scheduling::constant;
using scheduling::Plan;
using scheduling::Record;

// --- [TYPES] ---------------------------------------------------------------------------

struct Line {
    std::uint32_t axis;
    std::uint32_t length;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto lines_of(const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells) -> std::vector<Line> {
    const std::span lower{domain.lower};
    const std::span upper{domain.upper};
    return std::views::indices(3U) | std::views::filter([&](std::uint32_t axis) { return cells[axis] > 1U; }) | std::views::transform([&](std::uint32_t axis) {
        return Line{.axis = axis, .length = cells[axis] * (lower[axis] == upper[axis] ? 1U : 2U)};
    }) | std::ranges::to<std::vector>();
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

auto longest_line(const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells) -> std::uint32_t {
    return std::ranges::fold_left(lines_of(domain, cells), 0U, [](std::uint32_t held, const Line& line) static { return std::max(held, line.length); });
}

auto solve_spectrally(Plan& plan, const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells, const imaging::Multigrid::Equation& equation) -> void {
    constexpr auto bundle = 4U;
    const auto forward = lines_of(domain, cells);
    const auto legs = 2U * forward.size() - 1U;
    const auto place = [&](std::size_t leg) { return (legs - leg) % 2U == 0U ? equation.solution : equation.source; };
    std::ranges::for_each(std::views::indices(legs), [&](std::size_t leg) {
        const auto [axis, length] = forward[std::min(leg, legs - 1U - leg)];
        const auto rows = (cells[axis == 0U ? 1U : 0U] + bundle - 1U) / bundle * cells[axis == 2U ? 1U : 2U];
        const Fourier_grid grid{.length = length, .rows = rows, .samples = pressure_longest_line};
        grid.transform(plan,
            "simulation_pressure_transform",
            place(leg + 1U),
            place(leg),
            {.records = {Record{domain}},
                .constants = {
                    constant(pressure_constant_axis, axis),
                    constant(pressure_constant_cells, cells[axis]),
                    constant(pressure_constant_forward, leg < forward.size() ? 1U : 0U),
                    constant(pressure_constant_inverse, leg + 1U >= forward.size() ? 1U : 0U)
                }});
    });
}

}
