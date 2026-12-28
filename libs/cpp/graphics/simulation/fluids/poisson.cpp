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

auto longest_line(const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells) -> std::uint32_t {
    return std::ranges::fold_left(lines_of(domain, cells), 0U, [](std::uint32_t held, const Line& line) static { return std::max(held, line.length); });
}

auto solve_spectrally(Plan& plan, const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells, const imaging::Multigrid::Equation& equation) -> void {
    constexpr auto bundle = 4U;
    constexpr auto line_radix = 16U;
    const auto forward = lines_of(domain, cells);
    const auto legs = 2U * forward.size() - 1U;
    const auto place = [&](std::size_t leg) { return (legs - leg) % 2U == 0U ? equation.solution : equation.source; };
    std::ranges::for_each(std::views::indices(legs), [&](std::size_t leg) {
        const auto [axis, length] = forward[std::min(leg, legs - 1U - leg)];
        const auto rows = (cells[axis == 0U ? 1U : 0U] + bundle - 1U) / bundle * cells[axis == 2U ? 1U : 2U];
        const auto lanes = std::max(length / line_radix, 1U);
        const auto grouped = std::clamp(std::uint32_t{pressure_longest_line} / std::max(length, line_radix), 1U, rows);
        plan.add({.function = "simulation_pressure_transform", .grid = {lanes, rows, 1U}, .group = {lanes, grouped, 1U}, .cut = scheduling_axis_flags_y},
            {scheduling::texture(0U, place(leg + 1U), scheduling_access_written),
                scheduling::texture(1U, place(leg)),
                scheduling::memory(0U, std::uint64_t{2U} * length * grouped * sizeof(packed_float4))},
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
