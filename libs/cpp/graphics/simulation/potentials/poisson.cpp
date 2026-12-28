#include "poisson.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/domain.hpp"

namespace graphics::simulation {

namespace {

using scheduling::constant;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;

// --- [TYPES] ---------------------------------------------------------------------------

struct Kernel {
    const char* deep;
    const char* flat;

    auto over(const Level& level) const -> const char* { return level.kind == scheduling_resource_kind_plane ? flat : deep; }
};

struct Line {
    std::uint32_t axis;
    std::uint32_t length;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto count_of(const std::array<std::uint32_t, 3>& cells) -> std::uint32_t { return std::ranges::fold_left(cells, 1U, std::multiplies{}); }

auto coarser(const std::array<std::uint32_t, 3>& cells) -> std::array<std::uint32_t, 3> {
    const auto divided = [&](std::uint32_t ratio) {
        auto fewer = cells;
        std::ranges::transform(fewer, fewer.begin(), [ratio](std::uint32_t count) { return count % (2U * ratio) == 0U ? count / ratio : count; });
        return fewer;
    };
    const auto halved = divided(2U);
    return halved != cells ? halved : divided(3U);
}

auto pooled(Plan& plan, const Level& fine) -> Level {
    constexpr Kernel pool{.deep = "simulation_pressure_faces", .flat = "simulation_pressure_faces_flat"};
    const auto cells = coarser(fine.cells);
    const auto made = [&](scheduling_format format, Resource above) { return above != Resource::none ? plan.scratch(grid_of(format, cells, fine.kind)) : Resource::none; };
    const Level coarse{.cells = cells, .kind = fine.kind, .faces = made(scheduling_format_rgba16_float, fine.faces), .drains = made(scheduling_format_r32_float, fine.drains)};
    run(plan, pool.over(fine), cells, {coarse.faces, coarse.drains}, {.resources = {fine.faces, fine.drains}});
    return coarse;
}

auto lines_of(const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells) -> std::vector<Line> {
    const std::span lower{domain.lower};
    const std::span upper{domain.upper};
    return std::views::indices(3U) | std::views::filter([&](std::uint32_t axis) { return cells[axis] > 1U; }) | std::views::transform([&](std::uint32_t axis) {
        return Line{.axis = axis, .length = cells[axis] * (lower[axis] == upper[axis] ? 1U : 2U)};
    }) | std::ranges::to<std::vector>();
}

}

// --- [MULTIGRID]

Multigrid::Multigrid(Plan& plan, const simulation_domain& domain, const Level& finest)
    : domain_{domain}, levels_{data::outcomes::iterate(std::vector{finest}, [&plan](const std::vector<Level>& held) {
          const auto& cells = held.back().cells;
          const bool coarse = count_of(cells) <= pressure_bottom_cells && 2U * std::ranges::max(cells) <= pressure_most_sweeps;
          const auto next = [&] {
              auto levels = held;
              levels.push_back(pooled(plan, held.back()));
              return levels;
          };
          return coarse || coarser(cells) == cells ? std::nullopt : std::optional{next()};
      })} {}

auto Multigrid::solve(Plan& plan, const Equation& equation, std::uint32_t cycles) const -> void {
    std::ranges::for_each(std::views::indices(cycles), [&](std::uint32_t) { cycle(plan, equation, true); });
}

auto Multigrid::steer(Plan& plan, const Equation& equation, std::uint32_t cycles) const -> void {
    const auto& [cells, kind, faces, drains] = levels_.front();
    const auto made = [&] { return plan.scratch(grid_of(scheduling_format_r32_float, cells, kind)); };
    const auto way = made();
    const auto curved = made();
    std::vector<Resource> sums(cycles);
    std::ranges::generate(sums, [&] { return plan.scratch(scheduling::buffer(pressure_sums * sizeof(float), true)); });
    const auto advance = [&](std::uint32_t turn) {
        run(plan, "simulation_pressure_measure", cells, {curved, sums[turn]}, {.resources = {way, equation.source, faces, drains}, .records = {Record{domain_}}});
        run(plan, "simulation_pressure_advance", cells, {equation.pressure, equation.source}, {.resources = {way, curved, sums[turn]}}, 1.0, scheduling_access_updated);
    };
    const auto turned = [&](std::uint32_t turn) {
        const auto change = made();
        const auto aligned = plan.scratch(scheduling::buffer(sizeof(float), true));
        cycle(plan, {.pressure = change, .source = equation.source}, false);
        run(plan, "simulation_pressure_align", cells, {aligned}, {.resources = {change, curved}}, 1.0, scheduling_access_updated);
        run(plan, "simulation_pressure_search", cells, {way}, {.resources = {change, aligned, sums[turn - 1U]}}, 1.0, scheduling_access_updated);
        advance(turn);
    };
    cycle(plan, {.pressure = way, .source = equation.source}, false);
    advance(0U);
    std::ranges::for_each(std::views::iota(1U, cycles), turned);
}

auto Multigrid::cycle(Plan& plan, const Equation& equation, bool guessed, std::size_t level) const -> void {
    level + 1U == levels_.size() ? settle(plan, equation) : descend(plan, equation, guessed, level);
}

auto Multigrid::settle(Plan& plan, const Equation& equation) const -> void {
    constexpr Kernel settling{.deep = "simulation_pressure_bottom", .flat = "simulation_pressure_bottom_flat"};
    const auto& bottom = levels_.back();
    const auto longest = std::ranges::max(bottom.cells);
    const auto slowest = std::sin(std::numbers::pi / static_cast<double>(longest + 1U));
    const pressure_bottom_solve settled{.domain = domain_, .sweeps = 2U * longest, .relaxation = static_cast<float>(2.0 / (1.0 + slowest))};
    const auto visits = static_cast<float>(settled.sweeps * count_of(bottom.cells));
    plan.update({.function = settling.over(bottom), .grid = {pressure_bottom_lanes, 1U, 1U}, .group = {pressure_bottom_lanes, 1U, 1U}, .weight = visits / static_cast<float>(pressure_bottom_lanes)},
        equation.pressure,
        {.resources = {equation.source, bottom.faces, bottom.drains}, .records = {Record{settled}}},
        scheduling_access_written);
}

auto Multigrid::descend(Plan& plan, const Equation& equation, bool guessed, std::size_t level) const -> void {
    constexpr Kernel relax{.deep = "simulation_pressure_relax", .flat = "simulation_pressure_relax_flat"};
    constexpr Kernel restriction{.deep = "simulation_pressure_restrict", .flat = "simulation_pressure_restrict_flat"};
    const auto& fine = levels_[level];
    const auto& coarse = levels_[level + 1U];
    const auto made = [&] { return plan.scratch(grid_of(scheduling_format_r32_float, coarse.cells, coarse.kind)); };
    const Equation correction{.pressure = made(), .source = made()};
    const auto sweep = [&](std::uint32_t parity, bool blank, Resource corrected) {
        run(plan,
            relax.over(fine),
            std::array{(fine.cells[0] + 1U) / 2U, fine.cells[1], fine.cells[2]},
            {equation.pressure},
            {.resources = {equation.source, fine.faces, corrected, fine.drains},
                .records = {Record{pressure_sweep{.domain = domain_, .parity = parity}}},
                .constants = {constant(pressure_constant_blank, blank ? 1U : 0U), constant(pressure_constant_corrected, corrected != Resource::none ? 1U : 0U)}},
            1.0,
            scheduling_access_updated);
    };
    sweep(0U, !guessed, Resource::none);
    sweep(1U, false, Resource::none);
    run(plan, restriction.over(fine), coarse.cells, {correction.source}, {.resources = {equation.pressure, equation.source, fine.faces, fine.drains}, .records = {Record{domain_}}});
    cycle(plan, correction, false, level + 1U);
    sweep(0U, false, correction.pressure);
    sweep(1U, false, Resource::none);
}

// --- [TRANSFORM]

auto longest_line(const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells) -> std::uint32_t {
    return std::ranges::fold_left(lines_of(domain, cells), 0U, [](std::uint32_t held, const Line& line) static { return std::max(held, line.length); });
}

auto solve_spectrally(Plan& plan, const simulation_domain& domain, const std::array<std::uint32_t, 3>& cells, const Equation& equation) -> void {
    constexpr auto bundle = 4U;
    constexpr auto line_radix = 16U;
    const auto forward = lines_of(domain, cells);
    const auto legs = 2U * forward.size() - 1U;
    const auto place = [&](std::size_t leg) { return (legs - leg) % 2U == 0U ? equation.pressure : equation.source; };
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
