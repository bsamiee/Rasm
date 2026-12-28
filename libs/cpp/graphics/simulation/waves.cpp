#include "waves.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <span>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::simulation {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto stable_crossing = 0.8;
constexpr auto most_steps = 4096.0;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto cells_crossed(const simulation_wave_step& frame) -> double {
    const std::array sizes{frame.domain.size.x, frame.domain.size.y, frame.domain.size.z};
    const auto steepness = std::ranges::fold_left(std::views::zip(std::span{frame.cells}, sizes), 0.0, [](double held, const auto& axis) static {
        const auto& [count, size] = axis;
        return held + (count > 1U ? std::pow(static_cast<double>(count) / double{size}, 2.0) : 0.0);
    });
    return double{frame.speed} * std::sqrt(steepness);
}

auto divisible(const simulation_wave_step& frame, double crossed) -> std::expected<void, scheduling_refusal> {
    constexpr auto unbounded = double{std::numeric_limits<float>::max()};
    const std::array sizes{frame.domain.size.x, frame.domain.size.y, frame.domain.size.z};
    const auto resolved = std::ranges::fold_left(std::views::zip(std::views::iota(1U), std::span{frame.cells}, sizes),
        std::expected<void, scheduling_refusal>{},
        [](const std::expected<void, scheduling_refusal>& held, const auto& axis) static {
            const auto& [row, count, size] = axis;
            return held.and_then([&] { return within("cells", count, 1.0, +simulation_most_side, row); }).and_then([&] {
                return within("domain.size", double{size}, double{std::numeric_limits<float>::min()}, unbounded, row);
            });
        });
    return resolved.and_then([&] { return within("speed", double{frame.speed}, 0.0, unbounded); }).and_then([&] {
        return within("interval", double{frame.interval}, 0.0, crossed > 0.0 ? std::min(most_steps * stable_crossing / crossed, unbounded) : unbounded);
    });
}

auto planned(const simulation_wave_step& frame, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto crossed = cells_crossed(frame);
    return divisible(frame, crossed).transform([&] {
        Plan plan{request, simulation_wave_role_surface};
        const auto volume = [&](scheduling_format format) {
            return scheduling_resource{.kind = scheduling_resource_kind_volume, .format = format, .extent = {frame.cells[0], frame.cells[1], frame.cells[2]}};
        };
        const auto supplied = [&](simulation_wave_role role) { return plan.supplied(role, volume(scheduling_format_any)); };
        const auto raised = supplied(simulation_wave_role_raised);
        const auto openness = supplied(simulation_wave_role_openness);
        const auto speeds = supplied(simulation_wave_role_speeds);
        const auto forcing = supplied(simulation_wave_role_forcing);
        const auto motion = volume(scheduling_format_rg32_float);
        auto kept = motion;
        kept.role = simulation_wave_role_state;
        const auto state = plan.kept(simulation_wave_role_state, kept);

        // --- [START]

        const bool runs_on = raised == Resource::none && state.previous != Resource::none;
        const auto start = runs_on ? state.previous : plan.run({.function = "simulation_wave_raise"}, motion, {.resources = {raised, openness}});

        // --- [STEPS]

        const auto steps = static_cast<std::uint32_t>(std::max(std::ceil(double{frame.interval} * crossed / stable_crossing), 1.0));
        auto divided = frame;
        divided.interval /= static_cast<float>(steps);
        const Record record{divided};
        const std::array drafts{plan.scratch(motion), plan.scratch(motion)};
        const auto after = [&](std::uint32_t step) { return step == 0U ? start : step == steps ? state.next : drafts[step % drafts.size()]; };
        std::ranges::for_each(std::views::indices(steps), [&](std::uint32_t step) {
            plan.update({.function = "simulation_wave_advance", .grid = {frame.cells[0], frame.cells[1], frame.cells[2]}, .cut = scheduling_axis_flags_all},
                after(step + 1U),
                {.resources = {after(step), openness, speeds, forcing}, .records = {record}},
                scheduling_access_written);
        });
        plan.run(
            {.function = "simulation_wave_slopes"}, as_role(simulation_wave_role_surface, volume(scheduling_format_rgba16_float)), {.resources = {state.next, openness, speeds}, .records = {record}});
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_waves_plan(const simulation_wave_step* frame, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::simulation::planned(*frame, *request); }, storage, size, refusal);
}
