#include "reaction.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <vector>

#include "data/outcomes/requirements.hxx"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/simulation/domain.hxx"

namespace graphics::simulation {

namespace {

using scheduling::constant;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::memory;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::texture;
using scheduling::within;
using scheduling::within_limits;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto coarsest = 2.5;
constexpr auto most_steps = 1U << 16U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Scale {
    double unit;
    double tick;
    double step;
};

struct Leg {
    double start;
    double duration;
    std::uint32_t steps;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto replicates(const simulation_reaction_parameters& asked) -> bool { return asked.model == simulation_reaction_model_gray_scott; }

auto natural_spacing(const simulation_reaction_parameters& asked) -> double {
    const auto rate = double{asked.rates.x};
    return replicates(asked) ? 39.15 * std::pow(double{asked.ratio}, 0.786) * std::pow(rate, -0.088) : 124.0 * std::pow(double{asked.rates.y} / 0.003, -0.63);
}

auto natural_speed(const simulation_reaction_parameters& asked) -> double {
    const auto first = double{asked.rates.x};
    const auto second = double{asked.rates.y};
    const auto spots = [&] {
        const auto edge = ((std::sqrt(first) / 2.0) - first - second) / std::sqrt(first);
        return std::exp(-4.321 - (0.053 * std::log(double{asked.ratio})) - (0.522 * std::log(first)) + ((11.04 + (7.49 * std::log(2.0 * double{asked.ratio}))) * edge));
    };
    return std::clamp(replicates(asked) ? spots() : (std::sqrt(0.5) * (1.0 - (2.0 * first))) - 0.03 - (8.5 * second), 0.03, 0.7);
}

auto longest_step(const simulation_reaction_step& frame, double unit) -> double {
    const auto& asked = frame.parameters;
    const auto weight = [&](double size, std::uint32_t cells) { return std::pow(unit * cells / size, 2.0); };
    const auto steepness = weight(double{frame.domain.size.x}, frame.cells[0]) + weight(double{frame.domain.size.y}, frame.cells[1]);
    const auto activator = (replicates(asked) ? double{asked.ratio} : 1.0) * 2.0 * double{asked.stretch};
    const auto other = (replicates(asked) ? 1.0 : double{asked.ratio}) * 2.0;
    return std::min(replicates(asked) ? 1.0 : 0.5, 0.95 / (std::max(activator, other) * steepness));
}

auto scale_of(const simulation_reaction_step& frame, double period) -> std::expected<Scale, scheduling_refusal> {
    const auto& asked = frame.parameters;
    const auto& size = frame.domain.size;
    const auto cell = std::max(double{size.x} / frame.cells[0], double{size.y} / frame.cells[1]);
    const bool divides = replicates(asked);
    return bounded(frame.domain, frame.cells)
        .and_then([&] { return within("cells", frame.cells[2], 1U, 1U, 3U); })
        .and_then([&] {
            return every(within("parameters.model", asked.model, 0, +simulation_reaction_model_fitzhugh_nagumo),
                within("parameters.rates", asked.rates.x, 0.005, 0.2, 1U),
                within("parameters.rates", asked.rates.y, divides ? 0.0 : 0.0005, divides ? 0.2 : 0.02, 2U),
                within("parameters.ratio", asked.ratio, divides ? 0.1 : 0.0, 1.0),
                within_limits(frame, asked.stretch, asked.speed, asked.period));
        })
        .and_then([&] {
            const auto spacing = natural_spacing(asked);
            const auto unit = double{asked.spacing} / spacing;
            return data::outcomes::require(std::isfinite(asked.spacing) && cell <= unit * coarsest,
                scheduling_refusal{.control = "parameters.spacing", .value = double{asked.spacing}, .least = cell * spacing / coarsest, .most = greatest_finite})
                .transform([unit] { return unit; });
        })
        .and_then([&](double unit) {
            const auto tick = unit * natural_speed(asked) / double{asked.speed};
            const auto step = longest_step(frame, unit) * tick;
            const auto limit = period > 0.0 ? std::min(step, period) : step;
            return within("interval", frame.interval, 0.0, std::min(most_steps * limit, greatest_finite)).transform([&] { return Scale{.unit = unit, .tick = tick, .step = step}; });
        });
}

auto planned(const simulation_reaction_step& frame, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& asked = frame.parameters;
    const auto period = scheduling::includes(request.held, simulation_reaction_role_raised) ? double{asked.period} : 0.0;
    return scale_of(frame, period).transform([&](const Scale& scale) {
        const auto cells = std::to_array(frame.cells);
        const std::vector model{constant(simulation_reaction_constant_model, asked.model)};

        Plan plan{request, simulation_reaction_role_state};
        const auto supplied = [&](simulation_reaction_role role) { return plan.supplied(role, grid_of(scheduling_format_any, cells)); };
        const auto openness = supplied(simulation_reaction_role_openness);
        const auto raised = supplied(simulation_reaction_role_raised);
        const auto amounts = grid_of(scheduling_format_rgba32_float, cells);
        const auto state = plan.kept(simulation_reaction_role_state, scheduling::as_role(simulation_reaction_role_state, amounts));
        const std::array drafts{plan.scratch(amounts), plan.scratch(amounts)};

        // --- [PULSES]

        const auto elapsed = period > 0.0 ? std::fmod(double{frame.time}, period) : double{frame.interval};
        const auto pulses = period > 0.0 ? static_cast<std::uint32_t>(std::ceil(std::max(0.0, double{frame.interval} - elapsed) / period)) : 0U;
        const bool lays = state.previous == Resource::none || frame.begins != 0U;
        const auto span = [&](std::uint32_t index) {
            const auto from = index == 0U ? double{frame.interval} : elapsed + (pulses - index) * period;
            const auto until = index == pulses ? 0.0 : elapsed + (pulses - index - 1U) * period;
            const auto start = double{frame.time} - from;
            const auto steps = static_cast<std::uint32_t>(std::ceil((from - until) / scale.step));
            const auto each = (from - until) / std::max(steps, 1U);
            const auto begin = std::views::repeat(Leg{.start = start}, index != 0U || lays || steps == 0U ? 1 : 0);
            const auto advance = std::views::indices(steps) | std::views::stride(simulation_reaction_rings) | std::views::transform([=](std::uint32_t first) {
                const auto count = std::min<std::uint32_t>(steps - first, simulation_reaction_rings);
                return Leg{.start = start + first * each, .duration = count * each, .steps = count};
            });
            return std::views::concat(begin, advance);
        };
        const auto legs = std::views::indices(pulses + 1U) | std::views::transform(span) | std::views::join | std::ranges::to<std::vector>();
        const auto record = [&](const Leg& leg) {
            return Record{simulation_reaction_leg{
                .domain = frame.domain,
                .parameters = asked,
                .unit = static_cast<float>(scale.unit),
                .interval = static_cast<float>(leg.duration / (scale.tick * std::max(leg.steps, 1U))),
                .start = static_cast<float>(leg.start),
                .duration = static_cast<float>(leg.duration),
                .steps = leg.steps
            }};
        };

        // --- [STEPS]

        const auto prepared = plan.run({.function = "simulation_reaction_ground"},
            std::array{grid_of(scheduling_format_rgba16_float, cells), grid_of(scheduling_format_rgba16_float, cells)},
            {.resources = {supplied(simulation_reaction_role_rates), supplied(simulation_reaction_role_pace), supplied(simulation_reaction_role_grain), openness},
                .records = {record(legs.front())},
                .constants = model});
        const auto after = [&](std::size_t index) { return index == 0UZ ? state.previous : index == legs.size() ? state.next : drafts[index % drafts.size()]; };
        const auto advance = [&](std::size_t index) {
            constexpr auto padded = std::uint64_t{simulation_reaction_padded} * simulation_reaction_padded;
            const auto groups = [](std::uint32_t count) static { return (count + simulation_reaction_tile - 1U) / simulation_reaction_tile; };
            const scheduling_pass pass{
                .function = "simulation_reaction_advance",
                .grid = {groups(frame.cells[0]), groups(frame.cells[1]), 1U},
                .unit = scheduling_unit_groups,
                .group = {simulation_reaction_padded, simulation_reaction_padded, 1U}
            };
            plan.add(pass,
                {texture(0U, after(index + 1U), scheduling_access_written),
                    texture(1U, after(index)),
                    texture(2U, prepared[0]),
                    texture(3U, prepared[1]),
                    memory(0U, padded * sizeof(packed_float4)),
                    memory(1U, 2U * padded * sizeof(packed_float2))},
                {.records = {record(legs[index])}, .constants = model});
        };
        std::ranges::for_each(std::views::indices(legs.size()), [&](std::size_t index) {
            const auto raise = [&] {
                run(plan,
                    "simulation_reaction_raise",
                    cells,
                    {after(index + 1U)},
                    {.resources = {after(index), index > 0U || lays ? raised : Resource::none, openness}, .records = {record(legs[index])}, .constants = model});
            };
            legs[index].steps > 0U ? advance(index) : raise();
        });
        return plan;
    });
}

}

extern "C" auto simulation_reaction_maximum_cell(const simulation_reaction_parameters* parameters) noexcept -> double { return double{parameters->spacing} / natural_spacing(*parameters) * coarsest; }

extern "C" auto simulation_reaction_plan(const simulation_reaction_step* frame, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return planned(*frame, *request); }, storage, size, refusal);
}

}
