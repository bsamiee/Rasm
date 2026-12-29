#include "crystals.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <ranges>

#include "data/parameters/vectors.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/simulation/domain.hxx"

namespace graphics::simulation {
namespace {

using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;

// --- [ICE]

auto barriers(float temperature) -> packed_float2 {
    struct Face {
        float cold;
        float prism;
        float basal;
    };

    constexpr std::array<Face, 13> narrow{
        {{.cold = 2.0F, .prism = 0.04F, .basal = 0.20F},
            {.cold = 3.0F, .prism = 0.15F, .basal = 0.13F},
            {.cold = 4.0F, .prism = 0.20F, .basal = 0.093F},
            {.cold = 5.0F, .prism = 0.30F, .basal = 0.11F},
            {.cold = 6.0F, .prism = 0.50F, .basal = 0.22F},
            {.cold = 7.0F, .prism = 0.48F, .basal = 0.40F},
            {.cold = 8.0F, .prism = 0.40F, .basal = 0.47F},
            {.cold = 10.0F, .prism = 0.34F, .basal = 0.62F},
            {.cold = 12.0F, .prism = 0.35F, .basal = 1.95F},
            {.cold = 15.0F, .prism = 0.48F, .basal = 2.0F},
            {.cold = 20.0F, .prism = 1.9F, .basal = 3.6F},
            {.cold = 30.0F, .prism = 10.0F, .basal = 7.0F},
            {.cold = 40.0F, .prism = 22.0F, .basal = 13.0F}}
    };
    const auto cold = std::clamp(273.15F - temperature, narrow.front().cold, narrow.back().cold);
    const auto right = std::ranges::lower_bound(narrow | std::views::drop(1), cold, {}, &Face::cold);
    const auto& left = *std::prev(right);
    const auto share = std::log(cold / left.cold) / std::log(right->cold / left.cold);
    const auto between = [&](float low, float high) { return 0.01F * low * std::pow(high / low, share); };
    return {between(left.prism, right->prism), between(left.basal, right->basal)};
}

auto planned(const simulation_crystal_step& frame, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto stable = 0.8 * 0.8 * 0.8 / (4.0 * 3.0);
    const auto cells = std::to_array(frame.cells);
    const auto pace = double{frame.parameters.pace};
    return scheduling::every(bounded(frame.domain, cells),
        scheduling::within_limits(frame),
        scheduling::within("cells", cells[2], 1U, 1U, 3U),
        scheduling::within("interval", frame.interval, 0.0, pace > 0.0 ? 4096.0 * stable / pace : scheduling::greatest_finite))
        .transform([&] {
            Plan plan{request, simulation_crystal_role_state};
            const auto read = [&](simulation_crystal_role role) { return plan.supplied(role, grid_of(scheduling_format_any, cells)); };
            const auto seeds = read(simulation_crystal_role_raised);
            const auto vapor = read(simulation_crystal_role_vapor);
            const auto walls = read(simulation_crystal_role_openness);
            const auto cell = grid_of(scheduling_format_rgba32_float, cells);
            const auto level = grid_of(scheduling_format_r32_float, cells);
            const auto state = plan.kept(simulation_crystal_role_state, scheduling::as_role(simulation_crystal_role_state, cell));
            const auto height = plan.kept(simulation_crystal_role_height, scheduling::as_role(simulation_crystal_role_height, level));
            struct Front {
                Resource state;
                Resource height;
            };
            const auto blank = [&] { return Front{.state = plan.scratch(cell), .height = plan.scratch(level)}; };
            const auto begin = [&] {
                const auto first = blank();
                run(plan, "simulation_crystal_seed", cells, {first.state, first.height}, {.resources = {seeds, walls}, .records = {Record{frame}}});
                return first;
            };
            const auto start = state.previous != Resource::none && height.previous != Resource::none ? Front{.state = state.previous, .height = height.previous} : begin();
            const auto count = static_cast<std::uint32_t>(std::max(1.0, std::ceil(double{frame.interval} * pace / stable)));
            const auto faces = barriers(frame.parameters.temperature);
            const std::array drafts{blank(), blank()};
            const auto at = [&](std::uint32_t index) { return index == 0U ? start : index == count ? Front{.state = state.next, .height = height.next} : drafts[index % drafts.size()]; };
            std::ranges::for_each(std::views::indices(count), [&](std::uint32_t index) {
                auto step = frame;
                step.interval /= static_cast<float>(count);
                step.time -= static_cast<float>(count - index - 1U) * step.interval;
                const auto before = at(index);
                const auto after = at(index + 1U);
                run(plan,
                    "simulation_crystal_grow",
                    cells,
                    {after.state, after.height},
                    {.resources = {before.state, before.height, vapor, walls}, .records = {Record{simulation_crystal_growth{.step = step, .barriers = faces}}}});
            });
            return plan;
        });
}

}

extern "C" auto simulation_crystal_plan(const simulation_crystal_step* frame, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*frame, *request); }, storage, size, refusal);
}

}
