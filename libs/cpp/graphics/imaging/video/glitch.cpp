#include "glitch.h"

#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/scatter.h"

namespace graphics::imaging {

namespace {

using scheduling::any_size;
using scheduling::chain_of;
using scheduling::every;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::texture;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto accepted(const imaging_glitch& asked) -> std::expected<void, scheduling_refusal> {
    constexpr double most_pictures = std::numeric_limits<std::uint64_t>::digits - imaging_glitch_role_followed;
    const auto& glitch = asked.glitch;
    return every(within("fields", chain_of(asked.fields).pictures, 0.0, most_pictures),
        within("aspect", glitch.aspect, 0.001F, 1000.0F),
        within("blocks.levels", glitch.blocks.levels, 0U, metal_scatter_levels),
        within("stops", glitch.stops, 0.0F, 16.0F),
        within("smear", glitch.smear, 0.0F, 1.0F));
}

auto planned(const imaging_glitch& asked, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(asked).transform([&] {
        Plan plan{request, imaging_glitch_role_torn};
        const auto any = plan.picture(scheduling_format_any);
        const auto wanted = [&](imaging_glitch_role role, const scheduling_resource& content) { return plan.wants(role) ? plan.result(role, content) : Resource::none; };
        const auto chain = chain_of(asked.fields);
        plan.add({.function = "imaging_glitch", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
            {texture(0U, wanted(imaging_glitch_role_torn, any), scheduling_access_written),
                texture(1U, plan.required(imaging_glitch_role_picture, any)),
                texture(2U, plan.supplied(imaging_glitch_role_motion, any_size(any))),
                texture(3U, wanted(imaging_glitch_role_moves, plan.picture(scheduling_format_rgba32_float)), scheduling_access_written)},
            {.records = {Record{asked.glitch}, Record{chain.bytes}}, .constants = {chain.form}, .handles = chain.handles(plan, imaging_glitch_role_followed, 1U)});
        return plan;
    });
}

}

}

// --- [PLANS]

extern "C" auto imaging_glitch_plan(const imaging_glitch* glitch, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*glitch, *request); }, storage, size, refusal);
}
