#include "glitch.h"

#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <utility>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/scatter.h"

namespace graphics::imaging {

namespace {

using scheduling::any_size;
using scheduling::every;
using scheduling::Field_chain;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto accepted(const imaging_glitch& asked) -> std::expected<void, scheduling_refusal> {
    constexpr double most_pictures = std::numeric_limits<std::uint64_t>::digits - imaging_glitch_role_followed;
    const auto& glitch = asked.glitch;
    return every(within("fields", Field_chain::of(asked.fields).pictures, 0.0, most_pictures),
        within("aspect", glitch.aspect, 0.001F, 1000.0F),
        within("blocks.levels", glitch.blocks.levels, 0U, metal_scatter_levels),
        within("stops", glitch.stops, 0.0F, 16.0F),
        within("smear", glitch.smear, 0.0F, 1.0F));
}

auto planned(const imaging_glitch& asked, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(asked).transform([&] {
        Plan plan{request, imaging_glitch_role_torn};
        const auto any = plan.picture(scheduling_format_any);
        const auto texture = [](std::uint32_t slot, Resource resource, scheduling_access access) {
            return scheduling_argument{.kind = scheduling_argument_kind_texture, .slot = slot, .resource = std::to_underlying(resource), .access = access};
        };
        const auto moves = plan.wants(imaging_glitch_role_moves) ? plan.result(imaging_glitch_role_moves, plan.picture(scheduling_format_rgba32_float)) : Resource::none;
        const auto chain = Field_chain::of(asked.fields);
        plan.add({.function = "imaging_glitch", .constants = &chain.form, .constant_count = 1U, .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
            {texture(0U, plan.result(imaging_glitch_role_torn, any), scheduling_access_written),
                texture(1U, plan.required(imaging_glitch_role_picture, any), scheduling_access_read),
                texture(2U, plan.supplied(imaging_glitch_role_motion, any_size(any)), scheduling_access_read),
                texture(3U, moves, scheduling_access_written)},
            {.records = {Record{asked.glitch}, Record{chain.bytes}}, .handles = chain.handles(plan, imaging_glitch_role_followed, 1U)});
        return plan;
    });
}

}

}

// --- [PLANS]

extern "C" auto imaging_glitch_plan(const imaging_glitch* glitch, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*glitch, *request); }, storage, size, refusal);
}
