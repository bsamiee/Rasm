#include "reaction.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/primitives.h"
#include "graphics/simulation/domain.h"

namespace graphics::simulation {

namespace {

using scheduling::each_row;
using scheduling::Plan;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto unbounded = double{std::numeric_limits<float>::max()};
constexpr auto coarsest = 2.5;
constexpr auto most_steps = 1U << 16U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Scale {
    double unit;
    double tick;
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

auto scale_of(const simulation_reaction_parameters& asked) -> Scale {
    const auto unit = double{asked.spacing} / natural_spacing(asked);
    return {.unit = unit, .tick = unit * natural_speed(asked) / double{asked.speed}};
}

auto longest_step(const simulation_reaction_step& frame, double unit) -> double {
    const auto& asked = frame.parameters;
    const auto weight = [&](double size, std::uint32_t cells) { return std::pow(unit * double{cells} / size, 2.0); };
    const auto steepness = weight(double{frame.domain.size.x}, frame.cells[0]) + weight(double{frame.domain.size.y}, frame.cells[1]);
    const auto activator = (replicates(asked) ? double{asked.ratio} : 1.0) * 2.0 * double{asked.stretch};
    const auto other = (replicates(asked) ? 1.0 : double{asked.ratio}) * 2.0;
    return std::min(replicates(asked) ? 1.0 : 0.5, 0.95 / (std::max(activator, other) * steepness));
}

auto checked(const simulation_reaction_step& frame) -> std::expected<void, scheduling_refusal> {
    constexpr auto least = double{std::numeric_limits<float>::min()};
    const auto& asked = frame.parameters;
    const std::array sizes{frame.domain.size.x, frame.domain.size.y, frame.domain.size.z};
    return each_row(std::views::zip(std::span{frame.cells}, sizes),
        [](const auto& axis, std::uint32_t row) static {
            const auto& [count, size] = axis;
            return within("cells", count, 1.0, row == 3U ? 1.0 : +simulation_most_side, row).and_then([&] { return within("domain.size", double{size}, least, unbounded, row); });
        })
        .and_then([&] { return within("parameters.model", asked.model, 0.0, simulation_reaction_model_fitzhugh_nagumo); })
        .and_then([&] { return within("parameters.rates", double{asked.rates.x}, 0.005, 0.2, 1U); })
        .and_then([&] { return within("parameters.rates", double{asked.rates.y}, replicates(asked) ? 0.0 : 0.0005, replicates(asked) ? 0.2 : 0.02, 2U); })
        .and_then([&] { return within("parameters.ratio", double{asked.ratio}, replicates(asked) ? 0.1 : 0.0, 1.0); })
        .and_then([&] { return within("parameters.stretch", double{asked.stretch}, 1.0, 5.0); })
        .and_then([&] {
            const auto cell = std::max(double{sizes[0]} / double{frame.cells[0]}, double{sizes[1]} / double{frame.cells[1]});
            return within("parameters.spacing", double{asked.spacing}, cell * natural_spacing(asked) / coarsest, unbounded);
        })
        .and_then([&] { return within("parameters.speed", double{asked.speed}, least, unbounded); })
        .and_then([&] { return within("parameters.period", double{asked.period}, 0.0, unbounded); })
        .and_then([&] {
            const auto [unit, tick] = scale_of(asked);
            return within("interval", double{frame.interval}, 0.0, std::min(double{most_steps} * longest_step(frame, unit) * tick, unbounded));
        });
}

auto planned(const simulation_reaction_step& frame, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return checked(frame).transform([&] {
        const auto& asked = frame.parameters;
        const auto [unit, tick] = scale_of(asked);
        const auto span = double{frame.interval} / tick;
        const auto steps = static_cast<std::uint32_t>(std::ceil(span / longest_step(frame, unit)));
        const auto legs = (steps + simulation_reaction_rings - 1U) / simulation_reaction_rings;
        const auto start = double{frame.time} - double{frame.interval};
        const auto leg_of = [&](std::uint32_t leg) {
            const auto first = leg * simulation_reaction_rings;
            const auto taken = std::min(steps - std::min(first, steps), +simulation_reaction_rings);
            const auto each = double{frame.interval} / std::max(steps, 1U);
            return Record{simulation_reaction_leg{
                .domain = frame.domain,
                .parameters = asked,
                .unit = static_cast<float>(unit),
                .interval = static_cast<float>(span / std::max(steps, 1U)),
                .start = static_cast<float>(start + (first * each)),
                .duration = static_cast<float>(taken * each),
                .steps = taken
            }};
        };
        const auto volume = [&](scheduling_format format) { return scheduling_resource{.kind = scheduling_resource_kind_volume, .format = format, .extent = {frame.cells[0], frame.cells[1], 1U}}; };
        const std::array constants{scheduling_constant{.index = simulation_reaction_constant_model, .value = asked.model, .type = scheduling_constant_type_uint}};
        const auto pass = [&](const char* function) { return scheduling_pass{.function = function, .constants = constants.data(), .constant_count = constants.size()}; };

        Plan plan{request, simulation_reaction_role_state};
        const auto supplied = [&](simulation_reaction_role role) { return plan.supplied(role, volume(scheduling_format_any)); };
        const auto openness = supplied(simulation_reaction_role_openness);
        const auto raised = supplied(simulation_reaction_role_raised);
        const auto amounts = volume(scheduling_format_rgba32_float);
        auto kept = amounts;
        kept.role = simulation_reaction_role_state;
        const auto state = plan.kept(simulation_reaction_role_state, kept);

        // --- [START]

        const auto period = double{asked.period};
        const bool repeats = period > 0.0 && std::floor(double{frame.time} / period) > std::floor(start / period);
        const bool lays = state.previous == Resource::none || (raised != Resource::none && (frame.begins != 0U || repeats));
        const std::array drafts{plan.scratch(amounts), plan.scratch(amounts)};
        const auto after = [&](std::uint32_t leg) { return leg == legs ? state.next : drafts[leg % drafts.size()]; };
        const auto first = lays ? after(0U) : state.previous;
        const Reads starting{.resources = {state.previous, raised, openness}, .records = {leg_of(0U)}};
        std::ranges::for_each(std::views::indices(lays || legs == 0U ? 1 : 0), [&](int) {
            auto raise = pass("simulation_reaction_raise");
            std::ranges::copy(std::array{frame.cells[0], frame.cells[1], 1U}, std::ranges::begin(raise.grid));
            raise.cut = scheduling_axis_flags_all;
            plan.update(raise, lays ? first : state.next, starting, scheduling_access_written);
        });

        // --- [STEPS]

        const auto prepared = plan.run(pass("simulation_reaction_ground"),
            std::array{volume(scheduling_format_rgba16_float), volume(scheduling_format_rgba16_float)},
            {.resources = {supplied(simulation_reaction_role_rates), supplied(simulation_reaction_role_pace), supplied(simulation_reaction_role_grain), openness}, .records = {leg_of(0U)}});
        std::ranges::for_each(std::views::indices(legs), [&](std::uint32_t leg) {
            constexpr auto padded = std::uint64_t{simulation_reaction_padded} * simulation_reaction_padded;
            const auto bound = [](std::uint32_t slot, Resource resource, scheduling_access access) static {
                return scheduling_argument{.kind = scheduling_argument_kind_texture, .slot = slot, .resource = std::to_underlying(resource), .access = access};
            };
            const auto memory = [](std::uint32_t slot, std::uint64_t size) static { return scheduling_argument{.kind = scheduling_argument_kind_memory, .slot = slot, .size = size}; };
            const auto groups = [](std::uint32_t cells) static { return (cells + simulation_reaction_tile - 1U) / simulation_reaction_tile; };
            auto advance = pass("simulation_reaction_advance");
            std::ranges::copy(std::array{groups(frame.cells[0]), groups(frame.cells[1]), 1U}, std::ranges::begin(advance.grid));
            std::ranges::copy(std::array{+simulation_reaction_padded, +simulation_reaction_padded, 1}, std::ranges::begin(advance.group));
            advance.unit = scheduling_unit_groups;
            plan.add(advance,
                {bound(0U, after(leg + 1U), scheduling_access_written),
                    bound(1U, leg == 0U ? first : after(leg), scheduling_access_read),
                    bound(2U, prepared[0], scheduling_access_read),
                    bound(3U, prepared[1], scheduling_access_read),
                    memory(0U, padded * sizeof(packed_float4)),
                    memory(1U, 2U * padded * sizeof(packed_float2))},
                {.records = {leg_of(leg)}});
        });
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_reaction_plan(const simulation_reaction_step* frame, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::simulation::planned(*frame, *request); }, storage, size, refusal);
}
