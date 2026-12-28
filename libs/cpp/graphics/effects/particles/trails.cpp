#include "trails.h"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>

#include "data/parameters/vectors.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

namespace graphics::effects {

namespace {

using scheduling::as_role;
using scheduling::buffer;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const effect_trails_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& step = scene.step;
    const auto chain = scheduling::chain_of(scene.fields);
    constexpr auto pictures = std::numeric_limits<std::uint64_t>::digits - effect_trails_role_followed;
    return scheduling::every(scheduling::sized(request), scheduling::within_limits(step), scheduling::within("fields", chain.pictures, 0U, pictures)).transform([&] {
        Plan plan{request, scheduling::includes(request.wanted, effect_trails_role_agents) ? effect_trails_role_agents : effect_trails_role_density};
        const auto cells = request.width * request.height;
        const auto agents = plan.kept(effect_trails_role_agents, as_role(effect_trails_role_agents, buffer(std::uint64_t{step.count} * sizeof(packed_float4))));
        const auto density = plan.kept(effect_trails_role_density, as_role(effect_trails_role_density, plan.picture(scheduling_format_r32_float)));
        const auto seed = [&] {
            plan.update({.function = "effect_trails_seed", .grid = {std::max(step.count, cells), 1U, 1U}, .cut = scheduling_axis_flags_x},
                std::array{agents.next, density.next},
                {.records = {Record{step}, Record{scene.starts}, Record{chain.bytes}, Record{scene.span}}, .constants = {chain.form}, .handles = chain.handles(plan, effect_trails_role_followed, 2U)},
                scheduling_access_written);
        };
        const auto walk = [&] {
            const auto deposits = plan.scratch(buffer(std::uint64_t{cells} * sizeof(std::uint32_t), true));
            plan.update({.function = "effect_trails_walk", .grid = {step.count, 1U, 1U}, .cut = scheduling_axis_flags_x},
                std::array{agents.next, deposits},
                {.resources = {agents.previous, density.previous, plan.supplied(effect_trails_role_food)}, .records = {Record{step}}},
                scheduling_access_written);
            plan.update({.function = "effect_trails_spread", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
                density.next,
                {.resources = {density.previous, deposits}, .records = {Record{step}}},
                scheduling_access_written);
        };
        agents.previous == Resource::none || density.previous == Resource::none ? seed() : walk();
        return plan;
    });
}

}

// --- [INTERFACE]

extern "C" auto effect_trails_plan(const effect_trails_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*scene, *request); }, storage, size, refusal);
}

}
